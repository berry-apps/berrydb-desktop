import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryGraph

@Suite("Schema script on SQLite", .serialized)
struct SchemaScriptSQLiteTests {
    private func run(_ one: [String], _ other: [String], _ body: (SchemaScriptRun) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berrydb-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = ConnectionManager()
        var sessions: [Session] = []
        for (name, statements) in [("source", one), ("target", other)] {
            let path = folder.appendingPathComponent("\(name).sqlite").path
            FileManager.default.createFile(atPath: path, contents: nil)
            let session = try await manager.open(.sqlite(path: path))
            sessions.append(session)
            try await SchemaScriptRun.exec(statements, on: session)
        }
        let sides = sessions.map { SchemaScriptRun.Side(session: $0, schema: nil) }
        do {
            try await body(SchemaScriptRun(source: sides[0], target: sides[1], driver: .sqlite))
        } catch {
            Issue.record(error)
        }
        for session in sessions { await manager.close(session.id) }
    }

    @Test("Case 13: run on a copy, the script leaves no difference") func theScriptLeavesNoDifference() async throws {
        let source = [
            "CREATE TABLE buyer (id INTEGER PRIMARY KEY, code TEXT NOT NULL DEFAULT 'none', note TEXT)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, buyer INTEGER REFERENCES buyer (id) ON DELETE CASCADE, total BIGINT DEFAULT 2)",
            "CREATE INDEX orders_by_total ON orders (total) WHERE total > 10",
            "CREATE VIEW big AS SELECT id, total FROM orders WHERE total > 100",
            "CREATE TABLE invoice (id INTEGER PRIMARY KEY, payment INTEGER REFERENCES payment (id), code TEXT CHECK (code <> ''))",
            "CREATE TABLE payment (id INTEGER PRIMARY KEY, invoice INTEGER REFERENCES invoice (id), UNIQUE (invoice))",
            "CREATE VIEW open_invoices AS SELECT id FROM invoice WHERE payment IS NULL",
        ]
        let target = [
            "CREATE TABLE buyer (id INTEGER PRIMARY KEY, code TEXT NOT NULL DEFAULT 'none', old TEXT)",
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, buyer INTEGER REFERENCES buyer (id), total INTEGER DEFAULT 1)",
            "CREATE INDEX orders_by_total ON orders (total)",
            "CREATE VIEW big AS SELECT id, total FROM orders WHERE total > 10",
        ]
        try await run(source, target) { try await $0.thereAndBack() }
    }

    @Test("Case 13: tables that go come back empty") func removedTables() async throws {
        let target = [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY)", "CREATE TABLE legacy (id INTEGER PRIMARY KEY, name TEXT)",
            "CREATE INDEX legacy_name ON legacy (name)", "CREATE VIEW gone AS SELECT id FROM legacy",
        ]
        try await run([target[0]], target) { run in
            let usual = try await run.script { $0.usual }
            #expect(usual.script.statements.map(\.sql) == ["DROP VIEW \"gone\""])
            try await run.thereAndBack()
        }
    }

    @Test("Case 15: a copy of a table keeps the rows that refer to it, and is no migration") func aCopiedTable() async throws {
        func tables(_ type: String) -> [String] {
            [
                "CREATE TABLE buyer (id INTEGER PRIMARY KEY, code \(type))",
                "CREATE TABLE orders (id INTEGER PRIMARY KEY, buyer INTEGER REFERENCES buyer (id) ON DELETE CASCADE)",
            ]
        }
        let rows = ["INSERT INTO buyer VALUES (1, 7)", "INSERT INTO orders VALUES (1, 1), (2, 1)", "PRAGMA foreign_keys = ON"]
        try await run(tables("TEXT"), tables("INTEGER") + rows) { run in
            let script = try await run.script { $0.usual }.script
            #expect(script.migrationObstacle == .copiesTables)
            for statements in [script.statements, script.wayBack] {
                #expect(!statements.isEmpty && script.text(of: statements, isMigration: true).isEmpty)
                try await SchemaScriptRun.exec(text: script.text(of: statements), .sqlite, on: run.target.session)
                let left = try await SchemaScriptRun.value("SELECT CAST(count(*) AS TEXT) FROM orders", on: run.target.session)
                #expect(left == "2")
                let keys = try await SchemaScriptRun.value("SELECT CAST(foreign_keys AS TEXT) FROM pragma_foreign_keys", on: run.target.session)
                #expect(keys == "1")
            }
        }
    }

    @Test("Case 15: a new table is a migration that runs in a transaction") func aMigration() async throws {
        try await run(["CREATE TABLE orders (id INTEGER PRIMARY KEY)"], []) { run in
            let script = try await run.script { $0.usual }.script
            #expect(script.migrationObstacle == nil)
            let text = "BEGIN;\n" + script.text(of: script.statements, isMigration: true) + "COMMIT;"
            try await SchemaScriptRun.exec(text: text, .sqlite, on: run.target.session)
            let left = try run.differences(try await run.snapshot(run.source), try await run.snapshot(run.target))
            #expect(left.isEmpty, "\(left)")
        }
    }

    @Test("Case 6: a table that a key still refers to stays") func aTableStillReferredTo() async throws {
        let orders = "CREATE TABLE orders (id INTEGER PRIMARY KEY, legacy INTEGER REFERENCES Legacy (id) ON DELETE CASCADE)"
        try await run([orders], ["CREATE TABLE legacy (id INTEGER PRIMARY KEY)", orders]) { run in
            let made = try await run.script { Set($0.items.map(\.id)) }
            #expect(Array(made.script.left.values) == [.stillReferenced("orders")], "\(made.script.left)")
        }
        // Without the key in the source, the key goes first.
        try await run(["CREATE TABLE orders (id INTEGER PRIMARY KEY, legacy INTEGER)"], ["CREATE TABLE legacy (id INTEGER PRIMARY KEY)", orders]) { run in
            let builder = try await run.script { Set($0.items.map(\.id)) }.builder
            let removal = try #require(builder.unasked.first)
            #expect(removal.needs.count == 1)
        }
    }

    private static let defaults = """
        (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')), day TEXT DEFAULT CURRENT_DATE, sum INTEGER NOT NULL DEFAULT (1 + 1),
        name TEXT DEFAULT 'it''s', rate REAL DEFAULT -1.5, flag INTEGER DEFAULT TRUE)
        """

    @Test("Case 13: a default that is an expression is written as one") func expressionsAsDefaults() async throws {
        // One table is made, and one comes back.
        try await run(["CREATE TABLE new \(Self.defaults)"], ["CREATE TABLE old \(Self.defaults)"]) { try await $0.thereAndBack() }
    }

    @Test("Case 5: SQLite adds no column whose default it has to work out") func aDefaultWorkedOut() async throws {
        let one = [
            "CREATE TABLE orders (id INTEGER PRIMARY KEY, at TEXT DEFAULT CURRENT_TIMESTAMP, sum INTEGER DEFAULT (1 + 1), note TEXT DEFAULT ('none'))",
        ]
        let other = ["CREATE TABLE orders (id INTEGER PRIMARY KEY, seen TEXT DEFAULT CURRENT_TIMESTAMP)", "INSERT INTO orders (id) VALUES (1)"]
        try await run(one, other) { run in
            let made = try await run.script { Set($0.items.map(\.id)) }
            #expect(Array(made.script.left.values) == [.defaultWorkedOut, .defaultWorkedOut], "\(made.script.left)")
            // The rest runs with a row in the table.
            try await SchemaScriptRun.exec(made.script.statements.map(\.sql), on: run.target.session)
            let note = try await SchemaScriptRun.value("SELECT note FROM orders", on: run.target.session)
            #expect(note == "none")
            // The removed column cannot come back by a statement.
            #expect(made.script.isWayBackPartial && !made.script.wayBack.contains { $0.sql.contains("seen") })
            try await SchemaScriptRun.exec(made.script.wayBack.map(\.sql), on: run.target.session)
        }
    }

    @Test("Case 5: a check of a table that is there stays, with its reason") func aCheckStays() async throws {
        let one = ["CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER CHECK (total > 0), note TEXT)"]
        try await run(one, ["CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER)"]) { run in
            let made = try await run.script { Set($0.items.map(\.id)) }
            #expect(Array(made.script.left.values) == [.tableOfFile], "\(made.script.left)")
            #expect(made.script.statements.map(\.sql) == ["ALTER TABLE \"orders\" ADD COLUMN \"note\" TEXT"])
        }
    }
}
