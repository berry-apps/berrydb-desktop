import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryDriverSQLite

@Suite("Triggers of a SQLite file with their texts")
struct SQLiteRoutinesTests {
    private static let list = """
        SELECT t.name, coalesce(o.name, t.tbl_name), t.sql
        FROM sqlite_schema t LEFT JOIN sqlite_schema o ON o.type IN ('table', 'view') AND o.name = t.tbl_name COLLATE NOCASE
        WHERE t.type = 'trigger' ORDER BY t.name
        """
    private static let others = """
        SELECT name FROM pragma_database_list WHERE name NOT IN ('main', 'temp')
        UNION ALL SELECT 'temp' WHERE EXISTS (SELECT 1 FROM sqlite_temp_schema WHERE type = 'trigger')
        """

    private func withDatabase(
        _ schema: [String], _ body: (SQLiteConnection, any RoutineReading) async throws -> Void
    ) async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        do {
            for sql in schema { for try await _ in connection.execute(sql) {} }
            try await body(connection, try #require(connection.introspector as? any RoutineReading))
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    private func id(_ name: String, on table: String) -> RoutineID {
        RoutineID(kind: .trigger, name: name, table: TableRef(name: table))
    }

    /// The catalog keeps the name of the table as the trigger spells it.
    @Test func triggersHaveTheirTable() async throws {
        let audit = "CREATE TRIGGER audit AFTER INSERT ON ORDERS BEGIN SELECT 1; END"
        let shown = "CREATE TRIGGER shown INSTEAD OF DELETE ON open_orders BEGIN SELECT 2; END"
        try await withDatabase([
            "CREATE TABLE orders (id INTEGER PRIMARY KEY)", "CREATE VIEW open_orders AS SELECT id FROM orders", shown, audit,
        ]) { _, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.map(\.id) == [id("audit", on: "orders"), id("shown", on: "open_orders")])
            #expect(listing.gaps.isEmpty && listing.serverIDs.isEmpty)
            let first = try #require(listing.entries.first)
            #expect(first.isRebuilt && first.mark == nil && first.changedAt == nil && first.gap == nil)
            #expect(first.textBytes == audit.utf8.count)
            #expect(first.facts == RoutineFacts(settings: [], timing: "AFTER", events: [.insert]))

            let texts = try await reader.routineTexts(of: listing.entries.map(\.id), in: listing)
            #expect(texts == [
                id("audit", on: "orders"): RoutineText(text: audit, form: .statement),
                id("shown", on: "open_orders"): RoutineText(text: shown, form: .statement),
            ])
        }
    }

    @Test func aNameInQuotesIsRead() async throws {
        let sql = #"CREATE TRIGGER "after insert on ""x"" -- it's" BEFORE DELETE ON [order lines] BEGIN SELECT 'a;b'; END"#
        try await withDatabase([
            "CREATE TABLE [order lines] (id INTEGER PRIMARY KEY)", sql,
            "CREATE TRIGGER `a.b` AFTER UPDATE OF \"id\" ON 'order lines' BEGIN SELECT 1; END",
        ]) { _, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            let quoted = id(#"after insert on "x" -- it's"#, on: "order lines")
            #expect(listing.entries.map(\.id) == [id("a.b", on: "order lines"), quoted])
            #expect(listing.entries.map(\.facts.timing) == ["AFTER", "BEFORE"])
            #expect(listing.entries.map(\.facts.events) == [[.update], [.delete]])
            #expect(try await reader.routineTexts(of: [quoted], in: listing) == [quoted: RoutineText(text: sql, form: .statement)])
        }
    }

    @Test func eventsAreThoseOfTheUndoCheck() async throws {
        try await withDatabase([
            "CREATE TABLE t (a INT, b INT)",
            "CREATE TRIGGER t1 DELETE ON t BEGIN SELECT 1; END",
            "CREATE TRIGGER t2 /* don't */ AFTER -- before\n UPDATE OF a, b ON t BEGIN SELECT 'it''s'; END",
            "CREATE TRIGGER IF NOT EXISTS main.t3 before insert on t when new.a > 0 begin select 1; end",
        ]) { connection, reader in
            let entries = try await reader.routines(in: .allUserSchemas).entries
            #expect(entries.map(\.facts.timing) == ["BEFORE", "AFTER", "BEFORE"])
            #expect(entries.map(\.facts.events) == [[.delete], [.update], [.insert]])
            let checked = try #require(connection.introspector as? any TableTriggerReading)
            let triggers = try await checked.triggers(of: TableRef(name: "t"))
            #expect(triggers == entries.map { TableTrigger(name: $0.id.name, events: Set($0.facts.events)) })
        }
    }

    @Test func thereAreNoStoredRoutines() async throws {
        try await withDatabase([]) { _, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.isEmpty && listing.gaps.isEmpty)
        }
        try await withDatabase([
            "CREATE TABLE t (a INT)", "CREATE INDEX i ON t (a)", "CREATE VIEW v AS SELECT a FROM t",
            "CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END",
        ]) { _, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.map(\.id) == [id("r", on: "t")])
        }
    }

    @Test func onlyTheCatalogIsAsked() async throws {
        try await withDatabase([
            "CREATE TABLE t (a INT)", "CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END",
        ]) { _, reader in
            let heard = Heard()
            try await StatementText.$listener.withValue({ heard.add($0) }) {
                let listing = try await reader.routines(in: .allUserSchemas)
                _ = try await reader.routineTexts(of: listing.entries.map(\.id), in: listing)
                #expect(try await reader.routineTexts(of: [], in: listing).isEmpty)
            }
            #expect(heard.texts == [Self.list, Self.others, Self.list])
        }
    }

    /// Both exist for this connection only, and the trigger in `temp` fires
    /// for a table of the file.
    @Test func whatOtherSchemasHaveIsAGap() async throws {
        try await withDatabase([
            "CREATE TABLE t (a INT)", "CREATE TEMP TABLE work (a INT)",
        ]) { connection, reader in
            #expect(try await reader.routines(in: .allUserSchemas).gaps.isEmpty)
            for sql in [
                "CREATE TRIGGER r AFTER INSERT ON t BEGIN SELECT 1; END", "ATTACH DATABASE ':memory:' AS archive",
                "CREATE TABLE archive.t (a INT)", "CREATE TRIGGER archive.old AFTER INSERT ON t BEGIN SELECT 1; END",
                "CREATE TEMP TRIGGER noted AFTER INSERT ON main.t BEGIN SELECT 1; END",
            ] { for try await _ in connection.execute(sql) {} }
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.map(\.id) == [id("r", on: "t")])
            #expect(listing.gaps == [.outsideScope(["archive", "temp"])])
        }
    }

    @Test func aTriggerThatIsGoneIsNotInTheAnswer() async throws {
        try await withDatabase([
            "CREATE TABLE t (a INT)", "CREATE TABLE u (a INT)", "CREATE TRIGGER moved AFTER INSERT ON t BEGIN SELECT 1; END",
            "CREATE TRIGGER dropped AFTER INSERT ON t BEGIN SELECT 1; END",
        ]) { connection, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            for sql in [
                "DROP TRIGGER dropped", "DROP TRIGGER moved", "CREATE TRIGGER moved AFTER INSERT ON u BEGIN SELECT 1; END",
            ] { for try await _ in connection.execute(sql) {} }
            #expect(try await reader.routineTexts(of: listing.entries.map(\.id), in: listing).isEmpty)
        }
    }

    /// `é` as one character and as two are one name in Swift and two in
    /// SQLite.
    @Test func namesThatSwiftTakesForOneKeepTheirTexts() async throws {
        let one = "CREATE TRIGGER \"\u{e9}\" AFTER INSERT ON t BEGIN SELECT 1; END"
        let two = "CREATE TRIGGER \"e\u{301}\" AFTER DELETE ON t BEGIN SELECT 2; END"
        try await withDatabase(["CREATE TABLE t (a INT)", one, two]) { _, reader in
            let listing = try await reader.routines(in: .allUserSchemas)
            #expect(listing.entries.count == 2)
            for (name, sql) in [("\u{e9}", one), ("e\u{301}", two)] {
                let texts = try await reader.routineTexts(of: [id(name, on: "t")], in: listing)
                #expect(texts.values.first?.text?.unicodeScalars.elementsEqual(sql.unicodeScalars) == true)
            }
        }
    }

    // MARK: A catalog that was written to

    /// SQLite takes a file for damaged when a trigger has lost its table
    /// (`sqlite3BeginTrigger` in
    /// https://github.com/sqlite/sqlite/blob/master/src/trigger.c), so an
    /// ordinary table stands for such a catalog.
    private func withCatalog(
        _ rows: [String], _ body: (SQLiteTriggers) async throws -> Void
    ) async throws {
        try await withDatabase(
            ["CREATE TABLE written (type TEXT, name TEXT, tbl_name TEXT, rootpage INT, sql TEXT)"]
                + rows.map { "INSERT INTO written VALUES \($0)" }
        ) { connection, _ in
            try await body(SQLiteTriggers(catalog: "written") { try await connection.queryAll($0) })
        }
    }

    @Test func aTriggerWithoutItsTableIsStillListed() async throws {
        let sql = "CREATE TRIGGER lost AFTER DELETE ON Gone BEGIN SELECT 1; END"
        try await withCatalog(["('trigger', 'lost', 'Gone', 0, '\(sql)')", "('table', 'orders', 'orders', 2, 'CREATE TABLE orders (a)')"]) { triggers in
            let entries = try await triggers.listing().entries
            #expect(entries.map(\.id) == [id("lost", on: "Gone")])
            #expect(entries.first?.gap == nil && entries.first?.facts.events == [.delete])
            let texts = try await triggers.texts(of: entries.map(\.id))
            #expect(texts == [id("lost", on: "Gone"): RoutineText(text: sql, form: .statement)])
        }
    }

    @Test(arguments: ["NULL", "''", "x'00ff'"])
    func aTextThatIsMissingHasItsReason(sql: String) async throws {
        try await withCatalog(["('trigger', 'r', 't', 0, \(sql))"]) { triggers in
            let entries = try await triggers.listing().entries
            let entry = try #require(entries.first)
            #expect(entry.gap == .notGiven && entry.textBytes == nil && entry.facts.timing == nil)
            // As the check before an undo takes such a trigger.
            #expect(entry.facts.events == TableTrigger.Event.allCases)
            #expect(try await triggers.texts(of: [entry.id]) == [entry.id: RoutineText(form: .statement, gap: .notGiven)])
        }
    }

    @Test(arguments: ["('trigger', NULL, 't', 0, 'CREATE TRIGGER')", "('trigger', 'r', NULL, 0, 'CREATE TRIGGER')"])
    func aTriggerWithoutANameIsNotLeftOutInSilence(row: String) async throws {
        try await withCatalog([row]) { triggers in
            await #expect(throws: DriverError.self) { try await triggers.listing() }
        }
    }
}
