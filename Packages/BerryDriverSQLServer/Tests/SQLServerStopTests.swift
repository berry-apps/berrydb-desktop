import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// What Stop does to a statement on every server of
/// `TestServer.sqlServerFamily`, to its session and to its transaction.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server stop", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerStopTests {
    /// About seven million rows on SQL Server 2022, which take seconds to
    /// receive.
    private static let longRead = "SELECT a.object_id, b.name FROM sys.all_objects a CROSS JOIN sys.all_objects b"
    /// Sends nothing until it is over.
    private static let silence = "WAITFOR DELAY '00:00:20'"

    private typealias Body = (_ connection: SQLServerConnection, _ observer: SQLServerConnection, _ table: String) async throws -> Void

    /// Runs `body` with a table of 1000 rows, all with `v` 0, and a second
    /// connection that made it.
    private func withTable(on server: TestServer, port: Int? = nil, _ body: Body) async throws {
        func connect(to port: Int) async throws -> SQLServerConnection {
            try await SQLServerConnection(config: ConnectionConfig(
                driver: .sqlserver, name: server.label, host: server.host, port: port,
                username: server.username, password: server.password, database: server.database
            ))
        }
        let observer = try await connect(to: server.port)
        let connection = try await connect(to: port ?? server.port)
        let table = "berry_stop_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            try await rows("""
                CREATE TABLE \(table) (id INT PRIMARY KEY, v INT NOT NULL);
                INSERT INTO \(table) SELECT TOP 1000 ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 0 FROM sys.all_objects
                """, on: observer)
            try await body(connection, observer, table)
        } catch {
            failure = error
        }
        // The close waits for a statement that waits for this transaction.
        _ = try? await rows("IF @@TRANCOUNT > 0 ROLLBACK", on: observer)
        await connection.close()
        _ = try? await rows("DROP TABLE \(table)", on: observer)
        await observer.close()
        if let failure { throw failure }
    }

    /// Reads up to the first rows and leaves, as a result does that is
    /// stopped.
    private func leaveAfterTheFirstRows(of sql: String, on connection: SQLServerConnection) async throws {
        for try await event in connection.execute(sql) {
            if case .rows = event { return }
        }
        Issue.record("no rows")
    }

    /// Runs `sql` and asks the connection to stop it after `delay`.
    private func stop(
        _ sql: String, countingRows: Bool = false, on connection: SQLServerConnection, after delay: Duration = .milliseconds(300)
    ) async -> Result<QueryStats?, any Error> {
        let running = Task {
            var stats: QueryStats?
            for try await event in countingRows ? connection.executeCountingRows(sql, in: nil) : connection.execute(sql) {
                if case .complete(let end) = event { stats = end }
            }
            return stats
        }
        try? await Task.sleep(for: delay)
        connection.cancelCurrentQuery()
        return await running.result
    }

    private func expect(
        _ expected: [[BerryValue]], from sql: String, on connection: SQLServerConnection,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let answer = try await rows(sql, on: connection)
        #expect(answer == expected, sourceLocation: sourceLocation)
    }

    private func expectCancelled(_ result: Result<QueryStats?, any Error>, _ comment: Comment? = nil) {
        guard case .failure(DriverError.cancelled) = result else {
            Issue.record("not cancelled: \(result) \(comment?.description ?? "")")
            return
        }
    }

    /// The time `body` takes, printed so that a run says how fast a stop is.
    private func time(_ what: String, on server: TestServer, _ body: () async throws -> Void) async throws -> Duration {
        let began = ContinuousClock.now
        try await body()
        let duration = ContinuousClock.now - began
        print("SQL Server stop: \(what) on \(server.label): \(duration)")
        return duration
    }

    // MARK: - The connection

    @Test(arguments: TestServer.sqlServerFamily)
    func theSessionGoesOnAfterAStoppedRead(server: TestServer) async throws {
        try await withTable(on: server) { connection, _, _ in
            try await rows("USE tempdb; SET DATEFIRST 3; CREATE TABLE #kept (id INT)", on: connection)
            let session = try #require(connection.serverSessionID)
            for leaves in [true, false] {
                if leaves {
                    try await leaveAfterTheFirstRows(of: Self.longRead, on: connection)
                } else {
                    expectCancelled(await stop(Self.longRead, on: connection))
                }
                var state: [[BerryValue]] = []
                let waited = try await time("next answer after a stopped read", on: server) {
                    state = try await rows(
                        "SELECT CAST(@@SPID AS VARCHAR), CAST(@@DATEFIRST AS INT), DB_NAME(), COUNT(*) FROM #kept",
                        on: connection
                    )
                }
                #expect(waited < .seconds(2))
                #expect(state == [[.text(session.text), .int(3), .text("tempdb"), .int(0)]])
            }
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aStatementThatSendsNothingIsStopped(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            let waited = try await time("a silent statement", on: server) {
                expectCancelled(await stop(Self.silence, on: connection))
                #expect(await connection.ping())
            }
            #expect(waited < .seconds(5))

            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            _ = try await time("a write that waits for a lock", on: server) {
                let end = try await within(.seconds(5)) { await stop("UPDATE \(table) SET v = 1", on: connection) }
                expectCancelled(end)
                #expect(await connection.ping())
            }
            try await rows("ROLLBACK", on: observer)
            try await expect([[.int(0)]], from: "SELECT COUNT(*) FROM \(table) WHERE v <> 0", on: connection)
        }
    }

    /// The server can go on with a batch for hours and send small answers all
    /// the time, so that the interrupt handler is never called. Statements
    /// that are done leave a count, which must not pass for the end of the
    /// batch.
    @Test(arguments: TestServer.sqlServerFamily, ["SET @i += 1", "UPDATE t SET v = @i, @i += 1 WHERE id = 1"])
    func aLoopOfStatementsIsStopped(server: TestServer, statement: String) async throws {
        try await withTable(on: server) { connection, _, table in
            let loop = "DECLARE @i INT = 0; WHILE @i < 20000000 " + statement.replacing(" t ", with: " \(table) ")
            let waited = try await time("two loops", on: server) {
                expectCancelled(await stop(loop, on: connection))
                expectCancelled(await stop("SET NOCOUNT ON; " + loop, on: connection))
                #expect(await connection.ping())
            }
            #expect(waited < .seconds(5))
        }
    }

    /// Quitting leaves a close three seconds.
    @Test(arguments: TestServer.sqlServerFamily)
    func aStoppedStatementDoesNotHoldUpTheClose(server: TestServer) async throws {
        try await withTable(on: server) { connection, _, _ in
            let reading = Task { for try await _ in connection.execute(Self.silence) {} }
            try await Task.sleep(for: .milliseconds(300))
            reading.cancel()
            let waited = try await time("close", on: server) { await connection.close() }
            #expect(waited < .seconds(3))
        }
    }

    // MARK: - The next statement

    @Test(arguments: TestServer.sqlServerFamily)
    func aLateStopDoesNotEndTheNextStatement(server: TestServer) async throws {
        try await withTable(on: server) { connection, _, _ in
            // Its reader is gone before it starts, and at any moment after.
            for round in 0..<200 {
                let first = Task { try await rows("SELECT \(round)", on: connection) }
                let stopper = Task {
                    try? await Task.sleep(for: .microseconds(round * 20))
                    connection.cancelCurrentQuery()
                    first.cancel()
                }
                _ = await first.result
                await stopper.value
                try await expect([[.int(-1)]], from: "SELECT -1", on: connection)
            }
            connection.cancelCurrentQuery()
            connection.cancelCurrentQuery()
            try await expect([[.int(1)]], from: "WAITFOR DELAY '00:00:02'; SELECT 1", on: connection)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aStatementStoppedWhileItWaitsIsNotSent(server: TestServer) async throws {
        try await withTable(on: server) { connection, _, table in
            let ahead = Task { try await rows("WAITFOR DELAY '00:00:02'; SELECT 1", on: connection) }
            try await Task.sleep(for: .milliseconds(300))
            let waiting = Task { try await rows("UPDATE \(table) SET v = 1", on: connection) }
            try await Task.sleep(for: .milliseconds(300))
            waiting.cancel()
            #expect(try await ahead.value == [[.int(1)]])
            try await expect([[.int(0)]], from: "SELECT COUNT(*) FROM \(table) WHERE v <> 0", on: connection)
        }
    }

    // MARK: - The transaction

    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql
    @Test(arguments: TestServer.sqlServerFamily, [false, true])
    func theTransactionIsAsTheServerSays(server: TestServer, abortsOnError: Bool) async throws {
        try await withTable(on: server) { connection, _, table in
            try await rows("SET XACT_ABORT \(abortsOnError ? "ON" : "OFF")", on: connection)
            for sql in [Self.longRead, Self.silence] {
                try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 1 WHERE id = 1", on: connection)
                expectCancelled(await stop(sql, on: connection))
                #expect(await connection.serverTransactionState() == (abortsOnError ? .none : .open))
                let written = try await rows("SELECT v FROM \(table) WHERE id = 1", on: connection)
                #expect(written == [[.int(abortsOnError ? 0 : 1)]])
                try await rows("IF @@TRANCOUNT > 0 ROLLBACK", on: connection)
            }
        }
    }

    // MARK: - What a stopped statement did

    /// The lock is given back after the stop was asked for and before it is
    /// sent, so the server carries the write out.
    @Test(arguments: TestServer.sqlServerFamily)
    func aWriteThatEndsFirstIsReportedAsDone(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            let write = Task { await stop("UPDATE \(table) SET v = 1", on: connection) }
            try await Task.sleep(for: .milliseconds(500))
            try await rows("ROLLBACK", on: observer)
            let stats = try await write.value.get()
            #expect(stats?.rowsAffected == 1000)
            try await expect([[.int(1000)]], from: "SELECT COUNT(*) FROM \(table) WHERE v = 1", on: connection)
        }
    }

    /// The answer of the finished write is still on its way when the stop is
    /// sent, as it can be on a slow network.
    @Test(arguments: TestServer.sqlServerFamily)
    func aWriteWhoseAnswerCrossesTheStopIsReportedAsDone(server: TestServer) async throws {
        let relay = try DroppingRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        try await withTable(on: server, port: port) { connection, _, table in
            relay.delayAnswers(by: .milliseconds(1500))
            let stats = try await stop("UPDATE \(table) SET v = 1 WHERE id <= 7", on: connection).get()
            #expect(stats?.rowsAffected == 7)
            // Done, though the server's count of it is no longer to be had.
            let counted = try await stop("UPDATE \(table) SET v = 1 WHERE id = 8", countingRows: true, on: connection).get()
            #expect(counted != nil)
            #expect(counted?.rowsAffected == nil)
            expectCancelled(await stop("SELECT TOP 7 * FROM \(table)", on: connection), "a read")
            relay.delayAnswers(by: .zero)
            try await expect([[.int(8)]], from: "SELECT COUNT(*) FROM \(table) WHERE v = 1", on: connection)
        }
    }

    /// Ended by the server, not by a stop.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLockTimeoutStaysAnError(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            try await rows("SET LOCK_TIMEOUT 600", on: connection)
            for asksToStop in [false, true] {
                let result = await stop("UPDATE \(table) SET v = 1", on: connection, after: .milliseconds(asksToStop ? 300 : 3000))
                guard case .failure(DriverError.queryFailed(_, code: 1222, _)) = result else {
                    Issue.record("no lock timeout: \(result)")
                    continue
                }
            }
            #expect(await connection.ping())
        }
    }
}
