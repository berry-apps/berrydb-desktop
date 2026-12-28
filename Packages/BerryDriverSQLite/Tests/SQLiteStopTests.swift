import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SQLite3
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite stop")
struct SQLiteStopTests {
    /// SQLite counts the rows of a table within one of its steps, and asks no
    /// progress handler meanwhile. Later statements of the connection wait
    /// for the end of it.
    @Test(arguments: [false, true])
    func aStatementOfOneLongStepIsStopped(isReadOnly: Bool) async throws {
        let path = NSTemporaryDirectory() + "berrydb-stop-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path, registrar: nil)
        // A page for each row.
        try await within {
            _ = try await rows("""
                PRAGMA page_size = 512; CREATE TABLE t (b BLOB);
                WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000)
                INSERT INTO t SELECT zeroblob(450) FROM c
                """, on: connection)
        }
        let sql = "SELECT " + Array(repeating: "(SELECT count(*) FROM t)", count: 60).joined(separator: ", ")
        @Sendable func read(as turn: StatementTurn) async throws {
            let events = StatementTurn.$offered.withValue(turn) {
                isReadOnly ? connection.executeReadOnly(sql, timeout: .seconds(60)) : connection.execute(sql)
            }
            for try await _ in events {}
        }
        let clock = ContinuousClock()
        let whole = try await clock.measure { try await within { try await read(as: StatementTurn()) } }
        // On a busy machine a stop can come when the statement is over.
        for _ in 1...20 {
            let turn = StatementTurn()
            let reading = Task { try await read(as: turn) }
            try await until { turn.wasSent }
            try await Task.sleep(for: whole / 10)
            reading.cancel()
            let wait = try await clock.measure { try await within { _ = await connection.ping() } }
            if wait < whole / 4 { return await connection.close() }
        }
        Issue.record("the statement ran to its end")
        await connection.close()
    }

