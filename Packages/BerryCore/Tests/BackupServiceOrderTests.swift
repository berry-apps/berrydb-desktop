import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("Backup order")
struct BackupServiceOrderTests {
    private func written(
        _ dump: SchemaDump, options: BackupService.SQLBackupOptions = .init()
    ) async throws -> (text: String, leftOut: [SchemaDump.LeftOut], emptyTables: Set<TableRef>) {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-order-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = folder.appendingPathComponent("db.sqlite"), file = folder.appendingPathComponent("dump.sql")
        FileManager.default.createFile(atPath: database.path, contents: nil)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: database.path))
        let handle = try FileHandle(forWritingTo: file)
        var empty = Set<TableRef>()
        let leftOut = try await BackupService.write(dump, of: session, options: options, to: handle) {
            empty = $0
            return [.init(kind: "SEQUENCE POSITION", name: "s", statements: ["SET POSITION"])]
        }
        try handle.close()
        return (try String(contentsOf: file, encoding: .utf8), leftOut, empty)
    }

    private var dump: SchemaDump {
        var dump = SchemaDump()
        dump.opening = ["SET OPENING"]
        dump.closing = ["RESET OPENING"]
        dump.beforeRows = [.init(kind: "TABLE", name: "t", statements: ["CREATE TABLE t (id int)"])]
        dump.rows = [
            .init(name: "t", table: TableRef(name: "t"), query: "SELECT 1 AS id", rules: .init()),
            .init(name: "none", table: TableRef(name: "none"), query: "SELECT 1 AS id WHERE 0", rules: .init()),
        ]
        dump.afterRows = [.init(kind: "FOREIGN KEYS", name: "t", statements: ["ALTER TABLE t ADD FOREIGN KEY", "CREATE VIEW v AS SELECT 1 -- one"])]
        return dump
    }

    @Test func constraintsAfterData() async throws {
        let (text, _, empty) = try await written(dump)
        #expect(text == """
            SET OPENING;

            -- TABLE: t
            CREATE TABLE t (id int);

            -- Data: t
            INSERT INTO "t" ("id") VALUES
              (1);

            -- Data: none

            -- SEQUENCE POSITION: s
            SET POSITION;

            -- FOREIGN KEYS: t
            ALTER TABLE t ADD FOREIGN KEY;
            CREATE VIEW v AS SELECT 1 -- one
            ;

            RESET OPENING;

            """)
        #expect(empty == [TableRef(name: "none")])
    }

    @Test func aPartThatIsNotWantedIsLeftOut() async throws {
        let structure = try await written(dump, options: .init(includeData: false)).text
        #expect(structure.contains("FOREIGN KEY"))
        for part in ["INSERT", "POSITION"] { #expect(!structure.contains(part)) }
        let rows = try await written(dump, options: .init(includeStructure: false)).text
        for part in ["INSERT", "POSITION", "SET OPENING"] { #expect(rows.contains(part)) }
        #expect(!rows.contains("CREATE"))
    }

    /// Neither a name nor its line break becomes a statement.
    @Test func whatIsLeftOutIsNamedOnOneLine() async throws {
        var dump = dump
        let item = SchemaDump.LeftOut(kind: "foreign server", name: "a\nDROP TABLE t;", reason: .mayHoldSecret)
        dump.leftOut = [item, item]
        dump.beforeRows = [.init(kind: "TABLE", name: "b\r\nDROP TABLE t;", statements: [])]
        let (text, leftOut, _) = try await written(dump)
        #expect(leftOut == [item])
        #expect(text.hasPrefix("-- Not in this backup: foreign server a DROP TABLE t; (its definition can hold a password or a key)\n"))
        #expect(text.contains("\n-- TABLE: b DROP TABLE t;\n"))
    }

    @Test func eachItemFollowsWhatItNeeds() {
        #expect(DependencyOrder.sorted(["a", "b", "c", "d"], needs: ["a": ["c"], "c": ["d", "elsewhere"]]) == ["d", "c", "a", "b"])
        // A circle ends, and every item stays.
        #expect(Set(DependencyOrder.sorted(["a", "b"], needs: ["a": ["b"], "b": ["a"]])) == ["a", "b"])
        let chain = Array(0..<100_000)
        let needs = Dictionary(uniqueKeysWithValues: chain.dropLast().map { ($0, Set([$0 + 1])) })
        #expect(DependencyOrder.sorted(chain, needs: needs) == chain.reversed())
    }
}
