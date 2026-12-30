import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SQLite3
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite waits for a lock")
struct SQLiteLockWaitTests {
    /// Runs `body` with a connection to a file with the table "t", which
    /// another connection has locked with `lock`.
    private func onLockedFile(_ lock: String, _ body: (SQLiteConnection) async throws -> Void) async throws {
        let path = NSTemporaryDirectory() + "berrydb-wait-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let holder = try SQLiteConnection(path: path, registrar: nil)
        let connection = try SQLiteConnection(path: path, registrar: nil)
        try await rows("CREATE TABLE t (a INTEGER); \(lock)", on: holder)
        try await body(connection)
        await connection.close()
        await holder.close()
    }

    /// How `sql` ends as the statement of `turn`.
    private func end(
        of sql: String, as turn: StatementTurn, on connection: SQLiteConnection, isReadOnly: Bool = false
    ) async -> String {
        let events = StatementTurn.$offered.withValue(turn) {
            isReadOnly ? connection.executeReadOnly(sql, timeout: .seconds(60)) : connection.execute(sql)
        }
        do {
            for try await _ in events {}
            return "it ran"
        } catch {
            return "\(error)"
        }
    }

    private final class Stop: Sendable {
        let send: @Sendable () -> Void
        init(_ send: @escaping @Sendable () -> Void) { self.send = send }
    }

    /// SQLite tells of a statement as it begins, which is before it asks for
    /// the lock (`OP_Init` in `src/vdbe.c`, 3.51.0). A stop that comes then
    /// finds the wait ahead of it.
    @Test(arguments: [true, false])
    func aStopEndsTheWait(ofTheStatement: Bool) async throws {
        try await onLockedFile("BEGIN IMMEDIATE") { connection in
            // Reads the schema, which would begin a statement of its own.
            try await rows("SELECT * FROM t", on: connection)
            let turn = StatementTurn()
            let stop = Stop { if ofTheStatement { _ = turn.cancel() } else { connection.cancelCurrentQuery() } }
            sqlite3_trace_v2(connection.handle.db, UInt32(SQLITE_TRACE_STMT), { _, context, _, _ in
                if let context { Unmanaged<Stop>.fromOpaque(context).takeUnretainedValue().send() }
                return 0
            }, Unmanaged.passUnretained(stop).toOpaque())

            #expect(await end(of: "INSERT INTO t VALUES (1)", as: turn, on: connection) == "\(DriverError.cancelled)")

            sqlite3_trace_v2(connection.handle.db, 0, nil, nil)
            withExtendedLifetime(stop) {}
        }
    }

    private final class Waiting: Sendable {
        let handle: SQLiteHandle
        let turn: StatementTurn
        init(_ handle: SQLiteHandle, _ turn: StatementTurn) { (self.handle, self.turn) = (handle, turn) }
    }

    /// SQLite reads the schema as it compiles the first statement. No
    /// interrupt is sent then, since the statement does not run yet.
    @Test(arguments: [false, true])
    func aStopEndsTheWaitForTheSchema(isReadOnly: Bool) async throws {
        try await onLockedFile("BEGIN EXCLUSIVE") { connection in
            let turn = StatementTurn()
            let waiting = Waiting(connection.handle, turn)
            sqlite3_busy_handler(connection.handle.db, { context, tries in
                guard let context else { return 0 }
                let waiting = Unmanaged<Waiting>.fromOpaque(context).takeUnretainedValue()
                waiting.turn.cancel()
                return waiting.handle.waitForLock(after: tries) ? 1 : 0
            }, Unmanaged.passUnretained(waiting).toOpaque())

            #expect(await end(of: "SELECT * FROM t", as: turn, on: connection, isReadOnly: isReadOnly) == "\(DriverError.cancelled)")

            sqlite3_busy_handler(connection.handle.db, nil, nil)
            withExtendedLifetime(waiting) {}
        }
    }

    /// With a wait of one millisecond, so the test does not depend on time.
    @Test func aWaitThatRunsOutIsNoStop() async throws {
        try await onLockedFile("BEGIN IMMEDIATE") { connection in
            try await rows("PRAGMA busy_timeout = 1", on: connection)
            do {
                try await rows("INSERT INTO t VALUES (1)", on: connection)
                Issue.record("the lock was not held")
            } catch DriverError.queryFailed(_, let code, let fields) {
                #expect(code == SQLITE_BUSY)
                #expect(fields?.isSQLiteLock == true)
            }
        }
    }

    /// SQLite's own handler sets these pauses and ends them as they add up to
    /// the time.
    @Test func thePausesAreThoseOfSQLite() {
        let pauses = (0..<100).compactMap { SQLiteHandle.pause(after: $0, of: 3000) }
        #expect(pauses.count == 39)
        #expect(Array(pauses.prefix(14)) == [1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100, 100, 100])
        #expect(pauses.last == 72)
        #expect(pauses.reduce(0, +) == 3000)
        #expect((0..<4).map { SQLiteHandle.pause(after: $0, of: 4) } == [1, 2, 1, nil])
        #expect(SQLiteHandle.pause(after: 0, of: 0) == nil)
    }

    /// A time that somebody sets counts from then on, and reads back.
    @Test func theTimeOfThePragmaIsTheTimeOfTheWait() async throws {
        let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
        let handle = connection.handle
        #expect(handle.longestWait == 3000)
        #expect(try await rows("PRAGMA busy_timeout", on: connection) == [[.int(3000)]])

        let settings: [(sql: String, time: Int32)] = [
            ("PRAGMA busy_timeout = 20", 20), ("pragma main.Busy_Timeout(30)", 30), ("PRAGMA busy_timeout = 0", 0),
            ("PRAGMA busy_timeout = 40; SELECT 1", 40), ("PRAGMA busy_timeout = -1", 0),
            ("PRAGMA busy_timeout = 50", 50), ("SELECT 'busy_timeout = 60'", 50),
        ]
        for (sql, time) in settings {
            try await rows(sql, on: connection)
            #expect(handle.longestWait == time, "\(sql)")
            try await rows("SELECT 1", on: connection)
            #expect(try await rows("PRAGMA busy_timeout", on: connection) == [[.int(Int64(time))]], "\(sql)")
        }

        // The error is the one of the text, and the time stays.
        await #expect(throws: DriverError.self) { try await rows("SELECT busy_timeout FROM nowhere", on: connection) }
        #expect(handle.longestWait == 50)
        await connection.close()
    }
}
