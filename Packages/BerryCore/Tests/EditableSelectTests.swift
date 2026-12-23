import Testing

@testable import BerryCore

/// Single-table SELECT detection for editable query results (D4a).
@Suite("EditableSelect (D4a)")
struct EditableSelectTests {
    @Test func plainSingleTableSelectsAreEditable() {
        #expect(EditableSelect.editableTable(for: "SELECT * FROM users") == "users")
        #expect(EditableSelect.editableTable(for: "select id, name from Accounts") == "Accounts")
        #expect(EditableSelect.editableTable(for: "SELECT * FROM users WHERE id > 3 ORDER BY id") == "users")
        #expect(EditableSelect.editableTable(for: "SELECT * FROM users u WHERE u.active") == "users")
        #expect(EditableSelect.editableTable(for: "SELECT * FROM public.orders LIMIT 100") == "public.orders")
        #expect(EditableSelect.editableTable(for: "SELECT * FROM \"Users\";") == "Users")
    }

    @Test func complexQueriesAreNotEditable() {
        #expect(EditableSelect.editableTable(for: "SELECT * FROM a JOIN b ON a.id = b.a_id") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT count(*) FROM users") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT DISTINCT city FROM users") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT * FROM a, b") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT * FROM (SELECT * FROM users) t") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT city, count(*) FROM users GROUP BY city") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT * FROM a UNION SELECT * FROM b") == nil)
        #expect(EditableSelect.editableTable(for: "UPDATE users SET x = 1") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT * FROM a; SELECT * FROM b") == nil)
    }

    /// Saving can read the statement again, so one that does more than read
    /// is not offered for editing. A function call is refused whatever its
    /// name: nothing in the text says that a user-defined one only reads.
    @Test(arguments: [
        "SELECT * FROM t WHERE id = nextval('s')",
        "SELECT * FROM t WHERE id = my_function(1)",
        "SELECT * FROM t WHERE id = app.my_function (1)",
        "SELECT * FROM t WHERE id = \"my function\"(1)",
        "SELECT * FROM t ORDER BY my_function(id)",
        "SELECT * FROM t WHERE id IN (SELECT my_function(id) FROM u)",
        "SELECT * FROM t WHERE id = NEXT VALUE FOR s",
        "SELECT * FROM t WHERE id = next('s')",
        "SELECT * FROM t WHERE id > 1 AND first(id)",
        "SELECT * FROM t WHERE id = by(1)",
        "SELECT * FROM t WHERE id = escape(1)",
        "SELECT * FROM t WHERE id = offset(1)",
    ])
    func sideEffectInWhereIsNotEditable(sql: String) {
        #expect(EditableSelect.editableTable(for: sql) == nil)
    }

    @Test(arguments: [
        "SELECT * FROM t FOR UPDATE",
        "SELECT * FROM t WHERE id = 1 FOR NO KEY UPDATE",
        "SELECT * FROM t FOR SHARE",
        "SELECT * FROM t FOR KEY SHARE",
        "SELECT * FROM t LOCK IN SHARE MODE",
        "SELECT * FROM t WITH (UPDLOCK) WHERE id = 1",
    ])
    func forUpdateIsNotEditable(sql: String) {
        #expect(EditableSelect.editableTable(for: sql) == nil)
    }

    /// A group is not a row of the table.
    @Test func groupedRowsAreNotEditable() {
        #expect(EditableSelect.editableTable(for: "SELECT id FROM t GROUP BY id") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT id FROM t HAVING id > 1") == nil)
    }

    /// Conditions in parentheses call nothing, and a keyword or a separator
    /// inside a string or a quoted name is not one.
    @Test(arguments: [
        ("SELECT * FROM t WHERE (a = 1 OR b = 2) AND id IN (1, 2)", "t"),
        ("SELECT * FROM t WHERE NOT (a = 1) AND EXISTS (SELECT 1 FROM u)", "t"),
        ("SELECT * FROM t WHERE id IN (SELECT id FROM u) ORDER BY id DESC LIMIT 5 OFFSET 2", "t"),
        ("SELECT * FROM t WHERE note = 'a; b' AND kind = 'union (x)'", "t"),
        ("SELECT id, \"from\", \"a, b\" FROM t", "t"),
        ("SELECT t.id, t.name FROM app.t AS t WHERE t.name LIKE 'x%'", "app.t"),
        ("SELECT * FROM t -- FOR UPDATE", "t"),
        ("SELECT * FROM t WHERE id IN (SELECT id FROM u GROUP BY (id)) ORDER BY (id)", "t"),
        ("SELECT * FROM t ORDER BY id OFFSET 5 ROWS FETCH NEXT (5) ROWS ONLY", "t"),
        ("SELECT id, \"comment\" FROM t", "t"),
        ("SELECT * FROM a..t", "a..t"),
        ("SELECT * FROM \"public\".\"orders\";", "public.orders"),
    ])
    func plainReadsStayEditable(sql: String, table: String) {
        #expect(EditableSelect.editableTable(for: sql) == table)
    }

    @Test func namesAreReadAsTheEngineQuotesThem() {
        let paged = "SELECT * FROM [dbo].[my table] ORDER BY id OFFSET 0 ROWS FETCH NEXT 5 ROWS ONLY"
        #expect(EditableSelect.editableTable(for: paged, driver: .sqlserver) == "dbo.my table")
        #expect(EditableSelect.editableTable(for: "SELECT `a``b` FROM `t``1`", driver: .mysql) == "t`1")
        // A string to MySQL, so the column holds the same text in every row.
        #expect(EditableSelect.editableTable(for: "SELECT \"id\" FROM t", driver: .mysql) == nil)
        #expect(EditableSelect.editableTable(for: "SELECT \"id\" FROM t", driver: .postgres) == "t")
    }

    /// An alias is not a column of the table, so an edit could not name it.
    @Test func renamedColumnsAreNotEditable() {
        #expect(EditableSelect.editableTable(for: "SELECT id AS x FROM t") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT id x FROM t") == nil)
        #expect(EditableSelect.editableTable(for: "SELECT t.*, id FROM t") == "t")
    }

    /// DynamoDB has no function that writes and none a user defined.
    @Test func dynamoDBFunctionsOnlyRead() {
        let sql = #"SELECT * FROM "Music" WHERE begins_with("Artist", 'A')"#
        #expect(EditableSelect.editableTable(for: sql, driver: .dynamodb) == "Music")
        #expect(EditableSelect.editableTable(for: sql, driver: .postgres) == nil)
    }
}
