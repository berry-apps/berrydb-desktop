import BerryDriverKit
import Foundation
import SQLite3
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite error names")
struct SQLiteErrorNameTests {
    @Test(arguments: [
        ("INSERT INTO t VALUES (1, 'a')", 19, "SQLITE_CONSTRAINT_PRIMARYKEY"),
        ("INSERT INTO t VALUES (2, 'a')", 19, "SQLITE_CONSTRAINT_UNIQUE"),
        ("INSERT INTO t VALUES (2, NULL)", 19, "SQLITE_CONSTRAINT_NOTNULL"),
        ("INSERT INTO t VALUES (2, '')", 19, "SQLITE_CONSTRAINT_CHECK"),
        ("SELECT * FROM u", 1, "SQLITE_ERROR"),
    ] as [(String, Int32, String)])
    func aServerErrorHasItsNameAndStillItsPrimaryCode(sql: String, code: Int32, name: String) async throws {
        let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
        for try await _ in connection.execute(
            "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE CHECK (name <> '')); INSERT INTO t VALUES (1, 'a')"
        ) {}
        let error = await #expect(throws: DriverError.self) { for try await _ in connection.execute(sql) {} }
        await connection.close()
        guard case .queryFailed(_, code, let fields?)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(fields.code == name && !fields.isStop)
    }

    /// Another connection writes, or has saved since this one read
    /// (https://www.sqlite.org/rescode.html#busy_snapshot).
    @Test(arguments: [["BEGIN IMMEDIATE"], ["INSERT INTO t VALUES (1)"]])
    func aRefusalForALockIsNoFaultOfTheStatement(others: [String]) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("t.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let connection = try SQLiteConnection(path: path, registrar: nil), other = try SQLiteConnection(path: path, registrar: nil)
        for sql in ["PRAGMA journal_mode = WAL", "PRAGMA busy_timeout = 0", "CREATE TABLE t (id INT)", "BEGIN", "SELECT * FROM t"] {
            for try await _ in connection.execute(sql) {}
        }
        for sql in others { for try await _ in other.execute(sql) {} }
        let error = await #expect(throws: DriverError.self) {
            for try await _ in connection.execute("INSERT INTO t VALUES (2)") {}
        }
        await connection.close()
        await other.close()
        #expect(error?.isStopByServer == true)
        guard case .queryFailed(_, SQLITE_BUSY, let fields?)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(fields.code == "SQLITE_BUSY")
    }

    /// Counted from the start of the text, also in a later statement of it.
    @Test(arguments: [
        ("SELECT 'é'; SELECT nmae", .utf8(20)), ("SELECT 'é'; SELECT 1 +", .utf8(23)),
        ("SELECT 'é'; SELECT * FROM main.t", nil), ("SELECT 'é'; SELECT * FROM t", .name("t")),
    ] as [(String, ErrorPlace?)])
    func anErrorHasItsPlaceInTheWholeText(sql: String, place: ErrorPlace?) async throws {
        let connection = try SQLiteConnection(path: ":memory:", registrar: nil)
        let error = await #expect(throws: DriverError.self) { for try await _ in connection.execute(sql) {} }
        await connection.close()
        guard case .queryFailed(_, _, let fields?)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(fields.place == place)
    }

    /// The last name of each list, and codes that have none here.
    @Test func theNamesStandAtTheirNumbers() {
        #expect(SQLiteErrorName.name(ofExtendedCode: 26) == "SQLITE_NOTADB")
        #expect(SQLiteErrorName.name(ofExtendedCode: 3091) == "SQLITE_CONSTRAINT_DATATYPE")
        #expect(SQLiteErrorName.name(ofExtendedCode: 1032) == "SQLITE_READONLY")
        #expect(SQLiteErrorName.name(ofExtendedCode: 101) == nil)
    }
}
