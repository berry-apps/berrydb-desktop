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
        #expect(all[TableRef(name: "v")] == TableRules(viewText: "CREATE VIEW v AS SELECT id FROM t"))

        let table = try #require(all[TableRef(name: "t")])
        #expect(table.unknown == nil)
        #expect(table.columns.map(\.name) == ["id", "x", "twice"])
        #expect(table.columns[0].identity == "AUTOINCREMENT" && table.columns[1].collation == "NOCASE")
        #expect(table.columns[2].expression == "(y * 2)" && table.columns[2].generation == .virtual)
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
            "CREATE TRIGGER tr AFTER INSERT ON t BEGIN INSERT INTO other VALUES (NEW.b); END",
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
        #expect(try await introspector.columnDependents(of: table, columns: ["a"], rules: nil) == nil)
        await connection.close()
    }

    @Test func aTableOfAModuleHasNoRulesOfItsOwn() async throws {
        let all = try await rules(["CREATE VIRTUAL TABLE f USING fts5(a, b)"], of: ["f"])
        #expect(all[TableRef(name: "f")] == TableRules())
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
