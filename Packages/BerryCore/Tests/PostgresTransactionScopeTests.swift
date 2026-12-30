import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What the app applies while the user's transaction is open, on every server
/// of `TestServer.postgresFamily`. The connection does not report whether a
/// transaction is open, so the savepoint has to find out. Rows are read on a
/// second session, which sees committed rows only.
@Suite("Postgres transaction scope", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresTransactionScopeTests {
    private struct Fixture: Sendable {
        let session: Session
        let observer: Session
        let table: String

        @discardableResult
        func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        func savedIDs() async throws -> [[BerryValue]] {
            try await rows("SELECT id FROM \(table) ORDER BY id", on: observer)
        }

        func insert(_ ids: Int64...) async throws {
            var changes = ChangeSet(table: TableRef(name: table), pkColumns: ["id"])
            for id in ids { changes.stageInsert(values: ["id": .int(id)]) }
            try await changes.apply(on: session)
        }
    }

    /// Runs `body` with a table `(id INT PRIMARY KEY)` of its own.
    private func withTable(
        on server: TestServer, isolation: isolated (any Actor)? = #isolation,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let config = ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer: Session
        do {
            observer = try await manager.open(config)
        } catch {
            await manager.close(session.id)
            throw error
        }
        let table = "berry_tx_\(UUID().uuidString.prefix(8).lowercased())"
        let fixture = Fixture(session: session, observer: observer, table: table)
        // Held until the table is dropped.
        var failure: (any Error)?
        do {
            try await fixture.rows("CREATE TABLE \(table) (id INT PRIMARY KEY)", on: session)
            try await body(fixture)
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("ROLLBACK", on: session)
        _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(observer.id)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// The scope reads a refused savepoint as "no transaction is open".
    @Test(arguments: TestServer.postgresFamily)
    func aSavepointOutsideATransactionIsRefused(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)
            }
            guard case .queryFailed(let message, _, _) = error else {
                Issue.record("\(server.label) refused the savepoint with \(error)")
                return
            }
            #expect(message.contains("transaction block"))
            // The refusal leaves nothing behind.
            #expect(try await fixture.rows("SELECT 1", on: fixture.session) == [[.int(1)]])
        }
    }

    @MainActor
    @Test(arguments: TestServer.postgresFamily, [true, false])
    func gridApplyDoesNotCommitManualTransaction(server: TestServer, commits: Bool) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)

            try await fixture.insert(2)
            #expect(try await fixture.savedIDs() == [])
            // The second insert repeats a key, so both are undone, and the
            // rows before them are not.
            await #expect(throws: DriverError.self) { try await fixture.insert(3, 1) }
            #expect(transaction.isActive)

            if commits {
                #expect(await transaction.commit(session: fixture.session))
                #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
            } else {
                #expect(await transaction.rollback(session: fixture.session))
                #expect(try await fixture.savedIDs() == [])
            }
        }
    }

    /// A designer's schema change joins too, since PostgreSQL undoes it.
    @Test(arguments: TestServer.postgresFamily)
    func aDesignerJoinsATransactionTypedInTheEditor(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await fixture.rows("BEGIN", on: fixture.session)
            let design = TableDesign(name: fixture.table + "_two", columns: [
                ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
            ])
            try await design.apply(on: fixture.session)
            let exists = "SELECT to_regclass('\(design.name)') IS NOT NULL"
            #expect(try await fixture.rows(exists, on: fixture.session) == [[.bool(true)]])

            try await fixture.rows("ROLLBACK", on: fixture.session)
            #expect(try await fixture.rows(exists, on: fixture.session) == [[.bool(false)]])
        }
    }

    /// The designer reads the table again before it changes it, and on a
    /// table another client dropped that read is an error of the server.
    @Test(arguments: TestServer.postgresFamily)
    func aDesignerOnADroppedTableKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            try await fixture.rows("CREATE TABLE \(other) (id INT PRIMARY KEY)", on: fixture.observer)
            let original = try await TableDesign.load(TableRef(name: other), from: fixture.observer.connection.introspector)
            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT"))
            try await fixture.rows("BEGIN", on: fixture.session)
            try await fixture.insert(1)
            try await fixture.rows("DROP TABLE \(other)", on: fixture.observer)

            await #expect(throws: DriverError.self) {
                try await TableAlteration(original: original, edited: edited, driver: .postgres).apply(on: fixture.session)
            }

            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// Without the savepoint the refused EXPLAIN makes the COMMIT a rollback.
    @Test(arguments: TestServer.postgresFamily)
    func aRefusedExplainKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            for sql in ["BEGIN", "INSERT INTO \(fixture.table) VALUES (1)"] {
                try await fixture.rows(sql, on: fixture.session)
            }

            let (events, run) = TransactionScope.stream("EXPLAIN SELECT * FROM berry_missing", on: fixture.session)
            await #expect(throws: DriverError.self) { for try await _ in events {} }
            await run.value

            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// The count before an import waits for the lock of another client until
    /// its limit. Without the savepoint the COMMIT would be a rollback.
    @Test(arguments: TestServer.postgresFamily)
    func theTransactionSurvivesTheLimit(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            try await fixture.rows("CREATE TABLE \(other) (id INT)", on: fixture.observer)
            for sql in ["BEGIN", "INSERT INTO \(fixture.table) VALUES (1)", "INSERT INTO \(other) VALUES (1), (2)"] {
                try await fixture.rows(sql, on: fixture.session)
            }
            // Its own rows count as well.
            let counted = try await QueryService.count(of: TableRef(name: other), on: fixture.session)
            #expect(counted == 2)
            try await fixture.rows("COMMIT", on: fixture.session)

            for sql in ["BEGIN", "LOCK TABLE \(other) IN ACCESS EXCLUSIVE MODE"] { try await fixture.rows(sql, on: fixture.observer) }
            for sql in ["BEGIN", "INSERT INTO \(fixture.table) VALUES (2)"] { try await fixture.rows(sql, on: fixture.session) }
            let slow = try await within {
                try await QueryService.count(of: TableRef(name: other), on: fixture.session, within: .milliseconds(200))
            }
            #expect(slow == nil)
            try await fixture.rows("COMMIT", on: fixture.session)
            for sql in ["ROLLBACK", "DROP TABLE \(other)"] { try await fixture.rows(sql, on: fixture.observer) }
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
        }
    }

    /// The person dropped the table in the transaction, and its details are
    /// asked for once more.
    @Test(arguments: TestServer.postgresFamily)
    func readingADroppedTableKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            for sql in ["BEGIN", "CREATE TABLE \(other) (id INT PRIMARY KEY)", "DROP TABLE \(other)"] {
                try await fixture.rows(sql, on: fixture.session)
            }
            try await fixture.insert(1)
            let catalog = SchemaCatalog(session: fixture.session)

            await #expect(throws: DriverError.self) {
                _ = try await catalog.keepingTransaction { try await catalog.tableDetail(TableRef(name: other)) }
            }
            // What the transaction made is seen on its own connection.
            let table = TableRef(name: fixture.table)
            let detail = try await catalog.keepingTransaction { try await catalog.tableDetail(table) }
            #expect(detail.columns.map(\.name) == ["id"])

            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// Another client dropped the table after the sidebar listed it. The
    /// refused DROP must not make the COMMIT a rollback, and the drop that
    /// ran before it is undone with it.
    @Test(arguments: TestServer.postgresFamily, [1, 2])
    func aRefusedDropKeepsTheTransaction(server: TestServer, count: Int) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            let statements = [other, fixture.table + "_missing"].suffix(count).map { "DROP TABLE public.\"\($0)\";" }
            try await fixture.rows("CREATE TABLE \(other) (id INT)", on: fixture.observer)
            try await fixture.rows("BEGIN", on: fixture.session)
            try await fixture.insert(1)

            let error = try await #require(throws: DriverError.self) {
                try await TransactionScope.runApprovedDrops(statements, on: fixture.session)
            }
            #expect(error.localizedDescription.contains("does not exist"))

            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
            // Fails when the first drop was kept.
            try await fixture.rows("DROP TABLE \(other)", on: fixture.observer)
        }
    }

    /// A drop and a truncate wait for the user's decision like any other
    /// statement, and one without a transaction is saved at once.
    @Test(arguments: TestServer.postgresFamily)
    func aDropJoinsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            let exists = "SELECT to_regclass('\(other)') IS NOT NULL"
            let drop = "DROP TABLE public.\"\(other)\";"
            try await fixture.rows("CREATE TABLE \(other) (id INT)", on: fixture.observer)
            try await fixture.insert(1)
            try await fixture.rows("BEGIN", on: fixture.session)

            try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
            let truncate = fixture.session.dialect.truncateSQL(TableRef(name: fixture.table))
            try await TransactionScope.runApprovedDrops([truncate], on: fixture.session)
            #expect(try await fixture.rows(exists, on: fixture.session) == [[.bool(false)]])
            try await fixture.rows("ROLLBACK", on: fixture.session)

            #expect(try await fixture.rows(exists, on: fixture.observer) == [[.bool(true)]])
            #expect(try await fixture.savedIDs() == [[.int(1)]])
            try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
            #expect(try await fixture.rows(exists, on: fixture.observer) == [[.bool(false)]])
        }
    }

    /// A role that owns a table cannot be dropped.
    @Test(arguments: TestServer.postgresFamily)
    func aRefusedUserDropKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let role = fixture.table + "_role"
            let owned = fixture.table + "_owned"
            let drop = try #require(fixture.session.dialect.dropUserSQL(username: role, host: nil))
            for sql in ["CREATE ROLE \(role)", "CREATE TABLE \(owned) (id INT)", "ALTER TABLE \(owned) OWNER TO \(role)"] {
                try await fixture.rows(sql, on: fixture.observer)
            }
            var failure: (any Error)?
            do {
                try await fixture.rows("BEGIN", on: fixture.session)
                try await fixture.insert(1)
                await #expect(throws: DriverError.self) {
                    try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
                }
                try await fixture.rows("COMMIT", on: fixture.session)
                #expect(try await fixture.savedIDs() == [[.int(1)]])
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("ROLLBACK", on: fixture.session)
            _ = try? await fixture.rows("DROP TABLE \(owned)", on: fixture.observer)
            // Without a transaction it runs alone.
            try await TransactionScope.runApprovedDrops([drop], on: fixture.session)
            if let failure { throw failure }
        }
    }

    /// A production import reads one row of the table first. A role that may
    /// not read it gets an error there, which must not cost the user the
    /// transaction the import joins.
    @Test(arguments: TestServer.postgresFamily, [true, false])
    func aProductionCSVImportJoinsTheTransaction(server: TestServer, canRead: Bool) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let role = table + "_role"
            try await fixture.rows("CREATE ROLE \(role)", on: fixture.observer)
            var failure: (any Error)?
            do {
                try await fixture.rows(
                    "GRANT INSERT\(canRead ? ", SELECT" : "") ON \(table) TO \(role)", on: fixture.observer
                )
                let empty = try await ProductionCSVImport.prompt(importing: [1], into: table, on: fixture.session)
                #expect(empty.estimate == ProductionCSVImport.estimate(1, into: table, .empty))

                for sql in ["BEGIN", "SET LOCAL ROLE \(role)", "INSERT INTO \(table) VALUES (2)"] {
                    try await fixture.rows(sql, on: fixture.session)
                }
                let prompt = try await ProductionCSVImport.prompt(importing: [3, 4], into: table, on: fixture.session)
                #expect(prompt.estimate == ProductionCSVImport.estimate(2, into: table, canRead ? .holdsRows : .unknown))
                #expect(prompt.expectedTypedName == server.database)
                #expect(try await fixture.savedIDs() == [[.int(1)]])

                try await fixture.rows("COMMIT", on: fixture.session)
                #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)], [.int(3)], [.int(4)]])
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("ROLLBACK", on: fixture.session)
            _ = try? await fixture.rows("DROP OWNED BY \(role)", on: fixture.observer)
            _ = try? await fixture.rows("DROP ROLE \(role)", on: fixture.observer)
            if let failure { throw failure }
        }
    }

    /// A failed transaction refuses the savepoint like no transaction does.
    /// The BEGIN sent next is refused as well, so nothing is applied outside
    /// the transaction and the user reads why.
    @Test(arguments: TestServer.postgresFamily)
    func aFailedTransactionRefusesTheEdits(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await fixture.rows("BEGIN", on: fixture.session)
            await #expect(throws: DriverError.self) {
                try await fixture.rows("SELECT * FROM berry_missing", on: fixture.session)
            }

            let error = try await #require(throws: DriverError.self) { try await fixture.insert(1) }

            #expect(error.localizedDescription.contains("current transaction is aborted"))
            try await fixture.rows("ROLLBACK", on: fixture.session)
            #expect(try await fixture.savedIDs() == [])
        }
    }

    // MARK: A COMMIT that saves nothing

    private func isRolledBackOnCommit(_ error: any Error) -> Bool {
        if case DriverError.commitRolledBack = error { true } else { false }
    }

    /// Opens a transaction that holds a row and then fails.
    private func failTransaction(_ fixture: Fixture) async throws {
        try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)
        await #expect(throws: DriverError.self) {
            try await fixture.rows("SELECT * FROM berry_missing", on: fixture.session)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.postgresFamily)
    func commitOfAFailedTransactionSaysThatNothingWasSaved(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await failTransaction(fixture)

            #expect(await !transaction.commit(session: fixture.session))

            #expect(transaction.lastError == DriverError.commitRolledBack.localizedDescription)
            #expect(!transaction.isActive)
            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            #expect(try await fixture.savedIDs() == [])
            // The transaction is over on the server too.
            try await fixture.insert(2)
            #expect(try await fixture.savedIDs() == [[.int(2)]])
        }
    }

    /// Every statement that asks to commit is answered with the same
    /// rollback. AND CHAIN opens the next transaction all the same, which the
    /// savepoint shows.
    @Test(arguments: TestServer.postgresFamily, [
        "COMMIT", "/* done */ commit work;", "END", "COMMIT AND CHAIN", "END TRANSACTION AND CHAIN",
        "PREPARE TRANSACTION 'berry_aborted'",
    ])
    func aTypedCommitOfAFailedTransactionIsReported(server: TestServer, statement: String) async throws {
        try await withTable(on: server) { fixture in
            let chains = statement.contains("CHAIN")
            try await fixture.rows("BEGIN", on: fixture.session)
            try await failTransaction(fixture)

            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows(statement, on: fixture.session)
            }
            #expect(isRolledBackOnCommit(error))

            #expect(SessionStateTracker.shared.state(for: fixture.session.id).hasOpenTransaction == chains)
            let isOpen = (try? await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)) != nil
            #expect(isOpen == chains)
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The same statements in a transaction where nothing failed.
    @Test(arguments: TestServer.postgresFamily, ["COMMIT", "END", "COMMIT AND CHAIN"])
    func aTypedCommitSavesTheTransaction(server: TestServer, statement: String) async throws {
        try await withTable(on: server) { fixture in
            try await fixture.rows("BEGIN", on: fixture.session)
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)
            try await fixture.rows(statement, on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    // MARK: A COMMIT the server refuses

    /// Gives the table a key that is only checked at the COMMIT, and a row
    /// that breaks it.
    private func breakDeferredKey(_ fixture: Fixture) async throws {
        try await fixture.rows(
            "INSERT INTO \(fixture.table) (id, parent) VALUES (1, 99)", on: fixture.session
        )
    }

    private func addDeferredKey(_ fixture: Fixture) async throws {
        let table = fixture.table
        try await fixture.rows(
            "ALTER TABLE \(table) ADD COLUMN parent INT REFERENCES \(table) (id) DEFERRABLE INITIALLY DEFERRED",
            on: fixture.session
        )
    }

    /// Whether the server holds a transaction that can go on: a savepoint is
    /// refused outside one.
    private func isOpenOnServer(_ fixture: Fixture) async throws -> Bool {
        do {
            try await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)
            return true
        } catch DriverError.queryFailed {
            return false
        }
    }

    private func isTrackedAsOpen(_ fixture: Fixture) -> Bool {
        SessionStateTracker.shared.state(for: fixture.session.id).hasOpenTransaction
    }

    /// With auto-commit off the next run has to open a transaction again, or
    /// its row would be saved at once while Rollback is offered.
    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.postgresFamily)
    func aRefusedCommitEndsTheManualTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await addDeferredKey(fixture)
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            transaction.autoCommit = false
            #expect(await transaction.beginIfNeeded(session: fixture.session))
            try await breakDeferredKey(fixture)

            #expect(await !transaction.commit(session: fixture.session))

            #expect(transaction.lastError?.contains("violates foreign key constraint") == true)
            #expect(!transaction.isActive)
            var iterator = undone.makeAsyncIterator()
            await iterator.next()

            #expect(await transaction.beginIfNeeded(session: fixture.session))
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (2)", on: fixture.session)
            #expect(try await fixture.savedIDs() == [])
            #expect(transaction.isActive)
            #expect(await transaction.rollback(session: fixture.session))
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// Unlike the COMMIT of a failed transaction, a refused one opens no next
    /// transaction for AND CHAIN.
    @Test(arguments: TestServer.postgresFamily, [
        "COMMIT", "END", "COMMIT AND CHAIN", "PREPARE TRANSACTION 'berry_refused'",
    ])
    func aRefusedTypedCommitIsFollowed(server: TestServer, statement: String) async throws {
        try await withTable(on: server) { fixture in
            try await addDeferredKey(fixture)
            try await fixture.rows("BEGIN", on: fixture.session)
            try await breakDeferredKey(fixture)

            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows(statement, on: fixture.session)
            }

            #expect(!isRolledBackOnCommit(error))
            #expect(!isTrackedAsOpen(fixture))
            #expect(try await !isOpenOnServer(fixture))
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The server never ran this COMMIT, so the transaction is still there to
    /// be rolled back, and a savepoint refused in it must not be taken for
    /// one refused outside a transaction.
    @Test(arguments: TestServer.postgresFamily)
    func aCommitThatDoesNotParseKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await fixture.rows("BEGIN", on: fixture.session)
            await #expect(throws: DriverError.self) {
                try await fixture.rows("COMMIT berry_nonsense", on: fixture.session)
            }

            #expect(isTrackedAsOpen(fixture))
            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows("COMMIT", on: fixture.session)
            }
            #expect(isRolledBackOnCommit(error))
        }
    }

    /// Each transaction reads what the other writes, so only the first to
    /// commit can be saved
    /// (https://www.postgresql.org/docs/current/transaction-iso.html#XACT-SERIALIZABLE).
    @Test(arguments: TestServer.postgresFamily)
    func aSerializationFailureAtTheCommitIsFollowed(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let sessions = [fixture.session, fixture.observer]
            for session in sessions {
                try await fixture.rows("BEGIN ISOLATION LEVEL SERIALIZABLE", on: session)
                try await fixture.rows("SELECT count(*) FROM \(fixture.table)", on: session)
            }
            for (id, session) in sessions.enumerated() {
                try await fixture.rows("INSERT INTO \(fixture.table) VALUES (\(id))", on: session)
            }
            try await fixture.rows("COMMIT", on: fixture.observer)

            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows("COMMIT", on: fixture.session)
            }

            #expect(error.localizedDescription.contains("could not serialize access"))
            #expect(!isTrackedAsOpen(fixture))
            #expect(try await !isOpenOnServer(fixture))
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// The question leaves the transaction as it was, failed or not.
    @Test(arguments: TestServer.postgresFamily)
    func askingForTheStateChangesNothing(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let connection = try #require(fixture.session.connection as? any TransactionStateProbing)
            #expect(await connection.probeTransactionState() == .none)
            try await fixture.rows("BEGIN", on: fixture.session)
            #expect(await connection.probeTransactionState() == .open)
            try await failTransaction(fixture)
            #expect(await connection.probeTransactionState() == .open)
            try await fixture.rows("ROLLBACK", on: fixture.session)
            #expect(await connection.probeTransactionState() == .none)

            try await fixture.rows("BEGIN", on: fixture.session)
            try await fixture.rows("INSERT INTO \(fixture.table) VALUES (1)", on: fixture.session)
            #expect(await connection.probeTransactionState() == .open)
            try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    // MARK: Statements typed in the editor that undo what grids show

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.postgresFamily, [true, false])
    func aTypedRollbackTellsTheGrids(server: TestServer, toSavepoint: Bool) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.insert(1)
            try await fixture.rows("SAVEPOINT berry_user", on: fixture.session)
            try await fixture.insert(2)

            try await fixture.rows(toSavepoint ? "ROLLBACK TO SAVEPOINT berry_user" : "ROLLBACK", on: fixture.session)

            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            #expect(transaction.isActive == toSavepoint)
            #expect(await transaction.commit(session: fixture.session))
            let saved: [[BerryValue]] = toSavepoint ? [[.int(1)]] : []
            #expect(try await fixture.savedIDs() == saved)
        }
    }

    /// A prepared transaction belongs to no session and keeps its locks, so
    /// it is ended before the table is dropped. The server refuses the
    /// statement unless `max_prepared_transactions` is above zero
    /// (https://www.postgresql.org/docs/current/runtime-config-resource.html#GUC-MAX-PREPARED-TRANSACTIONS),
    /// which `Tests/docker/compose.yml` sets.
    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.postgresFamily, ["COMMIT", "ROLLBACK"])
    func aPreparedTransactionLeavesTheSession(server: TestServer, end: String) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await fixture.insert(1)

            try await fixture.rows("PREPARE TRANSACTION '\(fixture.table)'", on: fixture.session)
            let isActive = transaction.isActive
            let isOpenOnServer = try? await isOpenOnServer(fixture)
            // Sent before anything can throw.
            try await fixture.rows("\(end) PREPARED '\(fixture.table)'", on: fixture.observer)

            #expect(!isActive)
            #expect(isOpenOnServer == false)
            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            let saved: [[BerryValue]] = end == "COMMIT" ? [[.int(1)]] : []
            #expect(try await fixture.savedIDs() == saved)
        }
    }

    /// A script that brings its own transaction, imported without the app's.
    @Test(arguments: TestServer.postgresFamily)
    func anUnwrappedScriptReportsItsRolledBackCommit(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let options = TransactionScope.Options(opensTransaction: false, continueOnError: true, recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                let insert = "INSERT INTO \(fixture.table) VALUES"
                for sql in ["BEGIN", "\(insert) (1)", "\(insert) (1)", "COMMIT", "\(insert) (2)"] {
                    try await runner.run(sql)
                }
                return (0, .commit)
            }

            #expect(outcome.failures.map(\.index) == [2, 3])
            #expect(outcome.failures.last.map { isRolledBackOnCommit($0.error) } == true)
            #expect(try await fixture.savedIDs() == [[.int(2)]])
        }
    }

    // MARK: Work that comes in while a scope runs

    @Test(arguments: TestServer.postgresFamily)
    func overlappingAppliesKeepTheirOwnResult(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .eachKeepsItsOwnResult()
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aStatementStaysOutOfTheTransactionOfAnApply(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .aStatementStaysOutOfTheirTransaction()
        }
    }

    /// The drop waits for a lock while a plan is asked for. With both at once,
    /// releasing the savepoint of the drop took the other one along, and the
    /// error that followed aborted the transaction.
    @MainActor
    @Test(arguments: TestServer.postgresFamily)
    func anExplainDuringADropKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let session = fixture.session
            let dropped = fixture.table + "_two"
            try await fixture.rows("CREATE TABLE \(dropped) (id INT)", on: session)
            let transaction = TransactionController(session: session)
            #expect(await transaction.begin(session: session))
            try await fixture.insert(1)
            try await fixture.rows("BEGIN", on: fixture.observer)
            try await fixture.rows("SELECT * FROM \(dropped)", on: fixture.observer)

            let drop = Task { try await TransactionScope.runApprovedDrops(["DROP TABLE \(dropped)"], on: session) }
            try await until { session.gate.running == .drop }
            let plan = TransactionScope.stream("EXPLAIN SELECT * FROM \(fixture.table)", on: session)
            try await session.gate.untilQueued(1)
            try await fixture.rows("COMMIT", on: fixture.observer)

            try await drop.value
            for try await _ in plan.events {}
            await plan.run.value
            #expect(transaction.isActive)
            #expect(await transaction.commit(session: session), "\(transaction.lastError ?? "")")
            #expect(try await fixture.savedIDs() == [[.int(1)]])
            let exists = "SELECT to_regclass('\(dropped)') IS NOT NULL"
            #expect(try await fixture.rows(exists, on: fixture.observer) == [[.bool(false)]])
        }
    }
}
