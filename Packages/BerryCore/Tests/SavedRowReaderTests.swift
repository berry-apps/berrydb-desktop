import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("SavedRowReader")
struct SavedRowReaderTests {
    private func session(
        on connection: any DriverConnection, driver: DriverID = .sqlite, transactions: Bool = true
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "saved"),
            connection: connection, capabilities: Capabilities(transactions: transactions),
            dialect: TestSQLDialect(transactions: transactions ? .sqlite : .none), driverDisplayName: "Saved",
            tunnel: nil, recordHistory: false
        )
    }

    private func withTable(_ setup: [String], _ body: (Session) async throws -> Void) async throws {
        let path = NSTemporaryDirectory() + "berrydb-saved-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let connection = try SQLiteConnection(path: path)
        for sql in setup {
            for try await _ in connection.execute(sql) {}
        }
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await body(session)
        await connection.close()
    }

    private let changes = ChangeSet(table: TableRef(name: "t"), pkColumns: ["a", "b"])

    @Test func rowsAreMatchedByKeyWhateverTheirOrder() async throws {
        try await withTable([
            "CREATE TABLE t (b TEXT, a INTEGER, v TEXT, PRIMARY KEY (a, b))",
            "INSERT INTO t VALUES ('x', 1, 'one'), ('y', 1, 'two'), ('x', 2, 'three')",
        ]) { session in
            let keys: [ChangeSet.RowKey] = [
                ["a": .int(2), "b": .text("x")], ["a": .int(9), "b": .text("x")], ["a": .int(1), "b": .text("y")],
            ]
            let rows = try await SavedRowReader.rows(withKeys: keys, of: changes, on: session)
            #expect(rows.mapValues { $0.value(of: "V") } == [0: .text("three"), 2: .text("two")])
        }
    }

    /// The key was typed in another case than the column stores, and the
    /// column compares without regard to it.
    @Test func aRowStoredUnderAnotherSpellingIsFound() async throws {
        try await withTable([
            "CREATE TABLE t (a INTEGER, b TEXT COLLATE NOCASE, v TEXT, PRIMARY KEY (a, b))",
            "INSERT INTO t VALUES (1, 'Key', 'one'), (2, 'other', 'two')",
        ]) { session in
            let keys: [ChangeSet.RowKey] = [["a": .int(1), "b": .text("KEY")], ["a": .int(2), "b": .text("other")]]
            let rows = try await SavedRowReader.rows(withKeys: keys, of: changes, on: session)
            #expect(rows.mapValues { $0.value(of: "v") } == [0: .text("one"), 1: .text("two")])
        }
    }

    @Test func manyKeysAreReadInAFewStatements() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.sqlite)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let keys = (0..<250).map { ["a": BerryValue.int(Int64($0)), "b": .text("x")] }
        #expect(try await SavedRowReader.rows(withKeys: keys, of: changes, on: session).isEmpty)
        #expect(connection.statements.filter { $0.hasPrefix("SELECT") }.count == 3)
        #expect(try await SavedRowReader.rows(withKeys: [], of: changes, on: session).isEmpty)
        #expect(connection.statements.filter { $0.hasPrefix("SELECT") }.count == 3)
    }

    /// No transaction is opened for the read, and one the user opened is not
    /// ended by it.
    @Test func theReadOpensNoTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.sqlite)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        _ = try await SavedRowReader.rows(withKeys: [["a": .int(1), "b": .text("x")]], of: changes, on: session)
        #expect(!connection.statements.contains { $0.hasPrefix("BEGIN") || $0 == "COMMIT" || $0 == "ROLLBACK" })
    }

    @Test func theKeyOfANewRowIsComparedAsText() {
        let one = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        #expect(SavedRowReader.key(ofInserted: ["ID": .int(7)], in: one, driver: .postgres) == ["id": .text("7")])
        #expect(SavedRowReader.key(ofInserted: ["id": .int(7)], in: one, driver: .sqlite) == ["id": .int(7)])
        #expect(SavedRowReader.key(ofInserted: ["id": .int(7)], in: one, driver: .dynamodb) == ["id": .int(7)])
        #expect(SavedRowReader.key(ofInserted: ["id": .null], in: one, driver: .sqlite) == nil)
        #expect(SavedRowReader.key(ofInserted: ["v": .int(7)], in: one, driver: .sqlite) == nil)
        #expect(SavedRowReader.key(ofInserted: ["a": .int(1), "b": .text("x")], in: changes, driver: .mysql)
            == ["a": .text("1"), "b": .text("x")])
        let none = ChangeSet(table: TableRef(name: "t"), pkColumns: [])
        #expect(SavedRowReader.key(ofInserted: ["id": .int(7)], in: none, driver: .sqlite) == nil)
    }
}
