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
    /// More rows than anything could receive, so that only a stop ends it.
    private static let endlessRead = """
        SELECT a.object_id, b.name FROM sys.all_objects a
        CROSS JOIN sys.all_objects b CROSS JOIN sys.all_objects c CROSS JOIN sys.all_objects d
        """
    /// Sends nothing until it is over.
    private static let silence = "WAITFOR DELAY '10:00:00'"

    private typealias Body = @Sendable (_ connection: SQLServerConnection, _ observer: SQLServerConnection, _ table: String) async throws -> Void

    /// Runs `body` with a table of 1000 rows, all with `v` 0, and a second
    /// connection that made it. In `tempdb`, since other suites compare the
    /// objects of the test database before and after.
    private func withTable(on server: TestServer, port: Int? = nil, _ body: @escaping Body) async throws {
        func connect(to port: Int) async throws -> SQLServerConnection {
            try await SQLServerConnection(config: ConnectionConfig(
                driver: .sqlserver, name: server.label, host: server.host, port: port,
                username: server.username, password: server.password, database: "tempdb"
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
            try await within { try await body(connection, observer, table) }
        } catch {
            failure = error
            // A statement that was not stopped would hold up the close.
            if let session = connection.serverSessionID { _ = try? await rows("KILL \(session.text)", on: observer) }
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

    private typealias End = Result<QueryStats?, any Error>

    private func start(
        _ sql: String, countingRows: Bool = false, on connection: SQLServerConnection
    ) -> Task<QueryStats?, any Error> {
        Task {
            var stats: QueryStats?
            for try await event in countingRows ? connection.executeCountingRows(sql, in: nil) : connection.execute(sql) {
                if case .complete(let end) = event { stats = end }
            }
            return stats
        }
    }

    /// Waits until the server shows `state` for the session of `connection`.
    private func wait(
        for state: String, in view: String = "sys.dm_exec_requests", of connection: SQLServerConnection,
        seenBy observer: SQLServerConnection
    ) async throws {
        let session = try #require(connection.serverSessionID)
        let sql = "SELECT COUNT(*) FROM \(view) WHERE session_id = \(session.text) AND \(state)"
        try await until { (try? await rows(sql, on: observer)) == [[.int(1)]] }
    }

    /// Runs `sql` and stops it once the server shows `state` for it.
    private func stop(
        _ sql: String, on connection: SQLServerConnection, once state: String = "status <> 'background'",
        seenBy observer: SQLServerConnection
    ) async throws -> End {
        let running = start(sql, on: connection)
        try await wait(for: state, of: connection, seenBy: observer)
        connection.cancelCurrentQuery()
        return await running.result
    }

    private static let isBlocked = "blocking_session_id <> 0"

    /// Runs `sql`, whose answer the network holds back until the server is
    /// done with it and the stop has been sent.
    private func stopBehindTheAnswer(
        of sql: String, countingRows: Bool = false, on connection: SQLServerConnection, through relay: DroppingRelay,
        seenBy observer: SQLServerConnection
    ) async throws -> End {
        let session = try #require(connection.serverSessionID)
        let clock = "SELECT CONVERT(VARCHAR(40), last_request_end_time, 126) FROM sys.dm_exec_sessions WHERE session_id = \(session.text)"
        guard case .text(let before)? = try await rows(clock, on: observer).first?.first else {
            Issue.record("no session")
            return .success(nil)
        }
        // The server's clock moves in steps of about 3 ms.
        try await Task.sleep(for: .milliseconds(20))
        relay.holdAnswers()
        defer { relay.releaseAnswers() }
        let running = start(sql, countingRows: countingRows, on: connection)
        try await wait(
            for: "status = 'sleeping' AND last_request_end_time > '\(before)'", in: "sys.dm_exec_sessions",
            of: connection, seenBy: observer
        )
        let sent = relay.requestCount
        connection.cancelCurrentQuery()
        try await until { relay.requestCount > sent }
        relay.releaseAnswers()
        return await running.result
    }

    private func expect(
        _ expected: [[BerryValue]], from sql: String, on connection: SQLServerConnection,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let answer = try await rows(sql, on: connection)
        #expect(answer == expected, sourceLocation: sourceLocation)
    }

    private func expectCancelled(_ result: End, _ comment: Comment? = nil) {
        guard case .failure(DriverError.cancelled) = result else {
            Issue.record("not cancelled: \(result) \(comment?.description ?? "")")
            return
        }
    }

    /// Prints the time `body` takes, so that a run says how fast a stop is.
    private func time(_ what: String, on server: TestServer, _ body: () async throws -> Void) async throws {
        let began = ContinuousClock.now
        try await body()
        print("SQL Server stop: \(what) on \(server.label): \(ContinuousClock.now - began)")
    }

    // MARK: - The connection

    @Test(arguments: TestServer.sqlServerFamily)
    func theSessionGoesOnAfterAStoppedRead(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, _ in
            try await rows("USE msdb; SET DATEFIRST 3; CREATE TABLE #kept (id INT)", on: connection)
            let session = try #require(connection.serverSessionID)
            for leaves in [true, false] {
                if leaves {
                    try await leaveAfterTheFirstRows(of: Self.endlessRead, on: connection)
                } else {
                    expectCancelled(try await stop(Self.endlessRead, on: connection, seenBy: observer))
                }
                try await time("next answer after a stopped read", on: server) {
                    try await expect(
                        [[.text(session.text), .int(3), .text("msdb"), .int(0)]],
                        from: "SELECT CAST(@@SPID AS VARCHAR), CAST(@@DATEFIRST AS INT), DB_NAME(), COUNT(*) FROM #kept",
                        on: connection
                    )
                }
            }
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aStatementThatSendsNothingIsStopped(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await time("a silent statement", on: server) {
                expectCancelled(try await stop(Self.silence, on: connection, seenBy: observer))
                #expect(await connection.ping())
            }

            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            try await time("a write that waits for a lock", on: server) {
                expectCancelled(try await stop(
                    "UPDATE \(table) SET v = 1", on: connection, once: Self.isBlocked, seenBy: observer
                ))
                #expect(await connection.ping())
            }
            try await rows("ROLLBACK", on: observer)
            try await expect([[.int(0)]], from: "SELECT COUNT(*) FROM \(table) WHERE v <> 0", on: connection)
        }
    }

    /// A backup that is cancelled must not leave its read waiting on the
    /// server, for a lock as here or for memory. XACT_ABORT alone, or a
    /// transaction alone, is no reason to go on.
    @Test(arguments: TestServer.sqlServerFamily, ["", "SET XACT_ABORT ON", "SET XACT_ABORT OFF; BEGIN TRANSACTION"])
    func aCatalogReadEndsWithItsTask(server: TestServer, before: String) async throws {
        try await withTable(on: server) { connection, observer, table in
            if !before.isEmpty { try await rows(before, on: connection) }
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            let reading = Task { try await connection.readCatalog("SELECT v FROM \(table) WHERE id = 500", in: nil) }
            try await wait(for: Self.isBlocked, of: connection, seenBy: observer)
            reading.cancel()
            guard case .failure(DriverError.cancelled) = await reading.result else {
                Issue.record("the read was not cancelled")
                return
            }
            #expect(try await connection.readCatalog("SELECT v FROM \(table) WHERE id = 1", in: nil) == [[.int(0)]])
            #expect(await connection.serverTransactionState() == (before.contains("BEGIN") ? .open : .none))
        }
    }

    /// A backup of a whole database starts with reads of the introspector.
    @Test(arguments: TestServer.sqlServerFamily)
    func aReadOfTheIntrospectorEndsWithItsTask(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; ALTER TABLE \(table) ADD w INT", on: observer)
            let reading = Task { try await connection.introspector.tableDetail(TableRef(database: "dbo", name: table)) }
            try await wait(for: Self.isBlocked, of: connection, seenBy: observer)
            reading.cancel()
            guard case .failure(DriverError.cancelled) = await reading.result else {
                Issue.record("the read was not cancelled")
                return
            }
            try await expect([[.int(1)]], from: "SELECT 1", on: connection)
        }
    }

    /// Under XACT_ABORT the server would undo the user's transaction with the
    /// read, so the read goes on.
    @Test(arguments: TestServer.sqlServerFamily)
    func aCancelledCatalogReadKeepsTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            try await rows("SET XACT_ABORT ON", on: connection)
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 1 WHERE id = 1", on: connection)
            let reading = Task { try await connection.readCatalog("SELECT v FROM \(table) WHERE id = 500", in: nil) }
            try await wait(for: Self.isBlocked, of: connection, seenBy: observer)
            reading.cancel()
            // Longer than the interrupt handler leaves the server silent.
            try await Task.sleep(for: .milliseconds(1500))
            try await rows("ROLLBACK", on: observer)
            #expect(try await reading.value == [[.int(0)]])
            #expect(await connection.serverTransactionState() == .open)
            try await rows("ROLLBACK", on: connection)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func onlyAnOpenTransactionUnderXactAbortIsLostOnStop(server: TestServer) async throws {
        try await withTable(on: server) { connection, _, _ in
            for (sql, isLost) in [
                ("SET XACT_ABORT OFF; BEGIN TRANSACTION", false), ("SET XACT_ABORT ON", true), ("ROLLBACK", false),
            ] {
                try await rows(sql, on: connection)
                let answer = await connection.losesTransactionOnStop()
                #expect(answer == isLost, "\(sql)")
            }
        }
    }

    /// The server can go on with a batch for hours and send small answers all
    /// the time, so that the interrupt handler is never called. Statements
    /// that are done leave a count, which must not pass for the end of the
    /// batch.
    @Test(arguments: TestServer.sqlServerFamily, ["SET @i += 1", "UPDATE t SET v = @i, @i += 1 WHERE id = 1"])
    func aLoopOfStatementsIsStopped(server: TestServer, statement: String) async throws {
        try await withTable(on: server) { connection, observer, table in
            let loop = "DECLARE @i BIGINT = 0; WHILE 1 = 1 " + statement.replacing(" t ", with: " \(table) ")
            try await time("two loops", on: server) {
                expectCancelled(try await stop(loop, on: connection, seenBy: observer))
                expectCancelled(try await stop("SET NOCOUNT ON; " + loop, on: connection, seenBy: observer))
                #expect(await connection.ping())
            }
        }
    }

    /// Quitting waits for the close, but not for long.
    @Test(arguments: TestServer.sqlServerFamily)
    func aStoppedStatementDoesNotHoldUpTheClose(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, _ in
            let reading = start(Self.silence, on: connection)
            try await wait(for: "status <> 'background'", of: connection, seenBy: observer)
            reading.cancel()
            try await time("close", on: server) { await connection.close() }
        }
    }

    // MARK: - The next statement

    @Test(arguments: TestServer.sqlServerFamily, [false, true])
    func aLateStopDoesNotEndTheNextStatement(server: TestServer, readsCatalog: Bool) async throws {
        try await withTable(on: server) { connection, _, _ in
            // Its reader is gone before it starts, and at any moment after.
            for round in 0..<200 {
                let first = Task { () async throws -> [[BerryValue]] in
                    if readsCatalog { return try await connection.readCatalog("SELECT \(round)", in: nil) }
                    return try await rows("SELECT \(round)", on: connection)
                }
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
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            let ahead = start("UPDATE \(table) SET v = 2", on: connection)
            try await wait(for: Self.isBlocked, of: connection, seenBy: observer)
            let waiting = start("UPDATE \(table) SET v = 1", on: connection)
            waiting.cancel()
            let reading = Task { try await connection.readCatalog("UPDATE \(table) SET v = 3", in: nil) }
            reading.cancel()
            try await rows("ROLLBACK", on: observer)
            #expect(try await ahead.value?.rowsAffected == 1000)
            await #expect(throws: DriverError.self) { try await reading.value }
            try await expect([[.int(1000)]], from: "SELECT COUNT(*) FROM \(table) WHERE v = 2", on: connection)
        }
    }

    // MARK: - The transaction

    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/set-xact-abort-transact-sql
    @Test(arguments: TestServer.sqlServerFamily, [false, true])
    func theTransactionIsAsTheServerSays(server: TestServer, abortsOnError: Bool) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("SET XACT_ABORT \(abortsOnError ? "ON" : "OFF")", on: connection)
            for sql in [Self.endlessRead, Self.silence] {
                try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 1 WHERE id = 1", on: connection)
                expectCancelled(try await stop(sql, on: connection, seenBy: observer))
                #expect(await connection.serverTransactionState() == (abortsOnError ? .none : .open))
                let written = try await rows("SELECT v FROM \(table) WHERE id = 1", on: connection)
                #expect(written == [[.int(abortsOnError ? 0 : 1)]])
                try await rows("IF @@TRANCOUNT > 0 ROLLBACK", on: connection)
            }
        }
    }

    // MARK: - What a stopped statement did

    /// The lock is given back right after the stop was asked for, so the
    /// server may still carry the write out, or not.
    @Test(arguments: TestServer.sqlServerFamily)
    func aWriteWhoseLockIsFreedSaysWhatBecameOfIt(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            let write = start("UPDATE \(table) SET v = 1", on: connection)
            try await wait(for: Self.isBlocked, of: connection, seenBy: observer)
            connection.cancelCurrentQuery()
            try await rows("ROLLBACK", on: observer)
            let end = await write.result
            let written = try await rows("SELECT COUNT(*) FROM \(table) WHERE v = 1", on: connection)
            guard case .success(let stats) = end else { return expectCancelled(end) }
            #expect(stats?.rowsAffected == 1000)
            #expect(written == [[.int(1000)]])
        }
    }

    /// The server has not begun such a statement, and still has the count of
    /// the one before.
    @Test(arguments: TestServer.sqlServerFamily)
    func aStatementThatWaitsToBeCompiledIsStopped(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; ALTER TABLE \(table) ADD w INT", on: observer)
            for sql in ["UPDATE \(table) SET v = 1", "SELECT COUNT(*) FROM \(table)"] {
                try await expect([[.int(1)], [.int(2)]], from: "SELECT 1 UNION ALL SELECT 2", on: connection)
                expectCancelled(
                    try await stop(sql, on: connection, once: Self.isBlocked, seenBy: observer), "\(sql)"
                )
            }
            try await rows("ROLLBACK", on: observer)
            try await expect([[.int(0)]], from: "SELECT COUNT(*) FROM \(table) WHERE v = 1", on: connection)
        }
    }

    /// The end of a statement and the stop cross on the network.
    @Test(arguments: TestServer.sqlServerFamily)
    func aFinishedStatementWhoseAnswerCrossesTheStopIsCancelled(server: TestServer) async throws {
        let relay = try DroppingRelay(host: server.host, port: server.port)
        let port = try await relay.start()
        defer { relay.stop() }
        try await withTable(on: server, port: port) { connection, observer, table in
            func end(of sql: String, countingRows: Bool = false) async throws -> End {
                try await stopBehindTheAnswer(
                    of: sql, countingRows: countingRows, on: connection, through: relay, seenBy: observer
                )
            }
            for (sql, countingRows) in [
                ("UPDATE \(table) SET v = 1 WHERE id <= 7", false),
                ("UPDATE \(table) SET v = 1 WHERE id = 8", true),
                ("SELECT TOP 7 * FROM \(table)", false),
            ] {
                expectCancelled(try await end(of: sql, countingRows: countingRows), "\(sql)")
            }
            try await expect([[.int(8)]], from: "SELECT COUNT(*) FROM \(table) WHERE v = 1", on: connection)

            // Ended by the server, not by the stop.
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            try await rows("SET LOCK_TIMEOUT 100", on: connection)
            expectLockTimeout(try await end(of: "UPDATE \(table) SET v = 2"))
        }
    }

    private func expectLockTimeout(_ end: End) {
        guard case .failure(DriverError.queryFailed(_, code: 1222, _)) = end else {
            Issue.record("no lock timeout: \(end)")
            return
        }
    }

    /// Longer than the interrupt handler leaves the server silent.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLockTimeoutStaysAnError(server: TestServer) async throws {
        try await withTable(on: server) { connection, observer, table in
            try await rows("BEGIN TRANSACTION; UPDATE \(table) SET v = 5 WHERE id = 500", on: observer)
            try await rows("SET LOCK_TIMEOUT 1500", on: connection)
            expectLockTimeout(await start("UPDATE \(table) SET v = 1", on: connection).result)
            #expect(await connection.ping())
        }
    }
}
