import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What a stop does to a statement and says of it, on one session of each
/// engine that can end a statement on the server.
struct StopTarget: Sendable, CustomStringConvertible {
    let driver: DriverID
    var server: TestServer?
    /// Runs for two seconds or so.
    let slowRead: String
    /// A value that takes forever to compute.
    let endless: String

    var description: String { server?.label ?? driver.rawValue }

    static let sqlite = StopTarget(
        driver: .sqlite,
        slowRead: "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5000000) SELECT count(*) FROM c",
        endless: "(WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c)"
    )
    /// PostgreSQL's is not `pg_sleep`, which is listed with the functions that
    /// act outside a statement, so that a stopped write that calls it "may
    /// have been carried out".
    static let servers = TestServer.postgresFamily.map {
        StopTarget(driver: .postgres, server: $0, slowRead: "SELECT pg_sleep(2)", endless: """
            (SELECT count(*) FROM pg_class a, pg_class b, pg_class c, pg_class d, pg_class e)
            """)
    } + TestServer.mysqlFamily.map {
        StopTarget(driver: .mysql, server: $0, slowRead: "SELECT SLEEP(2)", endless: "SLEEP(100000)")
    } + TestServer.sqlServerFamily.map {
        StopTarget(driver: .sqlserver, server: $0, slowRead: "WAITFOR DELAY '00:00:02'", endless: """
            (SELECT COUNT_BIG(*) FROM sys.all_columns a CROSS JOIN sys.all_columns b CROSS JOIN sys.all_columns c)
            """)
    }