    /// Its rows are gone by the first step, and stay gone when the statement
    /// is dropped where it stands.
    @Test func aWriteThatWasStoppedBetweenTwoStepsIsUndone() async throws {
        let path = NSTemporaryDirectory() + "berrydb-stop-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path, registrar: nil)
        try await within { _ = try await rows("CREATE TABLE t (a); INSERT INTO t VALUES (1), (2)", on: connection) }
        let handle = connection.handle
        var compiled: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle.db, "DELETE FROM t RETURNING a", -1, &compiled, nil) == SQLITE_OK)
        let stmt = try #require(compiled)
        let (early, turn) = (StatementTurn(), StatementTurn())
        early.cancel()
        #expect(!handle.hold(early, stepping: stmt))
        #expect(handle.hold(turn, stepping: stmt))
        #expect(sqlite3_step(stmt) == SQLITE_ROW)
        // As between two batches of rows.
        handle.release()
        turn.cancel()
        #expect(handle.hold(turn, stepping: stmt))
        #expect(sqlite3_step(stmt) == SQLITE_INTERRUPT)
        // The progress handler does not retain the statement it asks.
        withExtendedLifetime((early, turn)) { handle.release() }
        sqlite3_finalize(stmt)
        #expect(try await rows("SELECT count(*) FROM t", on: connection) == [[.int(2)]])
        await connection.close()
    }

    /// An interrupt would end the statement beside it too.
    @Test func aStatementBesideOneThatIsHalfReadIsNotInterrupted() async throws {
        let path = NSTemporaryDirectory() + "berrydb-stop-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path, registrar: nil)
        try await within { _ = try await rows("CREATE TABLE t (a); INSERT INTO t VALUES (1), (2)", on: connection) }
        let handle = connection.handle
        var reader: OpaquePointer?
        var writer: OpaquePointer?
        #expect(sqlite3_prepare_v2(handle.db, "SELECT a FROM t", -1, &reader, nil) == SQLITE_OK)
        #expect(sqlite3_prepare_v2(handle.db, "DELETE FROM t", -1, &writer, nil) == SQLITE_OK)
        #expect(sqlite3_step(reader) == SQLITE_ROW)
        let turn = StatementTurn()
        #expect(handle.hold(turn, stepping: try #require(writer)))
        turn.cancel()
        handle.interrupt(turn)
        withExtendedLifetime(turn) { handle.release() }
        #expect(sqlite3_step(reader) == SQLITE_ROW)
        sqlite3_finalize(reader)
        sqlite3_finalize(writer)
        await connection.close()
    }

    /// `sqlite3_interrupt` on a connection that is closed is a use of freed
    /// memory (https://www.sqlite.org/c3ref/interrupt.html), which a test
    /// cannot see. What it can see is that no interrupt is sent once the
    /// handle has closed.
    @Test func noInterruptIsSentAfterTheClose() async throws {
        let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
        let handle = connection.handle
        #expect(handle.interrupt())

        await connection.close()

        try #require(!handle.interrupt())
        connection.cancelCurrentQuery()
        await connection.close()
    }

    /// A close gets in between two batches of a read. The statement is not
    /// finalized then, so SQLite keeps the connection until it is
    /// (https://www.sqlite.org/c3ref/close.html), and no interrupt is sent
    /// to a closed handle any more: the read has to end by itself there,
    /// the way a read on SQL Server ends when its connection closes.
    @Test(arguments: ["", "; SELECT 1"])
    func aCloseBetweenTwoBatchesEndsTheRead(rest: String) async throws {
        let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
        let total = 400 * SQLiteConnection.batchSize
        let events = connection.execute(
            "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < \(total)) SELECT x FROM c" + rest
        )
        let outcome: (rows: Int, failure: String) = try await within {
            var rows = 0
            do {
                for try await event in events {
                    guard case .rows(let batch) = event else { continue }
                    if rows == 0 { await connection.close() }
                    rows += batch.count
                }
                return (rows, "none")
            } catch {
                return (rows, "\(error)")
            }
        }

        #expect(outcome.failure == "\(DriverError.notConnected)")
        #expect(outcome.rows < total)
    }

    /// Stop comes from any thread while the connection closes on its actor.
    /// The test passes without the lock as well: what the lock prevents is a
    /// use of freed memory, which only a run under the address sanitizer
    /// would show.
    @Test func cancelsThatRaceTheCloseEndWithTheHandleClosed() async throws {
        for _ in 0..<50 {
            let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
            async let cancels: Void = withTaskGroup(of: Void.self) { group in
                for _ in 0..<8 { group.addTask { connection.cancelCurrentQuery() } }
            }
            await connection.close()
            await cancels
            #expect(!connection.handle.interrupt())
        }
    }

    /// SQLite gives no number for a count that was stopped.
    @Test func aStoppedCountSaysHowManyRowsItPassed() async throws {
        let path = NSTemporaryDirectory() + "berrydb-stop-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path, registrar: nil), total: Int64 = 2_000_000
        try await within {
            _ = try await rows("""
                CREATE TABLE t (a INTEGER);
                WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < \(total)) INSERT INTO t SELECT x FROM c
                """, on: connection)
        }
        // A stop can come before the count or after it, so each try waits
        // for another time.
        for wait in 1...60 {
            let (passed, report) = AsyncStream<Int64>.makeStream()
            let counting = Task {
                try await RowCounting.$report.withValue({ if !$1 { report.yield($0) } }) {
                    try await connection.introspector.tableStats(TableRef(name: "t"))
                }
            }
            try await Task.sleep(for: .milliseconds(wait))
            connection.cancelCurrentQuery()
            let result = await counting.result
            report.finish()
            var numbers: [Int64] = []
            for await number in passed { numbers.append(number) }
            guard case .failure = result, let number = numbers.first else { continue }
            #expect(numbers.count == 1)
            #expect((1..<total).contains(number))
            return await connection.close()
        }
        Issue.record("no count was stopped on its way")
        await connection.close()
    }
}
