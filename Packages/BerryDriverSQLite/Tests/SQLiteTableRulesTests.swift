import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverSQLite

@Suite("SQLite rules of a table")
struct SQLiteTableRulesTests {
    private func rules(_ schema: [String], of names: [String]) async throws -> [TableRef: TableRules] {
        let connection = try SQLiteConnection(path: ":memory:")
        for sql in schema { for try await _ in connection.execute(sql) {} }
        let introspector = try #require(connection.introspector as? any TableRulesReading)
        let rules = try await introspector.tableRules(names.map { TableRef(name: $0) })
        await connection.close()
        return rules
    }

    @Test func everyRuleOfATableIsInTheWordsOfItsStatement() async throws {
        let all = try await rules([
            "CREATE TABLE p (a, b, PRIMARY KEY (b, a))",
            """
            CREATE TABLE t (
                id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT COLLATE NOCASE, y INT CONSTRAINT positive CHECK (y > 0),
                twice INT AS (y * 2) VIRTUAL, u TEXT UNIQUE,
                CONSTRAINT pair CHECK (x <> 'a,b' OR y < 9), FOREIGN KEY (y, x) REFERENCES p (b, a) ON DELETE CASCADE
            )
            """,
            "CREATE UNIQUE INDEX by_name ON t (lower(x) DESC, y) WHERE y IS NOT NULL",
            "CREATE VIEW v AS SELECT id FROM t",
        ], of: ["t", "v", "gone"])
        #expect(all.count == 2)
        var view = TableRules(viewText: "CREATE VIEW v AS SELECT id FROM t")
        view.comment = ""
        #expect(all[TableRef(name: "v")] == view)

        let table = try #require(all[TableRef(name: "t")])
        #expect(table.unknown == nil && table.comment == "")
        #expect(table.columns.map(\.name) == ["id", "x", "twice"])
        #expect(table.columns[0].identity == "AUTOINCREMENT" && table.columns[1].collation == "NOCASE")
        #expect(table.columns[2].expression == "(y * 2)" && table.columns[2].generation == .virtual)
        #expect(table.columns.map(\.declared) == [nil, nil, "INT"])
        #expect(try !table.json().contains("declared"))
        #expect(table.constraints.map(\.kind) == [.primaryKey, .check, .unique, .check])
        #expect(table.constraints.map(\.name) == [nil, "positive", nil, "pair"])
        #expect(table.constraints[3].definition == "CHECK (x <> 'a,b' OR y < 9)")

        let index = try #require(table.indexes.first { $0.name == "by_name" })
        #expect(index.isUnique && index.filter == "y IS NOT NULL")
        #expect(index.parts == [.init("lower(x)", isExpression: true, options: "DESC"), .init("y")])

        let key = try #require(table.foreignKeys.first)
        #expect(table.foreignKeys.count == 1 && key.columns == ["y", "x"] && key.referencedColumns == ["b", "a"])
        #expect(key.onDelete == "CASCADE" && key.isEnforced == nil && key.referencedTable == "p")
    }

    /// The catalog keeps the statement as it was written, with its comments.
    @Test func anIndexThatLeavesRowsOutIsKnownAsOne() async throws {
        let all = try await rules([
            "CREATE TABLE t (x INT, done INT)", "CREATE INDEX a ON t (x) /* open */ WHERE done = 0",
            "CREATE INDEX b ON t (x) -- WHERE done = 0", "CREATE INDEX c ON t (x)",
        ], of: ["t"])
        let indexes = try #require(all[TableRef(name: "t")]?.indexes)
        #expect(indexes.map(\.name) == ["a", "b", "c"] && indexes.map(\.filter) == ["done = 0", nil, nil])
        #expect(indexes.map(\.unknown) == [nil, nil, nil])
    }

    /// `TableDetail` has no generated column.
    @Test func theTypeOfAGeneratedColumnIsTold() async throws {
        let all = try await rules(
            ["CREATE TABLE t (a INT, b VARCHAR(10) NOT NULL AS (a) STORED, c GENERATED ALWAYS AS (a) VIRTUAL NOT NULL)"], of: ["t"]
        )
        let columns = try #require(all[TableRef(name: "t")]?.columns)
        #expect(columns.map(\.name) == ["b", "c"] && columns.map(\.declared) == ["VARCHAR(10) NOT NULL", "NOT NULL"])
    }

