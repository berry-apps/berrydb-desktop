import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SQLite3
import Testing

@testable import BerryDriverSQLite

/// SQLite works on the thread that calls it and sleeps there while it waits
/// for a lock. Whatever ends the statement or the wait is a task, which needs
/// a thread of the shared pool. `.serialized`: when a test here fails, it has
/// filled that pool, and the next one would run out of time behind it.
@Suite("SQLite threads", .serialized)
struct SQLiteThreadTests {
    /// How each statement ended.
    private func ends(of statements: [Task<[[BerryValue]], any Error>]) async throws -> [String] {
        try await within {
            var ends: [String] = []
            for statement in statements {
                do {
                    let rows = try await statement.value
                    ends.append("\(rows.count) rows")
                } catch {
                    ends.append("\(error)")
                }
            }
            return ends
        }
    }

    /// Each statement is one step of SQLite that sleeps for a millisecond at
    /// each row, so it needs no core, and that takes at least five minutes
    /// when nothing stops it.
    @Test func moreStatementsThanSharedThreadsAreStopped() async throws {
        let gathering = Gathering()
        let endless = """
            WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + tick() FROM c WHERE x < 300000) SELECT count(*) FROM c
            """
        var connections: [SQLiteConnection] = []
        var turns: [StatementTurn] = []
        var statements: [Task<[[BerryValue]], any Error>] = []
        for _ in 0..<Gathering.crowd {
            let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
            // Without SQLITE_DETERMINISTIC it is called for each row
            // (https://www.sqlite.org/c3ref/c_deterministic.html).
            let status = sqlite3_create_function_v2(
                connection.handle.db, "tick", 0, SQLITE_UTF8, Unmanaged.passRetained(gathering).toOpaque(),
                { context, _, _ in
                    let gathering = Unmanaged<Gathering>.fromOpaque(sqlite3_user_data(context)).takeUnretainedValue()
                    guard gathering.arrive() else {
                        return sqlite3_result_error(context, "the statements did not all run at once", -1)
                    }
                    usleep(1000)
                    sqlite3_result_int(context, 1)
                },
                nil, nil, { context in
                    if let context { Unmanaged<Gathering>.fromOpaque(context).release() }
                }
            )
            try #require(status == SQLITE_OK)
            let turn = StatementTurn()
            connections.append(connection)
            turns.append(turn)
            statements.append(Task {
                try await StatementTurn.$offered.withValue(turn) { try await rows(endless, on: connection) }
            })
        }

        try await until { gathering.hasMet != nil }
        for turn in turns { turn.cancel() }

        let found = try await ends(of: statements)
        #expect(found == Array(repeating: "\(DriverError.cancelled)", count: Gathering.crowd))
        for connection in connections { await connection.close() }
    }

    /// In the sandbox a database opens once file coordination has answered.
    @Test func moreOpeningsThanSharedThreadsWaitForFileCoordination() async throws {
        let path = NSTemporaryDirectory() + "berrydb-threads-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let gathering = Gathering()
        let openings = (0..<Gathering.crowd).map { _ in
            // One for each, since a registrar takes one database at a time.
            // It gives up later than the gathering does.
            let registrar = SQLiteRelatedItems.Registrar(
                add: { _ in _ = gathering.arrive() }, claim: { _ in }, remove: { _ in }, deadline: .seconds(240)
            )
            return Task { try await SQLiteConnection.open(path: path, registrar: registrar) }
        }
        try await within {
            for opening in openings { try await opening.value.close() }
        }
        #expect(gathering.hasMet == true)
    }

    /// The lock is given back by a task that starts once every connection
    /// waits for it.
    @Test func moreConnectionsThanSharedThreadsWaitForALock() async throws {
        let path = NSTemporaryDirectory() + "berrydb-threads-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let holder = try SQLiteConnection(path: path, registrar: nil)
        try await rows("CREATE TABLE t (a INTEGER); BEGIN IMMEDIATE", on: holder)
        let gathering = Gathering()
        var connections: [SQLiteConnection] = []
        var statements: [Task<[[BerryValue]], any Error>] = []
        for number in 0..<Gathering.crowd {
            let connection = try SQLiteConnection(path: path, registrar: nil)
            // In place of the connection's own handler, which sleeps as well.
            // Its argument is never released, since SQLite does not say when
            // it is done with it. Five minutes of tries end a wait for a lock
            // that is not given back.
            sqlite3_busy_handler(connection.handle.db, { context, tries in
                guard let context, tries < 60_000 else { return 0 }
                guard Unmanaged<Gathering>.fromOpaque(context).takeUnretainedValue().arrive() else { return 0 }
                usleep(5000)
                return 1
            }, Unmanaged.passRetained(gathering).toOpaque())
            connections.append(connection)
            statements.append(Task { try await rows("INSERT INTO t VALUES (\(number))", on: connection) })
        }

        try await until { gathering.hasMet != nil }
        try await rows("COMMIT", on: holder)

        let found = try await ends(of: statements)
        #expect(found == Array(repeating: "0 rows", count: Gathering.crowd))
        #expect(try await rows("SELECT count(*) FROM t", on: holder) == [[.int(Int64(Gathering.crowd))]])
        for connection in connections + [holder] { await connection.close() }
    }
}
