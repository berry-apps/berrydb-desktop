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

    @Test func aTableOfAModuleHasNoRulesOfItsOwn() async throws {
        let all = try await rules(["CREATE VIRTUAL TABLE f USING fts5(a, b)"], of: ["f"])
        var expected = TableRules()
        expected.options = ["USING fts5(a, b)"]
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
