import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Work started on a session while a `TransactionScope` runs on it, on a
/// recorded connection that keeps one of the scope's statements running. The
/// servers' side is checked by `PostgresTransactionScopeTests`,
/// `MySQLTransactionScopeTests` and `SQLServerTransactionScopeTests`.
@Suite("Overlapping work on one connection")
struct OverlappingScopeTests {
    private static let refused = DriverError.queryFailed(message: "refused", code: nil)

    /// Approves everything, once the test lets it.
    private struct Prompter: WritePrompter {
        let held = HeldStatement()
        let asked = AsyncStream<Void>.makeStream()

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            asked.continuation.yield()
            await held.hold("")
            return .approved(typed: prompt.expectedTypedName)
        }
    }

    private func dialect(_ driver: DriverID) -> any SQLDialect {
        switch driver {
        case .mysql: MySQLDialect()
        case .sqlite, .libsql: SQLiteDialect()
        default: PostgresDialect()
        }
    }

    private func withSession(
        _ driver: DriverID = .postgres, on connection: RecordedConnection, isProduction: Bool = false,
        transactions: Bool = true, isolation: isolated (any Actor)? = #isolation,
        _ body: (Session) async throws -> Void
    ) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "recorded", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: transactions), dialect: dialect(driver),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await body(session)
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    private func isUndone(_ error: (any Error)?) -> Bool {
        if case DriverError.transactionUndone? = error as? DriverError { true } else { false }
    }

    private func isCancelled(_ error: (any Error)?) -> Bool {
        if case DriverError.cancelled? = error as? DriverError { true } else { false }
    }

    // MARK: Two scopes

    /// Both join the user's transaction. The savepoint of the second must not
    /// be set before the first is released, which would take it along.
    @Test func aSecondScopeWaitsUntilTheFirstHasEnded() async throws {
        let held = HeldStatement("DROP TABLE a")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        try await withSession(on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            let drop = Task { try await TransactionScope.run(["DROP TABLE a"], on: session, changesSchema: true) }
            try await until { connection.statements.contains("DROP TABLE a") }
            let explain = Task { () throws in
                for try await _ in TransactionScope.stream("EXPLAIN SELECT 1", on: session).events {}
            }
            try await session.gate.untilQueued(1)
            #expect(connection.statements == ["BEGIN", "SAVEPOINT berrydb_apply_1", "DROP TABLE a"])

            held.release()
            _ = try await drop.value
            try await explain.value
        }
        #expect(connection.statements == [
            "BEGIN",
            "SAVEPOINT berrydb_apply_1", "DROP TABLE a", "RELEASE SAVEPOINT berrydb_apply_1",
            "SAVEPOINT berrydb_apply_2", "EXPLAIN SELECT 1", "RELEASE SAVEPOINT berrydb_apply_2",
        ])
    }

    /// The first scope fails and rolls back to its savepoint, which undoes
    /// everything after it.
    @Test func aRollbackOfOneScopeKeepsTheOther() async throws {
        let held = HeldStatement("DROP TABLE a")
        let connection = RecordedConnection(
            matching: .contains, replies: [.fails("DROP TABLE a", with: Self.refused)], hold: held.hold
        )
        try await withSession(.sqlite, on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            let drop = Task { try await TransactionScope.run(["DROP TABLE a"], on: session, changesSchema: true) }
            try await until { connection.statements.contains("DROP TABLE a") }
            let edits = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await session.gate.untilQueued(1)
            held.release()
            await #expect(throws: DriverError.self) { try await drop.value }
            #expect(try await edits.value == 1)
        }
        #expect(connection.statements.suffix(5) == [
            "ROLLBACK TO SAVEPOINT berrydb_apply_1", "RELEASE SAVEPOINT berrydb_apply_1",
            "SAVEPOINT berrydb_apply_2", "INSERT 1", "RELEASE SAVEPOINT berrydb_apply_2",
        ])
    }

    @Test func cancellingAWaitingScopeSendsNothingOfIt() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            let first = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let second = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            try await session.gate.untilQueued(1)

            second.cancel()
            #expect(isCancelled(await #expect(throws: DriverError.self) { try await second.value }))
            held.release()
            _ = try await first.value
            #expect(session.gate.isFree)
        }
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "COMMIT"])
    }

    /// A scope that cannot open leaves the connection to the next one.
    @Test func aScopeThatFailsToOpenOrEndLeavesTheConnectionFree() async throws {
        for text in ["BEGIN", "COMMIT"] {
            let connection = RecordedConnection(matching: .contains, replies: [
                .noTransactionIsOpen(.postgres), .fails(text, with: Self.refused),
            ])
            try await withSession(on: connection) { session in
                await #expect(throws: DriverError.self) { try await TransactionScope.run(["INSERT 1"], on: session) }
                #expect(session.gate.isFree)
            }
        }
    }

    // MARK: A scope inside a scope

    /// It must not wait for itself. It joins what the outer scope holds and
    /// can be undone alone.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite])
    func aNestedScopeRunsInsideTheOuterOne(driver: DriverID) async throws {
        let transactions = dialect(driver).transactions
        let begin = try #require(transactions.begin)
        let connection = RecordedConnection(matching: .contains, replies: [
            // Only the outer scope finds no transaction.
            .fails(
                (driver == .mysql ? transactions.releaseSavepoint : transactions.savepoint)("berrydb_apply_1") ?? "",
                with: Self.refused
            ),
        ])
        try await withSession(driver, on: connection) { session in
            // Each of the many steps waits for a thread, which can take longer
            // than `hangLimit` in all.
            _ = try await within(.seconds(480)) {
                try await TransactionScope.run(on: session) { runner -> (Void, TransactionScope.End) in
                    try await runner.run("INSERT 1")
                    _ = try await TransactionScope.run(on: session) { inner -> (Void, TransactionScope.End) in
                        try await inner.run("INSERT 2")
                        return ((), .rollback)
                    }
                    #expect(session.gate.running != nil)
                    try await runner.run("INSERT 3")
                    return ((), .commit)
                }
            }
            #expect(session.gate.isFree)
        }
        let name = connection.statements.contains { $0.contains("berrydb_apply_2") } ? "berrydb_apply_2" : "berrydb_apply_1"
        let undo = try #require(transactions.rollbackToSavepoint(name))
        let sent = connection.statements
        let order = [begin, "INSERT 1", "INSERT 2", undo, "INSERT 3", "COMMIT"].map { sent.firstIndex(of: $0) }
        #expect(!order.contains(nil))
        #expect(order.compactMap(\.self) == order.compactMap(\.self).sorted())
        #expect(sent.filter { $0 == begin }.count == 1)
        #expect(sent.filter { $0 == "COMMIT" }.count == 1)
    }

    /// A task a scope's body started can outlive the scope. It then waits
    /// like any other.
    @Test func whatOutlivesAScopeDoesNotKeepItsTurn() async throws {
        let held = HeldStatement("INSERT 2")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            let go = HeldStatement()
            let left = try await TransactionScope.run(on: session) { runner in
                let left = Task {
                    await go.hold("")
                    try await run("SELECT late", on: session)
                }
                return (left, .commit)
            }.value
            let second = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            try await until { connection.statements.contains("INSERT 2") }
            go.release()
            try await session.gate.untilQueued(1)
            held.release()
            _ = try await second.value
            try await left.value
        }
        #expect(connection.statementsWithoutProbe.suffix(3) == ["INSERT 2", "COMMIT", "SELECT late"])
    }

    // MARK: Plain statements

    /// Between BEGIN and COMMIT it would be undone with the scope, and a read
    /// would show rows that are not saved yet.
    @Test func aPlainStatementStaysOutOfAScopesTransaction() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.postgres), .fails("INSERT 2", with: Self.refused),
        ], hold: held.hold)
        try await withSession(on: connection) { session in
            let scope = Task { try await TransactionScope.run(["INSERT 1", "INSERT 2"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let write = Task { try await run("UPDATE t SET a = 1 WHERE id = 1", on: session) }
            try await session.gate.untilQueued(1)
            let read = Task {
                for try await _ in QueryService.selectAll(table: TableRef(name: "t"), on: session) {}
            }
            try await session.gate.untilQueued(2)
            held.release()
            await #expect(throws: DriverError.self) { try await scope.value }
            try await write.value
            try await read.value
        }
        let sent = connection.statementsWithoutProbe
        #expect(sent.prefix(4) == ["BEGIN", "INSERT 1", "INSERT 2", "ROLLBACK"])
        #expect(sent.contains("UPDATE t SET a = 1 WHERE id = 1"))
        #expect(sent.count == 6)
    }

    /// A read of the schema that fails, such as one of a table somebody
    /// dropped, would abort the scope's transaction on PostgreSQL. Inside a
    /// scope it is the scope's own.
    @Test func aReadOfTheSchemaStaysOutOfAScopesTransaction() async throws {
        let ref = TableRef(name: "t")
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold,
            tableDetail: TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: [])
        )
        try await withSession(on: connection) { session in
            let catalog = SchemaCatalog(session: session)
            let scope = Task {
                try await TransactionScope.run(on: session) { runner in
                    try await runner.run("INSERT 1")
                    return (try await catalog.tableDetail(ref), .commit)
                }
            }
            try await until { connection.statements.contains("INSERT 1") }
            let read = Task { try await catalog.tableDetail(ref) }
            let list = Task { try await catalog.objects() }
            try await session.gate.untilQueued(2)

            held.release()
            #expect(try await within { try await scope.value.value.ref } == ref)
            #expect(try await read.value.ref == ref)
            // The recorded connection has no list to give.
            await #expect(throws: DriverError.self) { try await list.value }
            #expect(session.gate.isFree)
        }
    }

    /// Completion reads columns as the user types. Nobody waits for them, so
    /// Cancel must not take them for an action to give up.
    @Test func aReadForCompletionWaitsQuietly() async throws {
        let ref = TableRef(name: "t")
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold,
            tableDetail: TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: [])
        )
        try await withSession(on: connection) { session in
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let read = Task { try await SchemaCatalog(session: session).tableDetail(ref, quietly: true) }
            try await session.gate.untilQueued(1)
            #expect(session.gate.waiting == nil)
            held.release()
            _ = try await scope.value
            #expect(try await read.value.ref == ref)
        }
    }

    // MARK: Dumping and restoring

    private func withFile(_ text: String, _ body: (URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-overlap-\(UUID().uuidString).sql")
        try Data(text.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url)
    }

    /// A read of an object that is gone would abort the scope's transaction
    /// on PostgreSQL.
    @Test func aDumpReadsTheSchemaOutsideAScopesTransaction() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            try await withFile("") { url in
                let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
                try await until { connection.statements.contains("INSERT 1") }
                let dump = Task {
                    try await BackupService.backupSQL(
                        session: session, objects: [SchemaObject(kind: .table, name: "t")], to: url
                    )
                }
                try await session.gate.untilQueued(1)
                held.release()
                _ = try await scope.value
                // The recorded connection has no DDL to give.
                await #expect(throws: DriverError.self) { try await dump.value }
            }
        }
    }

    /// Going on would leave a hole in what is restored.
    @Test func aRestoreWhoseWaitIsStoppedEnds() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            try await withFile("CREATE TABLE r (id INT);\nINSERT INTO r VALUES (1);\n") { url in
                let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
                try await until { connection.statements.contains("INSERT 1") }
                let restore = Task { try await SQLScriptRunner.run(url, on: session, options: .init(stopOnError: false)) }
                try await session.gate.untilQueued(1)
                session.gate.stopWaiting()
                held.release()
                _ = try await scope.value
                let result = try await restore.value
                #expect(result.succeeded == 0)
                #expect(result.stoppedBy?.line == 1)
                #expect(result.kept == 0)
            }
        }
        #expect(!connection.statements.contains { $0.contains("INTO r") })
    }

    /// It runs on another connection, so it neither waits nor holds others up.
    @Test func aStatementOnAnotherConnectionDoesNotWait() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        let other = RecordedConnection(matching: .contains)
        try await withSession(on: connection) { session in
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            try await within {
                for try await _ in QueryService.execute("SELECT 1", on: session, via: { other.execute($0) }) {}
            }
            held.release()
            _ = try await scope.value
        }
    }

    /// An engine such as DynamoDB takes statements at the same time, and
    /// there is no transaction to stay out of.
    @Test func nothingWaitsWithoutTransactions() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        try await withSession(on: connection, transactions: false) { session in
            let first = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            _ = try await within { try await TransactionScope.run(["INSERT 2"], on: session) }
            held.release()
            _ = try await first.value
        }
    }

    /// A script run without a transaction of its own can take hours, and each
    /// of its statements stands alone. Its end must not touch what a scope
    /// between two of them has open.
    @Test func aScriptWithoutATransactionLetsOthersInBetween() async throws {
        let held = HeldStatement("INSERT 2")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            let go = HeldStatement()
            let script = Task {
                try await TransactionScope.run(on: session, options: .init(opensTransaction: false)) { runner in
                    try await runner.run("INSERT 1")
                    await go.hold("")
                    return (0, .commit)
                }
            }
            try await until { connection.statements.contains("INSERT 1") }
            let edits = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            try await until { connection.statements.contains("INSERT 2") }
            go.release()
            _ = try await script.value
            #expect(SessionStateTracker.shared.openTransactionOrigin(for: session.id) == .scope)
            held.release()
            _ = try await edits.value
        }
        #expect(connection.statementsWithoutProbe == ["INSERT 1", "BEGIN", "INSERT 2", "COMMIT"])
    }

    /// What the check found has to hold until the read has run. On PostgreSQL
    /// a scope that drops a column in between would make the read fail, and
    /// with it the user's transaction.
    @Test(arguments: [true, false])
    func nothingRunsBetweenAReadAndItsCheck(allows: Bool) async throws {
        let scopes = HeldStatement("INSERT 1")
        let check = HeldStatement()
        let connection = RecordedConnection(matching: .contains, hold: scopes.hold)
        try await withSession(on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            let first = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let read = Task {
                let events = QueryService.selectAll(table: TableRef(name: "t"), on: session) {
                    for try await _ in session.connection.execute("CHECK") {}
                    await check.hold("")
                    if !allows { throw Self.refused }
                }
                for try await _ in events {}
            }
            try await session.gate.untilQueued(1)
            #expect(!connection.statements.contains("CHECK"))

            scopes.release()
            _ = try await first.value
            try await until { connection.statements.contains("CHECK") }
            let second = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            let statement = Task { try await run("DELETE FROM t WHERE id = 1", on: session) }
            try await session.gate.untilQueued(2)
            check.release()
            if allows { try await read.value } else { await #expect(throws: DriverError.self) { try await read.value } }
            _ = try await second.value
            try await statement.value

            let asked = try #require(connection.statements.firstIndex(of: "CHECK"))
            #expect(connection.statements[asked + 1].hasPrefix("SELECT") == allows)
            #expect(connection.statements.contains { $0.contains(#"FROM "t""#) } == allows)
        }
    }

    /// A SELECT sent for a reader that is gone is cancelled on the server at
    /// once, and on PostgreSQL that aborts the user's transaction.
    @Test func aReadGivenUpDuringItsCheckIsNotSent() async throws {
        let check = HeldStatement()
        let connection = RecordedConnection(matching: .contains)
        try await withSession(on: connection) { session in
            let read = Task {
                let events = QueryService.selectAll(table: TableRef(name: "t"), on: session) {
                    for try await _ in session.connection.execute("CHECK") {}
                    await check.hold("")
                }
                for try await _ in events {}
            }
            try await until { connection.statements.contains("CHECK") }
            #expect(session.gate.running == .statement)
            read.cancel()
            _ = await read.result

            try await run("SELECT 1", on: session)
            #expect(connection.statements == ["CHECK", "SELECT 1"])
        }
    }

    /// The user did not ask for such a read, so Stop is not about it.
    @Test func aReadWithACheckWaitsQuietly() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let read = Task {
                for try await _ in QueryService.selectAll(table: TableRef(name: "t"), on: session, check: {}) {}
            }
            try await session.gate.untilQueued(1)
            #expect(session.gate.waiting == nil)

            held.release()
            _ = try await scope.value
            try await read.value
        }
    }

    // MARK: The user's transaction goes while others wait

    /// Run after it, they would be saved although the transaction they were
    /// meant for was undone.
    @Test func whatWaitedForALostTransactionIsNotRun() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 1", with: Self.refused), .fails("ROLLBACK TO", with: Self.refused),
        ], hold: held.hold)
        try await withSession(on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            let first = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let scope = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            try await session.gate.untilQueued(1)
            let statement = Task { try await run("DELETE FROM t WHERE id = 1", on: session) }
            try await session.gate.untilQueued(2)

            held.release()
            await #expect(throws: OpenTransactionLost.self) { try await first.value }
            #expect(isUndone(await #expect(throws: DriverError.self) { try await scope.value }))
            #expect(isUndone(await #expect(throws: DriverError.self) { try await statement.value }))
            #expect(!connection.statements.contains { $0.contains("INSERT 2") || $0.contains("DELETE") })
            // Asked for again, it runs.
            try await run("DELETE FROM t WHERE id = 1", on: session)
        }
    }

    /// ROLLBACK TO keeps the transaction open, and whoever asked for it knows
    /// of it, so what came after it runs.
    @Test func whatWaitedBehindARollbackThatWasAskedForRuns() async throws {
        let held = HeldStatement("ROLLBACK TO user_point")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        try await withSession(on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            try await run("SAVEPOINT user_point", on: session)
            let undo = Task { try await run("ROLLBACK TO user_point", on: session) }
            try await until { connection.statements.contains("ROLLBACK TO user_point") }
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await session.gate.untilQueued(1)

            held.release()
            try await undo.value
            #expect(try await scope.value == 1)
        }
    }

    /// The second press finds nothing left to roll back. Another ROLLBACK
    /// would fail on SQLite and SQL Server.
    @MainActor
    @Test(arguments: [true, false])
    func aSecondPressFindsTheTransactionEnded(commits: Bool) async throws {
        let held = HeldStatement("ROLLBACK")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        try await withSession(on: connection) { session in
            let controller = TransactionController(session: session)
            #expect(await controller.begin(session: session))
            let first = Task { await controller.rollback(session: session) }
            try await until { connection.statements.contains("ROLLBACK") }
            let second = Task {
                commits ? await controller.commit(session: session) : await controller.rollback(session: session)
            }
            try await session.gate.untilQueued(1)

            held.release()
            #expect(await first.value)
            #expect(await second.value)
            #expect(controller.lastError == nil)
        }
        #expect(connection.statements.last == "ROLLBACK")
        #expect(connection.statements.count { $0 == "ROLLBACK" } == 1)
    }

    /// libSQL's next statement would run on a new stream of the server,
    /// outside the transaction that went with the old one.
    @Test func whatWaitedForALostConnectionIsNotRun() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("INSERT 1", with: DriverError.connectionLost("gone")),
        ], hold: { sql in
            await held.hold(sql)
        })
        await connection.reportServerTransactionState(.open)
        try await withSession(.libsql, on: connection) { session in
            #expect(await TransactionController(session: session).begin(session: session))
            let first = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let second = Task { try await TransactionScope.run(["INSERT 2"], on: session) }
            try await session.gate.untilQueued(1)
            await connection.reportServerTransactionState(.none)
            held.release()
            await #expect(throws: DriverError.self) { try await first.value }
            #expect(isUndone(await #expect(throws: DriverError.self) { try await second.value }))
        }
        #expect(!connection.statements.contains("INSERT 2"))
    }

    // MARK: Approval

    /// A dialog can stay on screen for as long as the user likes.
    @Test func nothingWaitsForAnApprovalDialog() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let prompter = Prompter()
        try await withSession(on: connection, isProduction: true) { session in
            var edits = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
            edits.stageDelete(pk: ["id": .int(1)])
            let statements = edits.statements(dialect: session.dialect)
            let asking = Task { await QueryService.authorize(statements, on: session, presenter: prompter) }
            for await _ in prompter.asked.stream { break }
            #expect(session.gate.isFree)
            try await within { try await run("SELECT 1", on: session) }
            prompter.held.release()
            let authorization = try #require(await asking.value)
            #expect(try await edits.apply(on: session, authorization: authorization).statements == 1)
        }
    }

    // MARK: The app's own transaction control

    /// It would end the transaction under the scope.
    @MainActor
    @Test func commitAndRollbackAreRefusedWhileAScopeRuns() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(matching: .contains, hold: held.hold)
        try await withSession(on: connection) { session in
            let controller = TransactionController(session: session)
            #expect(await controller.begin(session: session))
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }

            #expect(await !controller.commit(session: session))
            #expect(controller.lastError == DriverError.changeRunning.localizedDescription)
            #expect(await !controller.rollback(session: session))
            #expect(controller.lastError == DriverError.changeRunning.localizedDescription)
            #expect(controller.isActive)
            #expect(connection.statements.last == "INSERT 1")

            held.release()
            _ = try await scope.value
            #expect(await controller.commit(session: session))
            #expect(controller.lastError == nil)
        }
        #expect(connection.statements.last == "COMMIT")
    }

    /// Two editors run in manual mode while an import holds the connection.
    /// A second BEGIN would commit the first editor's work on MySQL.
    @MainActor
    @Test func twoRunsThatWaitOpenOneTransaction() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.mysql)], hold: held.hold
        )
        try await withSession(.mysql, on: connection) { session in
            let controller = TransactionController(session: session)
            controller.autoCommit = false
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let runs = [1, 2].map { _ in Task { await controller.beginIfNeeded(session: session) } }
            try await session.gate.untilQueued(2)
            held.release()
            _ = try await scope.value
            for run in runs { #expect(await run.value) }
            #expect(controller.isActive)
        }
        #expect(connection.statementsWithoutProbe == [
            "START TRANSACTION", "INSERT 1", "COMMIT", "START TRANSACTION",
        ])
    }

    /// The run must not go on without the transaction it asked for.
    @MainActor
    @Test func aBeginThatStopsWaitingReportsIt() async throws {
        let held = HeldStatement("INSERT 1")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        try await withSession(on: connection) { session in
            let controller = TransactionController(session: session)
            controller.autoCommit = false
            let scope = Task { try await TransactionScope.run(["INSERT 1"], on: session) }
            try await until { connection.statements.contains("INSERT 1") }
            let begin = Task { await controller.beginIfNeeded(session: session) }
            try await session.gate.untilQueued(1)
            session.gate.stopWaiting()
            #expect(await !begin.value)
            #expect(controller.lastError == DriverError.cancelled.localizedDescription)
            held.release()
            _ = try await scope.value
        }
        #expect(connection.statementsWithoutProbe == ["BEGIN", "INSERT 1", "COMMIT"])
    }
}
