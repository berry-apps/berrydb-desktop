import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Implicit commits on every server of `TestServer.mysqlFamily`. MySQL and
/// MariaDB commit the open transaction at a schema change
/// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html,
/// https://mariadb.com/kb/en/sql-statements-that-cause-an-implicit-commit/),
/// so what the app reports as saved or undone has to come from the server.
/// Rows are read on a second session, which sees committed rows only.
@Suite("MySQL transaction scope", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTransactionScopeTests {
    private struct Fixture: Sendable {
        let session: Session
        let observer: Session
        let table: String

        func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        func savedIDs() async throws -> [[BerryValue]] {
            try await rows("SELECT id FROM `\(table)` ORDER BY id", on: observer)
        }
    }

    /// Runs `body` with a table `(id INT PRIMARY KEY)` of its own.
    private func withTable(
        on server: TestServer, isolation: isolated (any Actor)? = #isolation,
        _ body: (Fixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let config = ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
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
        // Held until the tables are dropped.
        var failure: (any Error)?
        do {
            _ = try await fixture.rows("CREATE TABLE `\(table)` (id INT PRIMARY KEY) ENGINE = InnoDB", on: session)
            try await body(fixture)
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("ROLLBACK", on: session)
        _ = try? await fixture.rows("DROP TABLE IF EXISTS `\(table)`, `\(table)_two`", on: session)
        await manager.close(observer.id)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// The second column's type does not exist. Both columns are clauses of
    /// one ALTER TABLE, so the first is not added either. The server commits
    /// each statement by itself, so as two statements the first would stay.
    @Test(arguments: TestServer.mysqlFamily)
    func alterFailureLeavesNothingApplied(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let ref = TableRef(name: fixture.table)
            let introspector = fixture.observer.connection.introspector
            let original = TableDesign(detail: try await introspector.tableDetail(ref))
            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT"))
            edited.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))

            await #expect(throws: DriverError.self) {
                try await TableAlteration(original: original, edited: edited, driver: .mysql).apply(on: fixture.session)
            }

            #expect(try await introspector.tableDetail(ref).columns.map(\.name) == ["id"])
        }
    }

    /// The index names a column the new table does not have. The table is
    /// committed by then, and the error has to say so.
    @Test(arguments: TestServer.mysqlFamily)
    func createFailureReportsTheTableThatStays(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let created = fixture.table + "_two"
            let design = TableDesign(
                name: created, columns: [ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true)],
                indexes: [IndexDesign(name: "idx_missing", columns: ["missing"])]
            )

            let error = try await #require(throws: PartialApplyError.self) {
                try await design.apply(on: fixture.session)
            }

            #expect(error.applied.count == 1)
            #expect(error.applied.first?.contains(created) == true)
            #expect(error.total == 2)
            let detail = try await fixture.observer.connection.introspector.tableDetail(TableRef(name: created))
            #expect(detail.columns.map(\.name) == ["id"])
        }
    }

    /// A script of row changes only is undone as a whole.
    @Test(arguments: TestServer.mysqlFamily)
    func continueOnErrorRollsBackAScriptWithoutDDL(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                for (offset, id) in [1, 1, 2].enumerated() {
                    try await runner.run("INSERT INTO `\(fixture.table)` VALUES (\(id))", line: offset + 1)
                }
                return (0, .rollback)
            }

            #expect(outcome.failures.map(\.line) == [2])
            #expect(outcome.isAtomic)
            #expect(outcome.kept == 0)
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The CREATE saves the row before it, so a rollback undoes neither.
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func aSchemaChangeInAScriptIsReportedAsSaved(server: TestServer, continueOnError: Bool) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let options = TransactionScope.Options(continueOnError: continueOnError, recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                for sql in [
                    "INSERT INTO `\(table)` VALUES (1)", "CREATE TABLE `\(table)_two` (id INT)",
                    "INSERT INTO `\(table)` VALUES (2)",
                ] {
                    try await runner.run(sql)
                }
                return (0, .rollback)
            }

            #expect(!outcome.isAtomic)
            #expect(outcome.kept == 3)
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
        }
    }

    /// The procedure turns autocommit off, so the server opens a transaction
    /// of its own after the CREATE, and the row in it is saved only by the
    /// COMMIT the scope still sends. With autocommit on that COMMIT finds
    /// nothing open and is accepted.
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func aCommitAfterASchemaChangeSavesTheRest(server: TestServer, autocommit: Bool) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            _ = try await fixture.rows(
                "CREATE PROCEDURE `\(table)_mode`() SET autocommit = \(autocommit ? 1 : 0)", on: fixture.observer
            )
            let options = TransactionScope.Options(recordHistory: false)
            let outcome: TransactionScope.Outcome<Int>
            do {
                outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                    for sql in [
                        "CALL `\(table)_mode`()", "INSERT INTO `\(table)` VALUES (1)",
                        "CREATE TABLE `\(table)_two` (id INT)", "INSERT INTO `\(table)` VALUES (2)",
                    ] {
                        try await runner.run(sql)
                    }
                    return (0, .commit)
                }
            } catch {
                _ = try? await fixture.rows("DROP PROCEDURE `\(table)_mode`", on: fixture.observer)
                throw error
            }
            _ = try await fixture.rows("DROP PROCEDURE `\(table)_mode`", on: fixture.observer)

            #expect(!outcome.isAtomic)
            #expect(outcome.kept == 4)
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
        }
    }

    /// With autocommit off a transaction is always open, so a script's
    /// schema change is refused instead of committing what the user has not
    /// decided on. The START TRANSACTION sent before did commit it.
    @Test(arguments: TestServer.mysqlFamily)
    func aSchemaChangeIsRefusedWithAutocommitOff(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            for sql in ["SET autocommit = 0", "INSERT INTO `\(table)` VALUES (1)"] {
                _ = try await fixture.rows(sql, on: fixture.session)
            }

            await #expect(throws: OpenTransactionRefusal.statementMayCommitWithoutAutocommit(line: 2)) {
                try await TransactionScope.run(on: fixture.session) { runner in
                    try await runner.run("INSERT INTO `\(table)` VALUES (2)", line: 1)
                    try await runner.run("CREATE TABLE `\(table)_two` (id INT)", line: 2)
                    return (0, .commit)
                }
            }

            #expect(try await fixture.savedIDs() == [])
            _ = try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// A production import reads one row of the table first, then asks. In a
    /// transaction opened from the toolbar its rows wait for the COMMIT.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily)
    func aProductionCSVImportJoinsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let empty = try await ProductionCSVImport.prompt(importing: [1], into: table, on: fixture.session)
            #expect(empty.estimate == ProductionCSVImport.estimate(1, into: table, .empty))

            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            let prompt = try await ProductionCSVImport.prompt(importing: [2, 3], into: table, on: fixture.session)
            #expect(prompt.estimate == ProductionCSVImport.estimate(2, into: table, .holdsRows))
            #expect(prompt.expectedTypedName == server.database)
            #expect(try await fixture.savedIDs() == [[.int(1)]])

            #expect(await transaction.commit(session: fixture.session))
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)], [.int(3)]])
        }
    }

    /// Servers differ in which refused schema changes commit first, so the
    /// report is compared with the rows another session sees.
    @Test(arguments: TestServer.mysqlFamily)
    func aRefusedSchemaChangeIsReportedAsTheServerLeftIt(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            for (offset, sql) in ["DROP TABLE `\(table)_missing`", "CREATE TABLE `\(table)` (id INT)", "CREATE TABLE"].enumerated() {
                let outcome = try await TransactionScope.run(on: fixture.session) { runner -> (Bool, TransactionScope.End) in
                    try await runner.run("INSERT INTO `\(table)` VALUES (\(offset))")
                    do {
                        try await runner.run(sql)
                    } catch {
                        return (true, .rollback)
                    }
                    return (false, .rollback)
                }

                #expect(outcome.value, "\(server.label) accepted \(sql)")
                let saved = try await fixture.savedIDs().contains([.int(Int64(offset))])
                #expect(saved == !outcome.isAtomic, "\(server.label): \(sql)")
                #expect(outcome.kept == (saved ? 1 : 0), "\(server.label): \(sql)")
            }
        }
    }

    /// The server skips the comment for a newer version and commits, so a
    /// script must not get such a text through.
    @Test(arguments: TestServer.mysqlFamily, ["/*!999999 SELECT 1 */ COMMIT", "/*!999999 SHOW /* a */ SELECT */ COMMIT"])
    func aCommitBehindASkippedCommentIsRefused(server: TestServer, commit: String) async throws {
        try await withTable(on: server) { fixture in
            await #expect(throws: TransactionControlRefused.self) {
                try await TransactionScope.run(on: fixture.session) { runner in
                    try await runner.run("INSERT INTO `\(fixture.table)` VALUES (1)")
                    try await runner.run(commit, line: 2)
                    return (0, .commit)
                }
            }
            #expect(try await fixture.savedIDs() == [])

            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (2)", on: fixture.session)
            _ = try await fixture.rows(commit, on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(2)]])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aCommitInsideACommentEndsTheUsersTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            func isOpen() -> Bool { SessionStateTracker.shared.state(for: fixture.session.id).hasOpenTransaction }
            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)
            #expect(isOpen())

            _ = try await fixture.rows("/*!50100 COMMIT */", on: fixture.session)
            #expect(!isOpen())
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// How often what a session applied was announced as undone.
    private final class Announcements: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.withLock { calls } }
        func add() { lock.withLock { calls += 1 } }
    }

    /// The servers run different comments of this list, and `SELECT 1 COMMIT`
    /// names a column. What each one did is read from the rows: what is left
    /// on the session, and whether a row written next is saved at once.
    @Test(arguments: TestServer.mysqlFamily, [
        "/*!50100 ROLLBACK */", "/*!50100 ROLLBACK TO berry_user */", "/*!50100 COMMIT */", "/*!50100 SELECT 1 */ COMMIT",
        "/*!50100 SELECT 1 */ ROLLBACK", "/*!80000 ROLLBACK */", "/*!80000 SELECT 1 */ COMMIT", "/*!80000 SELECT 1 */ ROLLBACK",
        "/*M!100100 ROLLBACK */", "/*M!100100 SELECT 1 */ COMMIT", "/*M!100100 SELECT 1 */ ROLLBACK",
        "/*!999999 SELECT 1 */ ROLLBACK", "ROLLBACK /*!80000 TO berry_user */", "ROLLBACK /*M!100100 TO berry_user */",
        "/*!999999 SHOW '/*' */ SELECT ' */ ROLLBACK -- '", "/*! BEGIN NOT ATOMIC ROLLBACK; END */",
        "BEGIN /*M!100100 NOT ATOMIC */ ROLLBACK; END",
    ])
    func aCommandInsideACommentIsFollowed(server: TestServer, sql: String) async throws {
        try await withTable(on: server) { fixture in
            let tracker = SessionStateTracker.shared
            let id = fixture.session.id
            let table = fixture.table
            let announcements = Announcements()
            let observation = tracker.observe(sessionID: id) { if case .undone = $0 { announcements.add() } }
            for sql in [
                "START TRANSACTION", "INSERT INTO `\(table)` VALUES (1)", "SAVEPOINT berry_user", "INSERT INTO `\(table)` VALUES (2)",
            ] {
                _ = try await fixture.rows(sql, on: fixture.session)
            }
            #expect(tracker.state(for: id).hasOpenTransaction)

            var refusal: (any Error)?
            do { _ = try await fixture.rows(sql, on: fixture.session) } catch { refusal = error }
            let isShownOpen = tracker.state(for: id).hasOpenTransaction

            let left = try await fixture.rows("SELECT id FROM `\(table)` ORDER BY id", on: fixture.session)
            _ = try await fixture.rows("INSERT INTO `\(table)` VALUES (3)", on: fixture.session)
            let isOpen = try await !fixture.savedIDs().contains([.int(3)])
            let wasUndone = left != [[.int(1)], [.int(2)]]
            let did = "\(server.label): \(sql) left \(left), open \(isOpen), error \(refusal.map { "\($0)" } ?? "none")"
            #expect(isShownOpen == isOpen, "\(did)")
            #expect(announcements.count == (wasUndone ? 1 : 0), "\(did)")
            #expect(tracker.undoneCount(for: id) == 0, "\(did)")
            if sql.hasPrefix("/*!50100") {
                #expect(refusal == nil, "\(did)")
                let staysOpen = sql.contains("TO") || sql.contains("SELECT")
                #expect(isOpen == staysOpen, "\(did)")
                #expect(wasUndone == sql.hasPrefix("/*!50100 ROLLBACK"), "\(did)")
            }
            withExtendedLifetime(observation) {}
        }
    }

    @Test(arguments: TestServer.mysqlFamily, [
        "/*!50100 START TRANSACTION */", "/*!50100 BEGIN */", "/*!50100 SET autocommit = 0 */", "/*!80000 START TRANSACTION */",
        "/*M!100100 BEGIN */", "/*!80000 SELECT 1 */ BEGIN", "/*M!100100 SELECT 1 */ BEGIN", "/*!999999 SELECT 1 */ BEGIN",
        "/*!80000 SET autocommit = 0 */", "/*M!100100 SET autocommit = 0 */",
        "/*! BEGIN NOT ATOMIC SET @berry = 1; END */", "BEGIN /*M!100100 NOT ATOMIC */ SET @berry = 1; END",
    ])
    func aTransactionOpenedInsideACommentIsShown(server: TestServer, sql: String) async throws {
        try await withTable(on: server) { fixture in
            var refusal: (any Error)?
            do { _ = try await fixture.rows(sql, on: fixture.session) } catch { refusal = error }
            let state = SessionStateTracker.shared.state(for: fixture.session.id)

            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)
            let isOpen = try await fixture.savedIDs().isEmpty
            let did = "\(server.label): \(sql) open \(isOpen), error \(refusal.map { "\($0)" } ?? "none")"
            #expect(state.hasOpenTransaction == isOpen, "\(did)")
            let isAutocommitOff = isOpen && sql.contains("autocommit")
            #expect(state.isAutocommitOff == isAutocommitOff, "\(did)")
            if sql.hasPrefix("/*!50100") || sql.hasPrefix("/*!999999") { #expect(isOpen, "\(did)") }
        }
    }

    /// The server is asked right after a statement that may have ended the
    /// transaction, and its answer must not read as autocommit being on.
    @Test(arguments: TestServer.mysqlFamily, [
        "/*!80000 SELECT 1 */ COMMIT", "/*M!100100 SELECT 1 */ COMMIT", "/*!80000 SELECT 1 */ ROLLBACK",
        "/*!80000 SET autocommit = 1 */", "/*M!100100 SET autocommit = 1 */",
    ])
    func autocommitOffIsFollowedPastACommandInAComment(server: TestServer, sql: String) async throws {
        try await withTable(on: server) { fixture in
            _ = try await fixture.rows("SET autocommit = 0", on: fixture.session)
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)
            _ = try await fixture.rows(sql, on: fixture.session)
            let state = SessionStateTracker.shared.state(for: fixture.session.id)

            let isOff = try await fixture.rows("SELECT @@autocommit", on: fixture.session) == [[.int(0)]]
            #expect(state.isAutocommitOff == isOff, "\(server.label): \(sql)")
            #expect(state.hasOpenTransaction == isOff, "\(server.label): \(sql)")
            if !sql.contains("autocommit") { #expect(isOff, "\(server.label): \(sql)") }
        }
    }

    /// `mayCommitImplicitly` decides which statements get a savepoint to
    /// probe with, so a statement it calls safe must keep the transaction.
    @Test(arguments: TestServer.mysqlFamily)
    func statementsReadAsSafeKeepTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let transactions = fixture.session.dialect.transactions
            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            for sql in [
                "INSERT INTO `\(table)` VALUES (1)", "REPLACE INTO `\(table)` VALUES (1)", "UPDATE `\(table)` SET id = 2",
                "DELETE FROM `\(table)`", "SELECT 1", "WITH c AS (SELECT 1) SELECT * FROM c", "SHOW TABLES",
                "EXPLAIN SELECT 1", "DESCRIBE `\(table)`", "DO 1", "SET NAMES utf8mb4", "SET @berry = 1",
                "CREATE TEMPORARY TABLE `\(table)_temp` (id INT)", "DROP TEMPORARY TABLE `\(table)_temp`",
                "/*!40101 SET @berry = 2 */",
            ] {
                #expect(!transactions.mayCommitImplicitly(sql))
                _ = try await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)
                _ = try await fixture.rows(sql, on: fixture.session)
                do {
                    _ = try await fixture.rows("RELEASE SAVEPOINT berry_probe", on: fixture.session)
                } catch {
                    Issue.record("\(server.label): \(sql) ended the transaction: \(error)")
                    _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
                }
            }
            _ = try await fixture.rows("ROLLBACK", on: fixture.session)
        }
    }

    // MARK: Inside a transaction that is already open

    private func insert(_ ids: Int64..., into fixture: Fixture) async throws {
        var changes = ChangeSet(table: TableRef(name: fixture.table), pkColumns: ["id"])
        for id in ids { changes.stageInsert(values: ["id": .int(id)]) }
        try await changes.apply(on: fixture.session)
    }

    /// The scope asks whether a transaction is open by releasing a savepoint
    /// it has just set. Outside one the server has already forgotten it.
    @Test(arguments: TestServer.mysqlFamily)
    func aSavepointOutsideATransactionIsForgotten(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            func isRemembered() async throws -> Bool {
                _ = try await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)
                do {
                    _ = try await fixture.rows("RELEASE SAVEPOINT berry_probe", on: fixture.session)
                    return true
                } catch DriverError.queryFailed {
                    return false
                }
            }
            #expect(try await !isRemembered())
            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            #expect(try await isRemembered())
            _ = try await fixture.rows("ROLLBACK", on: fixture.session)
            #expect(try await !isRemembered())
            _ = try await fixture.rows("SET autocommit = 0", on: fixture.session)
            #expect(try await isRemembered())
        }
    }

    @MainActor
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func gridApplyDoesNotCommitManualTransaction(server: TestServer, commits: Bool) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)

            try await insert(2, into: fixture)
            await #expect(throws: DriverError.self) { try await insert(3, 1, into: fixture) }
            #expect(try await fixture.savedIDs() == [])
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

    /// The designer's ALTER would save the row for good.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily)
    func aDesignerIsRefusedInAManualTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)
            let original = TableDesign(name: fixture.table, columns: [
                ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
            ])
            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT"))

            await #expect(throws: OpenTransactionRefusal.schemaChange) {
                try await TableAlteration(original: original, edited: edited, driver: .mysql).apply(on: fixture.session)
            }

            #expect(await transaction.rollback(session: fixture.session))
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The sidebar's Drop and Truncate and the Users screen's Drop each
    /// commit the open transaction, so they are refused in one, and the row
    /// written in it is still the user's to undo.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func dropsAreRefusedInAnOpenTransaction(server: TestServer, isManual: Bool) async throws {
        try await withTable(on: server) { fixture in
            let other = fixture.table + "_two"
            let user = fixture.table
            _ = try await fixture.rows("CREATE TABLE `\(other)` (id INT)", on: fixture.observer)
            _ = try await fixture.rows("CREATE USER '\(user)'@'%'", on: fixture.observer)
            let database = try #require(server.database)
            let dialect = fixture.session.dialect
            let statements = try [
                #require(dialect.dropObjectSQL(kind: .table, ref: TableRef(database: database, name: other))),
                dialect.truncateSQL(TableRef(database: database, name: other)),
                #require(dialect.dropUserSQL(username: user, host: "%")),
            ]
            var failure: (any Error)?
            do {
                let transaction = TransactionController(session: fixture.session)
                if isManual {
                    #expect(await transaction.begin(session: fixture.session))
                } else {
                    _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
                }
                _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)

                for sql in statements {
                    await #expect(throws: isManual ? OpenTransactionRefusal.schemaChange : .openedElsewhere) {
                        try await TransactionScope.runApprovedDrops([sql], on: fixture.session)
                    }
                }

                #expect(transaction.isActive)
                #expect(try await fixture.savedIDs() == [])
                #expect(await transaction.rollback(session: fixture.session))
                #expect(try await fixture.savedIDs() == [])
                // Without a transaction each of them runs, the drops last.
                for sql in [statements[1], statements[0], statements[2]] {
                    try await TransactionScope.runApprovedDrops([sql], on: fixture.session)
                }
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("DROP USER IF EXISTS '\(user)'@'%'", on: fixture.observer)
            if let failure { throw failure }
        }
    }

    /// Each drop is saved by itself, so the error names the table that is
    /// gone.
    @Test(arguments: TestServer.mysqlFamily)
    func aFailedDropReportsTheTablesThatAreGone(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let database = try #require(server.database)
            let statements = ["", "_missing", "_two"].map { "DROP TABLE `\(database)`.`\(fixture.table)\($0)`;" }
            _ = try await fixture.rows("CREATE TABLE `\(fixture.table)_two` (id INT)", on: fixture.observer)

            let error = try await #require(throws: PartialApplyError.self) {
                try await TransactionScope.runApprovedDrops(statements, on: fixture.session)
            }

            #expect(error.applied.count == 1)
            #expect(error.applied.first?.contains(fixture.table) == true)
            #expect(error.failedAt.index == 1)
            let left = try await fixture.rows(
                "SELECT table_name FROM information_schema.tables WHERE table_name LIKE '\(fixture.table)%'", on: fixture.observer
            )
            #expect(left == [[.text(fixture.table + "_two")]])
        }
    }

    // MARK: A transaction the server ends without a COMMIT or ROLLBACK

    /// The next run opens a transaction again, so its row waits for a COMMIT.
    @MainActor
    private func expectTheNextRunToBeUndecided(
        _ transaction: TransactionController, _ fixture: Fixture, saved: [[BerryValue]]
    ) async throws {
        #expect(!transaction.isActive)
        #expect(await transaction.beginIfNeeded(session: fixture.session))
        _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (900)", on: fixture.session)
        #expect(try await fixture.savedIDs() == saved)
        #expect(await transaction.rollback(session: fixture.session))
        #expect(try await fixture.savedIDs() == saved)
    }

    /// Two transactions wait for each other's row, and InnoDB rolls back the
    /// one that changed fewer rows as a whole
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-deadlock-detection.html).
    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.mysqlFamily)
    func aDeadlockEndsTheManualTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            _ = try await fixture.rows("INSERT INTO `\(table)` VALUES (1), (2)", on: fixture.observer)
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            transaction.autoCommit = false
            #expect(await transaction.beginIfNeeded(session: fixture.session))
            _ = try await fixture.rows("UPDATE `\(table)` SET id = 11 WHERE id = 1", on: fixture.session)
            let many = (100..<200).map { "(\($0))" }.joined(separator: ", ")
            for sql in ["START TRANSACTION", "INSERT INTO `\(table)` VALUES \(many)", "DELETE FROM `\(table)` WHERE id = 2"] {
                _ = try await fixture.rows(sql, on: fixture.observer)
            }

            async let other = fixture.rows("DELETE FROM `\(table)` WHERE id = 1", on: fixture.observer)
            let error = try await #require(throws: DriverError.self) {
                try await fixture.rows("DELETE FROM `\(table)` WHERE id = 2", on: fixture.session)
            }
            _ = try await other
            _ = try await fixture.rows("ROLLBACK", on: fixture.observer)

            #expect(error.localizedDescription.contains("Deadlock"))
            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            try await expectTheNextRunToBeUndecided(transaction, fixture, saved: [[.int(1)], [.int(2)]])
        }
    }

    /// A schema change typed in the editor saves the transaction.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily)
    func aTypedSchemaChangeEndsTheManualTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            transaction.autoCommit = false
            #expect(await transaction.beginIfNeeded(session: fixture.session))
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)

            _ = try await fixture.rows("CREATE TABLE `\(fixture.table)_two` (id INT)", on: fixture.session)

            try await expectTheNextRunToBeUndecided(transaction, fixture, saved: [[.int(1)]])
        }
    }

    /// InnoDB undoes only the statement here, so the transaction goes on.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily)
    func aRefusedStatementKeepsTheManualTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            _ = try await fixture.rows("INSERT INTO `\(fixture.table)` VALUES (1)", on: fixture.session)

            for sql in ["INSERT INTO `\(fixture.table)` VALUES (1)", "SELECT nonsense FROM"] {
                await #expect(throws: DriverError.self) { try await fixture.rows(sql, on: fixture.session) }
                #expect(transaction.isActive)
            }

            #expect(try await fixture.savedIDs() == [])
            #expect(await transaction.commit(session: fixture.session))
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: TestServer.mysqlFamily, [true, false])
    func aTypedRollbackTellsTheGrids(server: TestServer, toSavepoint: Bool) async throws {
        try await withTable(on: server) { fixture in
            let (undone, continuation) = AsyncStream<Void>.makeStream()
            let transaction = TransactionController(session: fixture.session)
            transaction.onRollback = { continuation.yield() }
            #expect(await transaction.begin(session: fixture.session))
            try await insert(1, into: fixture)
            _ = try await fixture.rows("SAVEPOINT berry_user", on: fixture.session)
            try await insert(2, into: fixture)

            _ = try await fixture.rows(toSavepoint ? "ROLLBACK TO berry_user" : "ROLLBACK", on: fixture.session)

            var iterator = undone.makeAsyncIterator()
            await iterator.next()
            #expect(transaction.isActive == toSavepoint)
            #expect(await transaction.commit(session: fixture.session))
            let saved: [[BerryValue]] = toSavepoint ? [[.int(1)]] : []
            #expect(try await fixture.savedIDs() == saved)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func gridApplyIsRefusedInATransactionTypedInTheEditor(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)

            await #expect(throws: OpenTransactionRefusal.openedElsewhere) { try await insert(1, into: fixture) }

            _ = try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [])
            // Without a transaction the same edit is saved at once.
            try await insert(1, into: fixture)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    /// The edits wait for the COMMIT like every statement typed there.
    @Test(arguments: TestServer.mysqlFamily)
    func gridApplyWithAutocommitOffWaitsForTheCommit(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            _ = try await fixture.rows("SET autocommit = 0", on: fixture.session)

            try await insert(1, into: fixture)
            #expect(try await fixture.savedIDs() == [])

            _ = try await fixture.rows("COMMIT", on: fixture.session)
            #expect(try await fixture.savedIDs() == [[.int(1)]])
        }
    }

    // MARK: Work that comes in while a scope runs

    @Test(arguments: TestServer.mysqlFamily)
    func overlappingAppliesKeepTheirOwnResult(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .eachKeepsItsOwnResult()
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aStatementStaysOutOfTheTransactionOfAnApply(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            try await OverlappingApplies(session: fixture.session, observer: fixture.observer, table: fixture.table)
                .aStatementStaysOutOfTheirTransaction()
        }
    }

    /// Asked before the confirmation is shown. The question itself must
    /// neither commit the transaction nor leave a savepoint in it.
    @MainActor
    @Test(arguments: TestServer.mysqlFamily)
    func aDropIsRefusedBeforeItIsAskedAbout(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let drop = ["DROP TABLE `\(fixture.table)`"]
            try await TransactionScope.checkDrops(drop, on: fixture.session)

            let transaction = TransactionController(session: fixture.session)
            #expect(await transaction.begin(session: fixture.session))
            try await insert(1, into: fixture)
            await #expect(throws: OpenTransactionRefusal.schemaChange) {
                try await TransactionScope.checkDrops(drop, on: fixture.session)
            }
            #expect(await transaction.rollback(session: fixture.session))
            #expect(try await fixture.savedIDs() == [])

            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
                try await TransactionScope.checkDrops(drop, on: fixture.session)
            }
            _ = try await fixture.rows("ROLLBACK", on: fixture.session)
            try await TransactionScope.checkDrops(drop, on: fixture.session)
        }
    }
}
