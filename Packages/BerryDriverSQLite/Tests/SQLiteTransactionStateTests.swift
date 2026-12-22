import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverSQLite

/// `serverTransactionState()` against what each statement leaves open.
@Suite("SQLite transaction state")
struct SQLiteTransactionStateTests {
    private func withConnection(_ body: (SQLiteConnection) async throws -> Void) async throws {
        let path = NSTemporaryDirectory() + "berrydb-state-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path, registrar: nil)
        do {
            try await body(connection)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
        #expect(await connection.serverTransactionState() == .unknown)
    }

    private func run(_ sql: String, on connection: SQLiteConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    @Test func followsEachStatement() async throws {
        try await withConnection { connection in
            let steps: [(String, ServerTransactionState)] = [
                ("CREATE TABLE t (id INTEGER PRIMARY KEY)", .none), ("BEGIN", .open), ("INSERT INTO t VALUES (1)", .open),
                ("SAVEPOINT a", .open), ("RELEASE a", .open), ("COMMIT", .none), ("BEGIN; SELECT 1; ROLLBACK", .none),
                ("SAVEPOINT a", .open), ("RELEASE a", .none),
            ]
            for (sql, state) in steps {
                try await run(sql, on: connection)
                #expect(await connection.serverTransactionState() == state, "after \(sql)")
            }
        }
    }

    /// No keyword tells either of these. The conflict clause rolls the whole
    /// transaction back (https://www.sqlite.org/lang_conflict.html), and a
    /// script that fails after its BEGIN leaves one open.
    @Test func followsFailedStatements() async throws {
        try await withConnection { connection in
            try await run("CREATE TABLE t (id INTEGER PRIMARY KEY); INSERT INTO t VALUES (1); BEGIN", on: connection)
            await #expect(throws: DriverError.self) {
                try await run("INSERT OR ROLLBACK INTO t VALUES (1)", on: connection)
            }
            #expect(await connection.serverTransactionState() == .none)

            await #expect(throws: DriverError.self) {
                try await run("BEGIN; INSERT INTO t VALUES (1)", on: connection)
            }
            #expect(await connection.serverTransactionState() == .open)
        }
    }
}
