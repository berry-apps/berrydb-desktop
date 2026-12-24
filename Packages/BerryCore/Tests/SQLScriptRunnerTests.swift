import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Running a SQL file")
struct SQLScriptRunnerTests {
    private func run(
        _ script: String, options: SQLScriptRunner.Options? = nil, after setup: [String] = [],
        _ check: (SQLScriptRunner.Report, Session) async throws -> Void
    ) async throws {
        try await withSession { session, file in
            for sql in setup { try await rows(sql, on: session) }
            try Data(script.utf8).write(to: file)
            let report = try await SQLScriptRunner.run(file, on: session, options: options ?? .restore(on: session))
            try await check(report, session)
        }
    }

    private func withSession(isProduction: Bool = false, _ body: (Session, URL) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("db.sqlite")
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: database.path), isProduction: isProduction)
        try await body(session, folder.appendingPathComponent("script.sql"))
    }

    @discardableResult
    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private static let failing = "INSERT INTO a VALUES (1);\nINSERT INTO a VALUES (2);\nINSERT INTO a VALUES (1);\nINSERT INTO a VALUES (3);\n"
    private static let table = ["CREATE TABLE a (id INTEGER PRIMARY KEY)"]

    @Test func aRestoreStopsAtTheFirstErrorAndUndoesTheRest() async throws {
        try await run(Self.failing, after: Self.table) { report, session async throws in
            #expect(report.stoppedBy?.line == 3)
            #expect(report.succeeded == 2 && report.failed == 1)
            #expect(report.isAtomic && report.kept == 0)
            #expect(!report.isComplete && !report.reachedEnd)
            #expect(try await rows("SELECT id FROM a", on: session).isEmpty)
        }
    }

    @Test func withoutATransactionTheReportSaysWhatStays() async throws {
        try await run(Self.failing, options: .init(), after: Self.table) { report, session async throws in
            #expect(report.stoppedBy?.line == 3)
            #expect(!report.isAtomic && report.kept == 2)
            #expect(try await rows("SELECT id FROM a", on: session) == [[.int(1)], [.int(2)]])
        }
        try await run(Self.failing, options: .init(stopOnError: false), after: Self.table) { report, session async throws in
            #expect(report.stoppedBy == nil && report.reachedEnd && !report.isComplete)
            #expect(report.failures.map(\.line) == [3] && report.kept == 3)
            #expect(try await rows("SELECT id FROM a", on: session).count == 3)
        }
    }

    @Test func aFileThatCannotBeReadOnKeepsNothing() async throws {
        try await run("INSERT INTO a VALUES (1);\nINSERT INTO a VALUES ('x", after: Self.table) { report, session async throws in
            #expect(report.readError as? SQLStreamError == .unfinishedStatement(lineNumber: 2))
            #expect(report.succeeded == 1 && report.kept == 0)
            #expect(try await rows("SELECT id FROM a", on: session).isEmpty)
        }
    }

    @Test func nothingRunsFromABackupThatIsNotWhole() async throws {
        let head = "-- BerryDB backup; format=2; engine=sqlite; server=3; consistency=none\n"
        for (text, error) in [
            (head + "CREATE TABLE a (id int);\n", BackupFileError.incomplete),
            (head.replacingOccurrences(of: "sqlite", with: "mysql") + "CREATE TABLE a (id int);\n-- BerryDB backup complete\n", .otherEngine(.mysql)),
        ] {
            try await withSession { session, file in
                try Data(text.utf8).write(to: file)
                await #expect(throws: error) { try await SQLScriptRunner.run(file, on: session, options: .init()) }
                #expect(try await rows("SELECT name FROM sqlite_master", on: session).isEmpty)
            }
        }
    }

    /// A rollback of it would undo a restore that was reported as complete.
    @Test func aRestoreDoesNotJoinAnOpenTransaction() async throws {
        try await withSession { session, file in
            try Data("CREATE TABLE a (id int);".utf8).write(to: file)
            try await rows("BEGIN", on: session)
            await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
                try await SQLScriptRunner.run(file, on: session, options: .restore(on: session))
            }
            #expect(try await rows("SELECT name FROM sqlite_master", on: session).isEmpty)
            try await rows("ROLLBACK", on: session)
            #expect(try await SQLScriptRunner.run(file, on: session, options: .restore(on: session)).isComplete)
        }
    }

    /// The question can stay open for long, and the session is in use
    /// elsewhere meanwhile.
    @Test func aTransactionOpenedDuringTheApprovalIsNotJoined() async throws {
        struct OpensOne: WritePrompter {
            let connection: any DriverConnection
            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                do { for try await _ in connection.execute("BEGIN") {} } catch {}
                return .approved(typed: prompt.expectedTypedName)
            }
        }
        try await withSession(isProduction: true) { session, file in
            try Data("CREATE TABLE a (id int);".utf8).write(to: file)
            await #expect(throws: OpenTransactionRefusal.openedElsewhere) {
                try await SQLScriptRunner.run(
                    file, on: session, options: .restore(on: session), presenter: OpensOne(connection: session.connection)
                )
            }
            #expect(try await rows("SELECT name FROM sqlite_master", on: session).isEmpty)
        }
    }

    @Test func progressFollowsTheFile() async throws {
        try await withSession { session, file in
            let script = "CREATE TABLE a (id int);\n" + (1...199).map { "INSERT INTO a VALUES (\($0));\n" }.joined()
            try Data(script.utf8).write(to: file)
            var seen: [SQLScriptRunner.Report] = []
            let report = try await SQLScriptRunner.run(file, on: session, options: .init()) { seen.append($0) }
            #expect(report.isComplete && report.succeeded == 200)
            #expect(seen.map(\.succeeded) == [50, 100, 150, 200, 200])
            #expect(seen.last?.bytesRun == script.utf8.count - 2)
        }
    }

    /// MySQL commits at a schema change, and what ran by then stays when the
    /// run is stopped.
    @Test func progressTellsWhenTheTransactionNoLongerHoldsTheFile() async throws {
        let gone = DriverError.queryFailed(message: "SAVEPOINT berrydb_stmt does not exist", code: 1305)
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.mysql), .fails("RELEASE SAVEPOINT", with: gone),
        ])
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-run-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("INSERT INTO a VALUES (1);\nCREATE TABLE b (id int);\nINSERT INTO b VALUES (1);\n".utf8).write(to: file)
        var seen: [SQLScriptRunner.Report] = []

        _ = try await SQLScriptRunner.run(file, on: session, options: .init(wrapInTransaction: true)) { seen.append($0) }

        #expect(seen.map(\.succeeded) == [1, 2, 3])
        #expect(seen.map(\.isAtomic) == [true, false, false])
    }

    @Test func aScriptWithItsOwnTransactionIsRecognized() async throws {
        try await withSession { _, file in
            for (script, driver, opens) in [
                ("PRAGMA foreign_keys=OFF;\nBEGIN TRANSACTION;\nCREATE TABLE a (id int);\nCOMMIT;", DriverID.sqlite, true),
                ("CREATE TRIGGER t AFTER INSERT ON a BEGIN DELETE FROM b; END;", .sqlite, false),
                ("-- all\nBEGIN;\nSELECT 1;", .postgres, true),
                ("CREATE FUNCTION f() RETURNS int BEGIN ATOMIC SELECT 1; END;", .postgres, false),
                ("BEGIN TRAN\nINSERT INTO a VALUES (1)\nCOMMIT\nGO", .sqlserver, true),
                ("INSERT INTO a VALUES ('BEGIN;');", .sqlserver, false),
                ("CREATE PROCEDURE p AS BEGIN TRAN; DELETE FROM a; COMMIT;", .sqlserver, false),
                (
                    "-- BerryDB backup — my\n\n-- TABLE: a\nCREATE TABLE a (id int);\n\n-- PROCEDURE: p\n"
                        + "CREATE PROCEDURE p AS BEGIN TRAN; DELETE FROM a; COMMIT;\n",
                    .sqlserver, false
                ),
            ] {
                try Data(script.utf8).write(to: file)
                let dialect: any SQLDialect = switch driver {
                case .postgres: PostgresDialect()
                case .sqlserver: SQLServerDialect()
                default: SQLiteDialect()
                }
                let session = Session(
                    id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded"),
                    connection: RecordedConnection(matching: .contains), capabilities: Capabilities(transactions: true),
                    dialect: dialect, driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
                )
                #expect(SQLScriptRunner.opensTransaction(file, on: session) == opens, "\(script)")
            }
        }
    }
}
