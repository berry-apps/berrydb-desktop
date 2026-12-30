import BerryDriverKit
import Foundation
import Testing

@testable import BerryGraph

@Suite("Changes between two readings of the rules")
struct TableRuleChangeTests {
    private typealias Fact = TableRuleChange.Fact

    private func key(
        _ name: String? = "k", columns: [String] = ["tenant_id", "order_id"], table: String? = "orders", onDelete: String? = "NO ACTION"
    ) -> TableRules.ForeignKey {
        // Decoded, as the store does: the initialiser takes the driver's type.
        var json: [String: Any] = ["columns": columns, "referenced_columns": table == nil ? [] : ["tenant_id", "id"]]
        json["name"] = name
        json["referenced_database"] = "sales"
        json["referenced_table"] = table
        json["on_delete"] = onDelete
        json["on_update"] = onDelete == nil ? nil : "NO ACTION"
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let key = try? JSONDecoder().decode(TableRules.ForeignKey.self, from: data) else { fatalError("\(json)") }
        return key
    }

    private func changes(_ old: TableRules, _ new: TableRules) -> [TableRuleChange] { TableRuleChange.all(from: old, to: new) }

    @Test func aDeleteRuleIsShownBeforeAndAfter() throws {
        let relation = "(tenant_id, order_id) -> sales.orders (tenant_id, id)"
        for name in ["k", "another_name"] {
            let found = changes(TableRules(foreignKeys: [key()]), TableRules(foreignKeys: [key(name, onDelete: "CASCADE")]))
            #expect(found == [TableRuleChange(
                part: .foreignKey, kind: .changed, name: name, relation: relation,
                facts: [Fact(name: "on_delete", before: "NO ACTION", after: "CASCADE", isUnreadable: nil)]
            )])
        }
        let added = changes(TableRules(), TableRules(foreignKeys: [key()]))
        #expect(added.map(\.kind) == [.added] && added.first?.relation == relation)
        // The same key under a name the server chose anew.
        #expect(changes(TableRules(foreignKeys: [key("fk_1")]), TableRules(foreignKeys: [key("fk_2")])).isEmpty)
    }

    @Test func aCheckIsAddedRedefinedAndRemoved() {
        func check(_ text: String?, name: String? = "positive") -> TableRules {
            TableRules(constraints: [.init(name: name, kind: .check, definition: text)])
        }
        #expect(changes(TableRules(), check("total > 0")).map(\.kind) == [.added])
        #expect(changes(check("total > 0"), TableRules()).map(\.kind) == [.removed])
        let redefined = changes(check("total > 0"), check("total >= 0"))
        #expect(redefined.map(\.kind) == [.changed])
        #expect(redefined.first?.facts == [Fact(name: "definition", before: "total > 0", after: "total >= 0", isUnreadable: nil)])
        // Without a name there is nothing that says it is the same check.
        #expect(Set(changes(check("total > 0", name: nil), check("total >= 0", name: nil)).map(\.kind)) == [.added, .removed])
    }

    @Test func theQueryOfAViewIsComparedWithoutItsSpacing() {
        func view(_ text: String?) -> TableRules { TableRules(viewText: text, unknown: text == nil ? ["view_text"] : nil) }
        let old = view("SELECT id, 'a  b' AS t FROM orders")
        #expect(changes(old, view("select id, 'a  b' AS t FROM orders")).count == 1)
        #expect(changes(old, view("SELECT  id,\n  'a  b' AS t\nFROM orders ")).isEmpty)
        #expect(changes(old, view("SELECT id, 'a b' AS t FROM orders")).count == 1)
        let filtered = "SELECT id, 'a  b' AS t FROM orders WHERE NOT cancelled"
        let found = changes(old, view(filtered))
        #expect(found.first?.part == .viewQuery && found.first?.facts.first?.after == filtered)
        // Losing or getting the right to read it is no change of the view.
        #expect(changes(old, view(nil)).isEmpty && changes(view(nil), old).isEmpty)
    }

    /// The spaces in a string count, and those between two words do not. The
    /// engine decides where a string ends. On SQL Server brackets hold a name,
    /// whose spaces count as well.
    @Test func theQueryOfAViewIsReadAsItsEngineWritesIt() {
        func isSame(_ one: String, _ other: String, _ engine: SchemaSnapshot.Engine) -> Bool {
            TableRuleChange.all(from: TableRules(viewText: one), to: TableRules(viewText: other), on: engine).isEmpty
        }
        #expect(!isSame("SELECT ARRAY['a]', 'b  c'] AS x", "SELECT ARRAY['a]', 'b c'] AS x", .postgres))
        #expect(isSame("SELECT ARRAY['a]', 'b  c'] AS x", "SELECT ARRAY['a]',\n  'b  c'] AS x", .postgres))
        #expect(!isSame(#"select 'it\'s' AS `a`,'b  c' AS `b`"#, #"select 'it\'s' AS `a`,'b c' AS `b`"#, .mysql))
        #expect(!isSame("CREATE VIEW v AS SELECT [a  b] FROM t", "CREATE VIEW v AS SELECT [a b] FROM t", .sqlserver))
    }

    /// Only between a release that writes the relation in front of a column
    /// and one that does not, and only on PostgreSQL.
    @Test func theQueryThatAnUpgradedServerWritesIsNoChange() {
        func view(_ query: String, _ release: String?) -> TableRules {
            var rules = TableRules(viewText: query)
            rules.viewRelease = release
            return rules
        }
        func isSame(_ one: TableRules, _ other: TableRules, _ engine: SchemaSnapshot.Engine? = .postgres) -> Bool {
            TableRuleChange.all(from: one, to: other, on: engine).isEmpty
        }
        let (long, short) = (" SELECT t.id\n   FROM public.t;", " SELECT id\n   FROM public.t;")
        #expect(isSame(view(long, "14"), view(short, "16")) && isSame(view(short, "17"), view(long, "15")))
        #expect(!isSame(view(long, "14"), view(" SELECT code\n   FROM public.t;", "16")))
        #expect(!isSame(view(long, "14"), view(" SELECT id\n   FROM public.u;", "16")))
        for (before, after) in [("16", "17"), ("14", "15"), (nil, "16"), ("14", nil)] as [(String?, String?)] {
            #expect(!isSame(view(long, before), view(short, after)), "\(before ?? "-") \(after ?? "-")")
        }
        #expect(!isSame(view(long, "14"), view(short, "16"), .mysql) && !isSame(view(long, "14"), view(short, "16"), nil))
        // What else changed is listed alone.
        var secured = view(short, "16")
        secured.constraints = [.init(name: "positive", kind: .check, definition: "total > 0")]
        #expect(TableRuleChange.all(from: view(long, "14"), to: secured, on: .postgres).map(\.part) == [.check])
    }

    /// SQL Server keeps the statement that made a view, and
    /// `CREATE OR ALTER VIEW` leaves another head than `CREATE VIEW`.
    @Test func howAViewWasMadeIsNoChangeOfIt() {
        func isSame(_ one: String, _ other: String) -> Bool { changes(TableRules(viewText: one), TableRules(viewText: other)).isEmpty }
        let plain = "CREATE VIEW dbo.big AS SELECT id FROM dbo.orders"
        for head in ["CREATE   VIEW [dbo].[big]", "create view big", "CREATE OR ALTER VIEW \"dbo\".\"big\"", "ALTER VIEW dbo . big"] {
            #expect(isSame(plain, "\(head) AS SELECT id FROM dbo.orders"), "\(head)")
            #expect(!isSame(plain, "\(head) WITH SCHEMABINDING AS SELECT id FROM dbo.orders"), "\(head)")
            #expect(!isSame(plain, "\(head) AS SELECT id FROM [dbo].orders"), "\(head)")
        }
        #expect(isSame("-- a\nCREATE VIEW v AS SELECT 1 AS a", "-- a\nCREATE  VIEW [v] AS SELECT 1 AS a"))
        #expect(!isSame("-- a\nCREATE VIEW v AS SELECT 1 AS a", "CREATE VIEW v AS SELECT 1 AS a"))
        // A query is no such statement, whatever its words are.
        #expect(!isSame("SELECT id FROM view_a", "SELECT id FROM view_b"))
    }

    @Test func whatIsNotReadableIsNamedBesideARealChangeAndNeverRemoved() {
        var hidden = TableRules.Constraint(name: "positive", kind: .check)
        hidden.unknown = ["definition"]
        let known = TableRules.Constraint(name: "positive", kind: .check, definition: "total > 0")
        #expect(changes(TableRules(constraints: [known]), TableRules(constraints: [hidden])).isEmpty)
        #expect(changes(TableRules(constraints: [hidden]), TableRules(constraints: [known])).isEmpty)
        let found = changes(
            TableRules(constraints: [known]), TableRules(constraints: [hidden, .init(name: "u", kind: .unique, columns: ["a"])])
        )
        #expect(found.map(\.kind) == [.changed, .added])
        #expect(found.first?.facts == [Fact(name: "definition", before: "total > 0", after: nil, isUnreadable: true)])
        #expect(changes(TableRules(foreignKeys: [key()]), TableRules(foreignKeys: [key(table: nil, onDelete: nil)])).isEmpty)
        // The text of a SQLite table that is not understood.
        let unread = TableRules(unknown: ["columns", "constraints"])
        #expect(changes(TableRules(constraints: [known]), unread).isEmpty && changes(unread, TableRules(constraints: [known])).isEmpty)
    }

    /// MariaDB tells an account with rights on the table alone of the keys and
    /// not of the checks.
    @Test func aKeyIsComparedWhereOnlyTheChecksAreUnknown() {
        let check = TableRules.Constraint(name: "positive", kind: .check, definition: "total > 0")
        func key(_ columns: String...) -> TableRules.Constraint { .init(name: "PRIMARY", kind: .primaryKey, columns: columns) }
        let all = TableRules(constraints: [key("a"), check])
        let partly = TableRules(constraints: [key("a")], unknown: ["checks"])
        #expect(changes(all, partly).isEmpty && changes(partly, all).isEmpty)
        for old in [all, partly] {
            let found = changes(old, TableRules(constraints: [key("a", "b")], unknown: ["checks"]))
            #expect(found.map(\.part) == [.primaryKey] && found.map(\.kind) == [.changed])
        }
        // As an earlier version of the app stored the same table.
        let stored = TableRules(constraints: [key("a")], unknown: ["constraints"])
        #expect(changes(stored, partly).isEmpty && changes(stored, all).isEmpty)
        #expect(all.hasEveryCheck && !partly.hasEveryCheck && !stored.hasEveryCheck)
    }

    /// What was left out of one reading is no change of the table.
    @Test func hiddenIndexesAndKeysAreNotCompared() {
        let index = TableRules.Index(name: "i", method: "BTREE", isUnique: false, parts: [.init("a")])
        let all = TableRules(indexes: [index], foreignKeys: [key()])
        #expect(changes(all, TableRules(unknown: ["indexes", "foreign_keys"])).isEmpty)
        #expect(changes(TableRules(unknown: ["foreign_keys"]), all).map(\.part) == [.index])
        #expect(changes(TableRules(unknown: ["indexes"]), all).map(\.part) == [.foreignKey])
    }

    @Test func partsOfIndexesAndColumnsThatChangeTheirMeaning() {
        func index(_ change: (inout TableRules.Index) -> Void) -> TableRules {
            var index = TableRules.Index(name: "i", method: "btree", isUnique: true, parts: [.init("email")])
            change(&index)
            return TableRules(indexes: [index])
        }
        func column(_ change: (inout TableRules.Column) -> Void) -> TableRules {
            var column = TableRules.Column(name: "total")
            change(&column)
            return TableRules(columns: column.isPlain ? [] : [column])
        }
        func names(_ old: TableRules, _ new: TableRules) -> [String] { changes(old, new).flatMap(\.facts).map(\.name) }
        #expect(names(index { _ in }, index { $0.filter = "deleted_at IS NULL" }) == ["filter"])
        #expect(names(index { _ in }, index { $0.parts = [.init("lower(email)", isExpression: true)] }) == ["columns"])
        #expect(names(index { _ in }, index { $0.properties = ["NULLS NOT DISTINCT"] }) == ["properties"])
        // A type that one reading does not tell was read by an earlier
        // version of the app, or the definition has another one.
        #expect(names(column { $0.exactType = "varchar(20)" }, column { $0.exactType = "varchar(40)" }) == ["exact_type"])
        #expect(names(column { _ in }, column { $0.exactType = "varchar(20)" }).isEmpty)
        #expect(names(column { $0.exactType = "varchar(20)" }, column { _ in }).isEmpty)
        // An index that is being built, or a comment.
        #expect(names(index { _ in }, index { $0.isValid = false }).isEmpty)
        // Two databases are asked for it.
        let unused = TableRuleChange.all(from: index { _ in }, to: index { $0.isValid = false }, validity: true)
        #expect(unused.flatMap(\.facts) == [.init(name: "valid", before: "true", after: "false", isUnreadable: nil)])
        #expect(TableRuleChange.all(from: index { _ in }, to: index { $0.isValid = true }, validity: true).isEmpty)
        let added = TableRuleChange.all(from: TableRules(), to: index { _ in }, validity: true)
        #expect(added.first?.facts.contains { $0.name == "valid" } == false)
        // Rules stored before there were options have none.
        var strict = TableRules()
        strict.options = ["STRICT"]
        #expect(changes(TableRules(), strict).isEmpty)
        let declared = TableRuleChange.all(from: TableRules(), to: strict, options: true)
        #expect(declared.map(\.part) == [.table])
        #expect(declared.flatMap(\.facts) == [.init(name: "options", before: nil, after: "STRICT", isUnreadable: nil)])
        #expect(names(column { _ in }, column { $0.comment = "gross" }).isEmpty)
        #expect(names(column { _ in }, column { $0.collation = "nocase" }) == ["collation"])
        #expect(names(column { $0.identity = "IDENTITY(1,1)" }, column { _ in }) == ["identity"])
        let generated = column { $0.generation = .stored; $0.expression = "price * count" }
        #expect(names(column { _ in }, generated) == ["generation", "expression"])
        #expect(names(generated, generated).isEmpty)
    }

    @Test func tableCommentIsAChangeOfTheTable() {
        func rules(_ comment: String?, unknown: [String]? = nil) -> TableRules {
            var rules = TableRules()
            (rules.comment, rules.unknown) = (comment, unknown)
            return rules
        }
        func compared(_ old: TableRules, _ new: TableRules) -> [TableRuleChange] { TableRuleChange.all(from: old, to: new, comments: true) }
        func fact(_ before: String?, _ after: String?) -> TableRuleChange.Fact {
            .init(name: "comment", before: before, after: after, isUnreadable: nil)
        }
        let changed = compared(rules("A"), rules("B"))
        #expect(changed.map(\.part) == [.table] && changed.map(\.kind) == [.changed] && changed.flatMap(\.facts) == [fact("A", "B")])
        // An empty one is none.
        #expect(compared(rules(""), rules("B")).flatMap(\.facts) == [fact(nil, "B")])
        #expect(compared(rules("A"), rules("")).flatMap(\.facts) == [fact("A", nil)])
        #expect(compared(rules("A"), rules("A")).isEmpty)
        // Not told by one side: stored by an earlier version of the app, or not
        // given by the server.
        #expect(compared(rules(nil), rules("A")).isEmpty && compared(rules("A"), rules(nil)).isEmpty)
        #expect(!compared(rules("A"), rules(nil, unknown: ["comment"])).flatMap(\.facts).contains { $0.isUnreadable != true })
        // The history does not ask for it.
        #expect(changes(rules("A"), rules("B")).isEmpty)
        // One row for what differs of the table itself.
        var strict = rules("B")
        strict.options = ["STRICT"]
        let both = TableRuleChange.all(from: rules("A"), to: strict, comments: true, options: true)
        #expect(both.count == 1 && both.first?.facts.map(\.name) == ["options", "comment"])
    }

    /// The columns of an index are names, unless one of its parts is an
    /// expression.
    @Test func theColumnsOfAnIndexAreGivenWithoutItsExpressions() {
        func index(_ parts: [TableRules.Index.Part]) -> TableRules {
            TableRules(indexes: [TableRules.Index(name: "i", method: "btree", isUnique: false, parts: parts)])
        }
        func columns(_ old: TableRules, _ new: TableRules) -> [String?] {
            let facts = changes(old, new).map(\.withoutTexts).flatMap(\.facts).filter { $0.name == "columns" }
            return facts.flatMap { [$0.before, $0.after] }
        }
        let plain = index([.init("email")]), longer = index([.init("email"), .init("name")])
        let onExpression = index([.init("left(email, 3)", isExpression: true)])
        #expect(columns(plain, longer) == ["email", "email, name"])
        #expect(columns(plain, onExpression) == [nil, nil])
        #expect(columns(onExpression, plain) == [nil, nil])
        #expect(columns(TableRules(), onExpression) == [nil, nil])
        #expect(columns(onExpression, TableRules()) == [nil, nil])
    }

    /// As in `TableRules.withoutTexts`.
    @Test func aChangeGivesWhatTheRulesGive() {
        func unique(_ definition: String, _ kind: TableRules.Constraint.Kind = .unique) -> TableRules {
            TableRules(constraints: [.init(name: "u", kind: kind, columns: ["a"], definition: definition)])
        }
        func index(_ properties: [String]) -> TableRules {
            var index = TableRules.Index(name: "i", method: "btree", isUnique: false, parts: [.init("a")])
            index.properties = properties
            return TableRules(indexes: [index])
        }
        func given(_ old: TableRules, _ new: TableRules) -> [String?] {
            let facts = changes(old, new).map(\.withoutTexts).flatMap(\.facts)
            return facts.flatMap { [$0.before, $0.after] }
        }
        #expect(given(unique("UNIQUE (a)"), unique("UNIQUE (a) DEFERRABLE")) == ["UNIQUE (a)", "UNIQUE (a) DEFERRABLE"])
        #expect(given(unique("UNIQUE (a)"), unique("UNIQUE (a) -- why")) == [nil, nil])
        #expect(given(unique("a > 1", .check), unique("a > 2", .check)) == [nil, nil])
        #expect(given(index(["INVISIBLE"]), index(["IGNORED"])) == ["INVISIBLE", "IGNORED"])
        #expect(given(index(["INVISIBLE"]), index(["COMMENT 'why'"])) == [nil, nil])
    }
}
