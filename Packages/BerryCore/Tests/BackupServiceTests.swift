import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Backup / Restore (feature/04)")
struct BackupServiceTests {
    private func makeSession() async throws -> (Session, String) {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-backup-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: path))
        return (session, path)
    }

    @discardableResult
    private func exec(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func tempURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "berry-dump-\(UUID().uuidString).sql")
    }

    @Test func backupThenRestoreIntoAFreshDatabaseRoundTrips() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        try await exec("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, city TEXT)", on: source)
        try await exec("INSERT INTO people VALUES (1, 'An', 'Hanoi'), (2, 'Binh', NULL)", on: source)

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        let result = try await BackupService.backupSQL(session: source, to: dump)
        #expect(result.objectCount == 1)

        let text = try String(contentsOf: dump, encoding: .utf8)
        #expect(text.contains("CREATE TABLE"))
        #expect(text.localizedCaseInsensitiveContains("INSERT INTO"))

        // Restore into a separate, empty database — no DROP needed.
        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        let restored = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        #expect(restored.isComplete, "restore failures: \(restored)")

        let rows = try await exec("SELECT id, name, city FROM people ORDER BY id", on: target)
        #expect(rows == [
            [.int(1), .text("An"), .text("Hanoi")],
            [.int(2), .text("Binh"), .null],
        ])
    }

    @Test func aConnectionInReadOnlyModeIsBackedUp() async throws {
        let (source, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await exec("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT)", on: source)
        try await exec("INSERT INTO people VALUES (1, 'An')", on: source)
        var config = source.config
        config.isReadOnly = true
        let mode = try await ConnectionManager().open(config)
        await #expect(throws: DriverError.self) { try await exec("DELETE FROM people WHERE id = 1", on: mode) }

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        #expect(try await BackupService.backupSQL(session: mode, to: dump).objectCount == 1)
        #expect(try String(contentsOf: dump, encoding: .utf8).contains("'An'"))
    }

    /// The database file is damaged past its first pages, so the backup starts
    /// and then fails while it reads the rows.
    @Test func aFailedBackupLeavesTheEarlierFile() async throws {
        let (writer, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await exec("CREATE TABLE people (name TEXT)", on: writer)
        try await exec(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000) INSERT INTO people SELECT hex(randomblob(40)) FROM n",
            on: writer
        )
        await writer.connection.close()
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try file.seek(toOffset: 200_000)
        try file.write(contentsOf: Data(repeating: 0xFF, count: 100_000))
        try file.close()

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-dumps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dump = folder.appendingPathComponent("shop.sql")
        try Data("earlier backup".utf8).write(to: dump)

        let damaged = try await ConnectionManager().open(.sqlite(path: path))
        await #expect(throws: (any Error).self) {
            try await BackupService.backupSQL(session: damaged, to: dump)
        }
        #expect(try String(contentsOf: dump, encoding: .utf8) == "earlier backup")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["shop.sql"])
    }

    @Test func aFinishedBackupReplacesTheEarlierFile() async throws {
        let (source, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await exec("CREATE TABLE people (name TEXT)", on: source)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-dumps-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let dump = folder.appendingPathComponent("shop.sql")
        try Data("earlier backup".utf8).write(to: dump)

        try await BackupService.backupSQL(session: source, to: dump)
        let text = try String(contentsOf: dump, encoding: .utf8)
        #expect(text.contains("CREATE TABLE") && !text.contains("earlier backup"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["shop.sql"])
    }

    @Test func indexesViewsAndPositionsComeBack() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        for sql in [
            "CREATE TABLE people (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, upper_name TEXT GENERATED ALWAYS AS (upper(name)) STORED)",
            "CREATE UNIQUE INDEX people_name ON people (name) WHERE name IS NOT NULL",
            "CREATE VIEW z_names AS SELECT name FROM people",
            "CREATE VIEW a_names AS SELECT name FROM z_names",
            "INSERT INTO people (name) VALUES ('An'), ('Binh'), ('Chi')",
            "DELETE FROM people WHERE id = 3",
        ] { try await exec(sql, on: source) }

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, to: dump)
        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        let restored = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        #expect(restored.isComplete, "restore failures: \(restored)")

        let catalog = "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"
        #expect(try await exec(catalog, on: target) == exec(catalog, on: source))
        try await exec("INSERT INTO people (name) VALUES ('Dung')", on: target)
        #expect(try await exec("SELECT id, upper_name FROM people WHERE name = 'Dung'", on: target) == [[.int(4), .text("DUNG")]])
    }

    /// A trigger that is back before the rows would run for each of them.
    @Test func triggersFollowTheRows() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        try await exec("CREATE TABLE people (name TEXT)", on: source)
        try await exec("INSERT INTO people VALUES ('An')", on: source)
        try await exec("CREATE TRIGGER people_ai AFTER INSERT ON people BEGIN DELETE FROM people; END", on: source)
        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, to: dump)
        let text = try String(contentsOf: dump, encoding: .utf8)
        let rows = try #require(text.range(of: "INSERT INTO")), trigger = try #require(text.range(of: "CREATE TRIGGER"))
        #expect(rows.lowerBound < trigger.lowerBound)
    }

    /// Neither has a plain spelling in SQL. The second database keeps its text
    /// in UTF-16.
    @Test func textWithANULAndInfinityComeBack() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        try await exec("CREATE TABLE odd (id INTEGER PRIMARY KEY, name TEXT, size REAL)", on: source)
        try await exec("INSERT INTO odd VALUES (1, 'é' || char(0) || 'b''c', 9e999), (2, char(0), -9e999)", on: source)
        #expect(try await exec("SELECT name FROM odd WHERE id = 1", on: source) == [[.text("é\0b'c")]])

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, to: dump)
        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        try await exec("PRAGMA encoding = 'UTF-16'", on: target)
        let restored = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        #expect(restored.isComplete, "restore failures: \(restored)")
        #expect(try await exec("PRAGMA encoding", on: target) == [[.text("UTF-16le")]])
        let values = "SELECT id, name, size, typeof(name), typeof(size) FROM odd ORDER BY id"
        #expect(try await exec(values, on: target) == exec(values, on: source))
    }

    /// The statements of a trigger's body are valid on their own, so a
    /// restore that ends one at the `;` before it deletes the rows it has
    /// just written.
    @Test func triggerBodyIsNotRunByTheRestore() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        for sql in [
            "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT)",
            "CREATE TABLE log (m TEXT)",
            "INSERT INTO people VALUES (1, 'An'), (2, 'a;b')",
            """
            CREATE TRIGGER log_ai AFTER INSERT ON log BEGIN
                UPDATE people SET name = CASE WHEN name IS NULL THEN ';' ELSE name END;
                DELETE FROM people WHERE id > 0;
            END
            """,
        ] { try await exec(sql, on: source) }
        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, to: dump)
        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        let restored = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        #expect(restored.isComplete, "restore failures: \(restored)")
        #expect(try await exec("SELECT id, name FROM people ORDER BY id", on: target) == [[.int(1), .text("An")], [.int(2), .text("a;b")]])
        let catalog = "SELECT type, name, sql FROM sqlite_master ORDER BY type, name"
        #expect(try await exec(catalog, on: target) == exec(catalog, on: source))
    }

    @Test func structureOnlyOmitsData() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: source)
        try await exec("INSERT INTO t VALUES (1), (2)", on: source)

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(
            session: source, options: .init(includeStructure: true, includeData: false), to: dump
        )
        let text = try String(contentsOf: dump, encoding: .utf8)
        #expect(text.contains("CREATE TABLE"))
        #expect(!text.localizedCaseInsensitiveContains("INSERT INTO"))
    }

    /// SQLite takes a key to a table that comes later, but a person reads the
    /// file from the top, and another database may take it.
    @Test func structureOfTablesStartsWithTheReferencedOnes() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        for sql in [
            "CREATE TABLE items (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, \"by\" INTEGER REFERENCES CUSTOMERS (id), region INTEGER REFERENCES regions)",
            "CREATE TABLE customers (id INTEGER PRIMARY KEY, last INTEGER REFERENCES orders, friend INTEGER REFERENCES customers)",
            "CREATE TABLE regions (id INTEGER PRIMARY KEY)", "CREATE INDEX of_order ON items (order_id)",
            "INSERT INTO regions VALUES (7)",
        ] { try await exec(sql, on: source) }
        let tables = ["items", "orders", "customers"].map { SchemaObject(kind: .table, name: $0) }
        let made = try await BackupService.structure(of: tables, in: source)
        #expect(made.leftOut == [.init(kind: "table", name: "regions", reason: .needs("orders"))])
        #expect(made.sql.hasPrefix("-- Not in this file: table regions (orders needs it)\n"))
        #expect(!made.sql.contains("INSERT") && !made.sql.contains("backup"))

        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        for statement in try StatementSplitter.split(made.sql, driver: .sqlite) { try await exec(statement.sql, on: target) }
        #expect(try await exec("SELECT name FROM sqlite_master WHERE sql IS NOT NULL ORDER BY rowid", on: target)
            == ["customers", "orders", "items", "of_order"].map { [.text($0)] })
    }

    /// `String` takes two Unicode forms of a word for one, and SQLite keeps
    /// them as two tables.
    @Test func tablesWhoseNamesOnlyLookTheSameBothComeBack() async throws {
        let (one, other) = ("caf\u{E9}", "cafe\u{301}")
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        for sql in [
            "CREATE TABLE menus (id INTEGER PRIMARY KEY, one INTEGER REFERENCES \"\(one)\", other INTEGER REFERENCES \"\(other)\")",
            "CREATE TABLE \"\(one)\" (id INTEGER PRIMARY KEY AUTOINCREMENT, first TEXT)",
            "CREATE TABLE \"\(other)\" (id INTEGER PRIMARY KEY AUTOINCREMENT, second TEXT)",
            "INSERT INTO \"\(one)\" VALUES (3, 'one')", "INSERT INTO \"\(other)\" VALUES (8, 'other')",
        ] { try await exec(sql, on: source) }

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, to: dump)
        let (target, tp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: tp) }
        #expect(try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target)).isComplete)
        // By their bytes: the two names are equal here, too.
        #expect(try await exec("SELECT hex(name) FROM sqlite_master WHERE sql LIKE '%AUTOINCREMENT%' ORDER BY 1", on: target)
            == [[.text("63616665CC81")], [.text("636166C3A9")]])
        #expect(try await exec("SELECT id, first FROM \"\(one)\"", on: target) == [[.int(3), .text("one")]])
        #expect(try await exec("SELECT id, second FROM \"\(other)\"", on: target) == [[.int(8), .text("other")]])
        #expect(try await exec("SELECT hex(name), seq FROM sqlite_sequence ORDER BY 1", on: target)
            == [[.text("63616665CC81"), .int(8)], [.text("636166C3A9"), .int(3)]])

        func structure(_ names: String...) async throws -> BackupService.Structure {
            try await BackupService.structure(of: names.map { SchemaObject(kind: .table, name: $0) }, in: source)
        }
        let alone = try await structure(one)
        #expect(alone.sql.contains("first") && !alone.sql.contains("second"))
        let referring = try await structure("menus")
        #expect(referring.leftOut.count == 2 && referring.sql.components(separatedBy: "-- Not in this file: ").count == 3)
    }

    @Test func dataOnlyOmitsStructure() async throws {
        let (source, sp) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: sp) }
        try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: source)
        try await exec("INSERT INTO t VALUES (1)", on: source)

        let dump = tempURL()
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(
            session: source, options: .init(includeStructure: false, includeData: true), to: dump
        )
        let text = try String(contentsOf: dump, encoding: .utf8)
        #expect(!text.contains("CREATE TABLE"))
        #expect(text.localizedCaseInsensitiveContains("INSERT INTO"))
    }
}