    @Test func aKeyOfTheTableNamesItsColumns() async throws {
        let all = try await rules(["CREATE TABLE t (a INT, \"b c\" INT, PRIMARY KEY (\"b c\" DESC, a))"], of: ["t"])
        #expect(all[TableRef(name: "t")]?.constraints.first?.columns == ["b c", "a"])
    }

    /// Built again without it, the index would take the collation of the
    /// column, so only another one is a rule of the index.
    @Test func aCollationOtherThanTheColumnsIsARuleOfTheIndex() async throws {
        let all = try await rules([
            "CREATE TABLE t (a TEXT COLLATE NOCASE, b TEXT)", "CREATE UNIQUE INDEX exact ON t (a COLLATE BINARY, b)",
            "CREATE INDEX folded ON t (a, b)", "CREATE INDEX named ON t (a COLLATE NOCASE, b COLLATE BINARY)",
            "CREATE INDEX other ON t (b COLLATE NOCASE DESC, a)",
        ], of: ["t"])
        let indexes = try #require(all[TableRef(name: "t")]?.indexes)
        #expect(indexes.map(\.name) == ["exact", "folded", "named", "other"])
        #expect(indexes.map { $0.parts.map(\.options) } == [
            ["COLLATE BINARY", nil], [nil, nil], [nil, nil], ["COLLATE NOCASE DESC", nil],
        ])
    }

    /// SQLite drops the check of a column with it, and refuses the column
    /// while anything else uses it.
    @Test func theOwnCheckOfAColumnGoesWithIt() async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        for sql in [
            "CREATE TABLE t (a INT, b INT CONSTRAINT own CHECK (b > 0), c INT, d INT AS (c * 2), CHECK (a < 9))",
            "CREATE INDEX some ON t (b) WHERE c > 1",
        ] { for try await _ in connection.execute(sql) {} }
        let introspector = try #require(connection.introspector as? any TableRulesReading)
        let rules = try #require(try await introspector.tableRules([TableRef(name: "t")])[TableRef(name: "t")])
        let dependents = rules.dependents(of: ["a", "b", "c", "d"])
        let own = ColumnDependent(column: "b", kind: .constraint, name: "own", outcome: .removed, columns: ["b"], owners: ["b"])
        #expect(dependents.filter { $0.column == "b" } == [own])
        #expect(dependents.filter { $0.column == "a" }.map(\.outcome) == [nil])
        #expect(dependents.filter { $0.column == "c" }.map(\.name) == ["some", "d"])
        await connection.close()
    }

    /// `quoted` goes on without the column and gives the text `b`.
    @Test func viewsAndTriggersThatNameAColumnAreFound() async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        for sql in [
            "CREATE TABLE t (a INT, b INT, c INT)", "CREATE TABLE other (b INT)",
            "CREATE VIEW direct AS SELECT t.b FROM t -- not c", "CREATE VIEW over AS SELECT B FROM direct",
            #"CREATE VIEW quoted AS SELECT a, "b" AS x FROM t"#, #"CREATE VIEW qualified AS SELECT t."b" FROM t"#,
            "CREATE VIEW elsewhere AS SELECT b FROM other",
            // The catalog keeps the name of the table as it is written here.
            "CREATE TRIGGER tr AFTER INSERT ON T BEGIN INSERT INTO other VALUES (NEW.b); END",
        ] { for try await _ in connection.execute(sql) {} }
        let introspector = try #require(connection.introspector as? any TableRulesReading)
        let table = TableRef(name: "t")
        let rules = try await introspector.rulesWithoutKeys(of: [table])[table]
        let found = try #require(try await introspector.columnDependents(of: table, columns: ["a", "b", "c"], rules: rules))
        #expect(found.map { "\($0.column): \($0.name)" } == [
            "b: view direct", "b: view over", "b: view qualified", "a: view quoted", "b: view quoted", "b: trigger tr",
        ])
        #expect(found.filter { $0.outcome == .broken }.map(\.name) == ["view quoted"])
        #expect(found.allSatisfy { !$0.isCertain })
        #expect(found.compactMap(\.routine) == [RoutineID(kind: .trigger, name: "tr", table: table)])
        let reading = try #require(connection.introspector as? any RoutineReading)
        let listed = try await reading.routines(in: .allUserSchemas)
        #expect(listed.entries.map(\.id) == found.compactMap(\.routine))
        #expect(try await introspector.columnDependents(of: table, columns: ["a"], rules: nil) == nil)
        await connection.close()
    }

    struct TriggerCase: Sendable, CustomTestStringConvertible {
        /// Behind the name of the trigger.
        let text: String
        /// For column `b` of `l`. Nil when nothing is said.
        let outcome: ColumnDependent.Outcome?
        /// The statement that fires it, and whether it fails without `b`.
        var write = "INSERT INTO t VALUES (2, 2)"
        var fails = true
        /// The SQLite of macOS 15 refuses an alias in the INSERT of a trigger.
        var isRefusedByOlderVersions = false
        var testDescription: String { text }
    }

    static let triggers: [TriggerCase] = [
        .init(text: "AFTER INSERT ON t BEGIN UPDATE l SET b = 1; END", outcome: .broken),
        .init(text: #"AFTER INSERT ON t BEGIN UPDATE L SET a = max(1, 2), "B" = 1; END"#, outcome: .broken),
        .init(text: "AFTER INSERT ON t BEGIN UPDATE l SET 'b' = 1; END", outcome: .broken),
        .init(text: "AFTER INSERT ON t BEGIN UPDATE OR IGNORE l SET (c, b) = (1, 2); END", outcome: .broken),
        .init(text: "AFTER INSERT ON t BEGIN UPDATE l SET c = 1 IS DISTINCT FROM 2, b = 1; END", outcome: .broken),
        // `NEW.b` is a column of `t`.
        .init(text: "AFTER INSERT ON t BEGIN UPDATE l SET b = NEW.b WHERE a = NEW.x; END", outcome: .broken),
        .init(text: "AFTER INSERT ON t BEGIN INSERT INTO l (b) VALUES (1); END", outcome: .broken),
        .init(
            text: "AFTER INSERT ON t BEGIN REPLACE INTO l AS q (a, b) VALUES (1, 1); END", outcome: .broken,
            isRefusedByOlderVersions: true),
        .init(text: "AFTER INSERT ON t BEGIN INSERT INTO l (a) VALUES (1) ON CONFLICT (a) DO UPDATE SET b = 5; END", outcome: .broken),
        .init(text: "AFTER INSERT ON t BEGIN INSERT INTO l VALUES (7, 1, 1); END", outcome: .broken),
        .init(text: "AFTER INSERT ON l BEGIN UPDATE l SET b = 1; END", outcome: .broken, write: "INSERT INTO l (a) VALUES (9)"),
        // It never fires again.
        .init(text: "AFTER UPDATE OF b ON l BEGIN SELECT 1; END", outcome: .broken, write: "UPDATE l SET c = 2", fails: false),
        .init(text: "AFTER INSERT ON l BEGIN UPDATE t SET b = 1; END", outcome: nil, write: "INSERT INTO l (a) VALUES (9)", fails: false),
        .init(text: "AFTER INSERT ON l BEGIN INSERT INTO t (b) VALUES (NEW.b); END", outcome: .refused),
        .init(text: "AFTER INSERT ON t BEGIN UPDATE l SET c = b; END", outcome: .refused),
        .init(text: "AFTER INSERT ON t BEGIN DELETE FROM l WHERE b = 1; END", outcome: .refused),
        // Each statement has a table and columns of its own.
        .init(
            text: "AFTER INSERT ON t BEGIN UPDATE t SET x = (SELECT 1), b = 2; INSERT INTO l (a) VALUES (3); UPDATE l SET c = 1, b = 1; END",
            outcome: .broken),
    ]

    /// SQLite itself says what becomes of the trigger, so what is announced
    /// is compared with what happens.
    @Test(arguments: triggers)
    func aTriggerThatOnlyWritesTheColumnIsNamed(_ trigger: TriggerCase) async throws {
        let connection = try SQLiteConnection(path: ":memory:")
        func run(_ sql: String) async throws { for try await _ in connection.execute(sql) {} }
        for sql in [
            "PRAGMA legacy_alter_table = OFF", "CREATE TABLE l (a INTEGER PRIMARY KEY, b, c)", "CREATE TABLE t (x, b)",
            "INSERT INTO l VALUES (1, 2, 3)",
        ] { try await run(sql) }
        do {
            try await run("CREATE TRIGGER g \(trigger.text)")
        } catch where trigger.isRefusedByOlderVersions {
            await connection.close()
            return
        }
        let introspector = try #require(connection.introspector as? any TableRulesReading)
        let table = TableRef(name: "l")
        let rules = try await introspector.rulesWithoutKeys(of: [table])[table]
        let found = try #require(try await introspector.columnDependents(of: table, columns: ["b"], rules: rules))
        let expected: [ColumnDependent.Outcome?] = trigger.outcome == nil ? [] : [trigger.outcome]
        #expect(found.map(\.outcome) == expected)
        let place = trigger.text.contains(" ON t ") ? "trigger g on t" : "trigger g"
        #expect(found.allSatisfy { $0.name == place && !$0.isCertain })

        let removal = "ALTER TABLE l DROP COLUMN b"
        if trigger.outcome == .refused {
            await #expect(throws: (any Error).self) { try await run(removal) }
        } else {
            try await run(removal)
            if trigger.fails {
                await #expect(throws: (any Error).self) { try await run(trigger.write) }
            } else {
                try await run(trigger.write)
            }
        }
        await connection.close()
    }

    @Test func aTableOfAModuleHasNoRulesOfItsOwn() async throws {
        let all = try await rules(["CREATE VIRTUAL TABLE f USING fts5(a, b)"], of: ["f"])
        var expected = TableRules()
        expected.options = ["USING fts5(a, b)"]
        expected.comment = ""
        #expect(all[TableRef(name: "f")] == expected)
    }

    @Test func whatATableIsDeclaredWithIsRead() async throws {
        let all = try await rules([
            "CREATE TABLE plain (strict INT, b TEXT DEFAULT ') STRICT')", "CREATE TABLE s (a INT) strict",
            "CREATE TABLE w (a INT, PRIMARY KEY (a)) WITHOUT  ROWID, STRICT -- as a list",
        ], of: ["plain", "s", "w"])
        #expect(all[TableRef(name: "plain")]?.options == nil && all[TableRef(name: "plain")]?.unknown == nil)
        #expect(all[TableRef(name: "s")]?.options == ["STRICT"])
        #expect(all[TableRef(name: "w")]?.options == ["STRICT", "WITHOUT ROWID"])
    }

    /// What is stored now has to be read by later versions.
    @Test func theStoredFormReadsBack() throws {
        var column = TableRules.Column(name: "a")
        column.onUpdate = "CURRENT_TIMESTAMP"
        column.unknown = ["expression"]
        let rules = TableRules(
            columns: [column], constraints: [.init(name: "c", kind: .check, definition: "a > 0")],
            indexes: [.init(name: "i", method: "btree", isUnique: false, parts: [.init("a", options: "DESC")])]
        )
        let json = try rules.json()
        #expect(json == #"{"columns":[{"name":"a","on_update":"CURRENT_TIMESTAMP","unknown":["expression"]}],"#
            + #""constraints":[{"definition":"a > 0","kind":"check","name":"c"}],"foreign_keys":[],"#
            + #""indexes":[{"method":"btree","name":"i","parts":[{"options":"DESC","text":"a"}],"unique":false}]}"#)
        #expect(TableRules(json: json) == rules)
        #expect(TableRules(json: "{}") == nil)
    }
}