    /// Runs `body` on a session with a table of one row, whose `v` is 0.
    @MainActor
    func withTable(_ body: @MainActor (Session, _ table: String) async throws -> Void) async throws {
        for driver in [SQLiteDriver.self, PostgresDriver.self, MySQLDriver.self, SQLServerDriver.self] as [any DatabaseDriver.Type] {
            DriverRegistry.register(driver)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-stop-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: file) }
        // The driver opens only a file that exists.
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let config = if let server {
            ConnectionConfig(
                driver: driver, name: "stop", host: server.host, port: server.port,
                username: server.username, password: server.password, database: server.database
            )
        } else {
            ConnectionConfig(driver: driver, name: "stop", filePath: file.path)
        }
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let table = "berry_stop_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            for sql in ["CREATE TABLE \(table) (v BIGINT NOT NULL)", "INSERT INTO \(table) VALUES (0)"] {
                _ = try await within { try await rows(sql, on: session.connection) }
            }
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await within { try await rows("DROP TABLE \(table)", on: session.connection) }
        _ = try? await within { await manager.close(session.id) }
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    /// Runs `sql` as a tab does, and returns once the driver has sent it if
    /// `isSent`.
    @MainActor
    fileprivate func start(
        _ sql: String, on session: Session, isSent: Bool = true, as run: StatementRun = StatementRun()
    ) async throws -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false, run: run), run: run)
        if isSent { try await until { run.wasSent } }
        return buffer
    }

    fileprivate func values(of table: String, on session: Session) async throws -> [[BerryValue]] {
        try await within { try await rows("SELECT v FROM \(table)", on: session.connection) }
    }

    // MARK: What holds on every engine

    /// Two tabs of one session: the statement that is stopped waits for the
    /// other one.
    @MainActor
    func checkAStopWhileItWaitsLeavesTheOtherStatement(staysToHear: Bool) async throws {
        try await withTable { session, table in
            let ahead = try await start(slowRead, on: session)
            let run = StatementRun()
            let waiting = try await start("UPDATE \(table) SET v = 1", on: session, isSent: false, as: run)
            if staysToHear { waiting.stop(within: hangLimit) } else { waiting.cancel() }
            try await within { await waiting.waitUntilFinished() }
            #expect(waiting.state == .cancelled)
            try await within { await ahead.waitUntilFinished() }
            #expect(ahead.state == .complete)
            // It is sent when the machine took longer to get here than the
            // first statement takes.
            if !run.wasSent {
                #expect(waiting.cancellation == .notCarriedOut)
                #expect(try await values(of: table, on: session) == [[.int(0)]])
            }
        }
    }

    /// The statement behind the stopped one runs.
    @MainActor
    func checkAStopEndsTheRunningStatementAndSaysSo() async throws {
        try await withTable { session, table in
            let stopped = try await start("UPDATE \(table) SET v = 1 + \(endless)", on: session)
            let behind = try await start("SELECT v FROM \(table)", on: session, isSent: false)
            stopped.stop(within: hangLimit)
            try await within { await stopped.waitUntilFinished() }
            #expect(stopped.state == .cancelled)
            // A table of MySQL can be one without transactions, and the
            // driver of SQL Server hears only that the statement is over.
            #expect(stopped.cancellation == ([.mysql, .sqlserver].contains(driver) ? .unconfirmed : .notCarriedOut))
            try await within { await behind.waitUntilFinished() }
            #expect(behind.state == .complete)
            #expect(behind.rows == [[.int(0)]])
        }
    }

    // MARK: MySQL

    /// MySQL commits the open transaction before DDL
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html), here
    /// before the statement waits for a table that another session reads.
    @MainActor
    func checkAStoppedStatementThatCommittedClaimsNoUndoing() async throws {
        try await withTable { other, _ in
            try await withTable { session, table in
                for sql in ["START TRANSACTION", "UPDATE \(table) SET v = 7"] {
                    let step = try await start(sql, on: session)
                    try await within { await step.waitUntilFinished() }
                }
                for sql in ["START TRANSACTION", "SELECT v FROM \(table)"] {
                    _ = try await within { try await rows(sql, on: other.connection) }
                }
                let stopped = try await start("ALTER TABLE \(table) ADD w INT", on: session)
                let waiting = """
                    SELECT COUNT(*) FROM information_schema.processlist
                    WHERE info LIKE 'ALTER TABLE \(table)%' AND state = 'Waiting for table metadata lock'
                    """
                try await until { (try? await rows(waiting, on: other.connection)) == [[.int(1)]] }
                stopped.stop(within: hangLimit)
                try await within { await stopped.waitUntilFinished() }
                #expect(stopped.state == .cancelled)
                #expect(!stopped.hasUndoneTransaction)
                _ = try await within { try await rows("COMMIT", on: other.connection) }
                #expect(try await within { try await rows("SELECT v FROM \(table)", on: other.connection) } == [[.int(7)]])
            }
        }
    }

    // MARK: SQL Server

    /// The server compiles a statement first, and waits for that while
    /// another session changes the table. The one before changed a row, and
    /// is of another form, whose plan the server cannot take for this one.
    @MainActor
    func checkAStopBeforeTheStatementBeginsClaimsNothing() async throws {
        try await withTable { other, _ in
            try await withTable { session, table in
                let id = try #require((session.connection as? any ServerSessionIdentifying)?.serverSessionID)
                let blocked = "SELECT COUNT(*) FROM sys.dm_exec_requests WHERE session_id = \(id.text) AND blocking_session_id <> 0"
                let ends: [(String, ExecutedStatement.Status)] = [
                    ("UPDATE \(table) SET v = 1", .unconfirmed), ("SELECT v FROM \(table)", .cancelled),
                ]
                for (sql, status) in ends {
                    _ = try await within { try await rows("UPDATE \(table) SET v = v", on: session.connection) }
                    _ = try await within {
                        try await rows("BEGIN TRANSACTION; ALTER TABLE \(table) ADD w INT", on: other.connection)
                    }
                    let stopped = try await start(sql, on: session)
                    try await until { (try? await rows(blocked, on: other.connection)) == [[.int(1)]] }
                    stopped.stop(within: hangLimit)
                    try await within { await stopped.waitUntilFinished() }
                    #expect(stopped.state == .cancelled, "\(sql)")
                    #expect(stopped.cancellation == status, "\(sql)")
                    _ = try await within { try await rows("ROLLBACK", on: other.connection) }
                    #expect(try await values(of: table, on: session) == [[.int(0)]])
                }
            }
        }
    }
}

@Suite("Stopped statements on SQLite")
struct StoppedStatementSQLiteTests {
    @Test(arguments: [true, false])
    func aStopWhileItWaitsLeavesTheOtherStatement(staysToHear: Bool) async throws {
        try await StopTarget.sqlite.checkAStopWhileItWaitsLeavesTheOtherStatement(staysToHear: staysToHear)
    }

    @Test func aStopEndsTheRunningStatementAndSaysSo() async throws {
        try await StopTarget.sqlite.checkAStopEndsTheRunningStatementAndSaysSo()
    }

    /// SQLite undoes the open transaction with a write it is made to end.
    @MainActor
    @Test func aStoppedWriteSaysThatItsTransactionIsUndone() async throws {
        let target = StopTarget.sqlite
        try await target.withTable { session, table in
            for sql in ["BEGIN", "UPDATE \(table) SET v = 7"] {
                let step = try await target.start(sql, on: session)
                try await within { await step.waitUntilFinished() }
                #expect(step.state == .complete)
            }
            let stopped = try await target.start("UPDATE \(table) SET v = \(target.endless)", on: session)
            stopped.stop(within: hangLimit)
            try await within { await stopped.waitUntilFinished() }
            #expect(stopped.cancellation == .notCarriedOut)
            // It stays when the stop came before the first step of the write.
            let isUndone = try await target.values(of: table, on: session) == [[.int(0)]]
            #expect(stopped.hasUndoneTransaction == isUndone)
            #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction != isUndone)
        }
    }

    /// SQLite steps two statements of one connection by turns, and an
    /// interrupt would end both.
    @MainActor
    @Test func aStopLeavesAStatementWhoseRowsAreHalfRead() async throws {
        try await StopTarget.sqlite.withTable { session, table in
            let read = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000) SELECT x FROM c"
            let halfRead = session.connection.execute(read)
            let run = StatementRun()
            let update = "UPDATE \(table) SET v = 1 + \(StopTarget.sqlite.endless)"
            let stopped = ResultBuffer()
            stopped.consume(
                QueryService.execute(update, on: session, autoLimit: nil, recordHistory: false, run: run), run: run
            )
            try await until { run.wasSent }
            stopped.stop(within: hangLimit)
            try await within { await stopped.waitUntilFinished() }
            #expect(stopped.cancellation == .notCarriedOut)
            let count = try await within {
                var count = 0
                for try await case .rows(let batch) in halfRead { count += batch.count }
                return count
            }
            #expect(count == 20_000)
        }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Stopped statements on servers", .serialized, .enabled(if: !StopTarget.servers.isEmpty))
struct StoppedStatementServerTests {
    @Test(arguments: StopTarget.servers, [true, false])
    func aStopWhileItWaitsLeavesTheOtherStatement(target: StopTarget, staysToHear: Bool) async throws {
        try await target.checkAStopWhileItWaitsLeavesTheOtherStatement(staysToHear: staysToHear)
    }

    @Test(arguments: StopTarget.servers)
    func aStopEndsTheRunningStatementAndSaysSo(target: StopTarget) async throws {
        try await target.checkAStopEndsTheRunningStatementAndSaysSo()
    }

    @Test(arguments: StopTarget.servers.filter { $0.driver == .mysql })
    func aStoppedStatementThatCommittedClaimsNoUndoing(target: StopTarget) async throws {
        try await target.checkAStoppedStatementThatCommittedClaimsNoUndoing()
    }

    @Test(arguments: StopTarget.servers.filter { $0.driver == .sqlserver })
    func aStopBeforeTheStatementBeginsClaimsNothing(target: StopTarget) async throws {
        try await target.checkAStopBeforeTheStatementBeginsClaimsNothing()
    }
}
