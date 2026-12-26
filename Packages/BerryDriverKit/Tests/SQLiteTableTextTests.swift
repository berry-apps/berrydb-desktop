import Testing

@testable import BerryDriverKit

/// The CREATE TABLE statement of a SQLite table with single parts changed.
@Suite("Text of a SQLite table")
struct SQLiteTableTextTests {
    private static let orders = """
        CREATE TABLE "orders" (
          id INTEGER PRIMARY KEY AUTOINCREMENT, -- the number, never reused
          [code] VARCHAR(20) COLLATE NOCASE NOT NULL ON CONFLICT ABORT DEFAULT 'a,)',
          price REAL CONSTRAINT positive CHECK (price > 0 AND price <> 1),
          twice GENERATED ALWAYS AS (price * 2) STORED,
          customer INT REFERENCES customers ON DELETE SET NULL,
          shop INT DEFAULT NULL,
          CONSTRAINT shop_key FOREIGN KEY (shop, code) REFERENCES "shops" (id, "code") ON UPDATE CASCADE DEFERRABLE INITIALLY DEFERRED
        )
        """

    private func text(_ sql: String = SQLiteTableTextTests.orders) throws -> SQLiteTableText { try #require(SQLiteTableText(sql)) }

    @Test func itsPartsAreRead() throws {
        let read = try text()
        #expect(read.columnNames == ["id", "code", "price", "twice", "customer", "shop"])
        #expect(read.columnNames.map { read.typeName(of: $0) } == ["INTEGER", "VARCHAR(20)", "REAL", "", "INT", "INT"])
        #expect(read.primaryKey?.columns == ["id"] && read.primaryKey?.isAutoincrement == true)
        #expect(read.numberingColumn == "id" && read.rowidName == "rowid" && !read.isStrict)
        #expect(read.foreignKeys.map(\.table) == ["customers", "shops"])
        #expect(read.foreignKeys.map(\.parentColumns) == [nil, ["id", "code"]])
        #expect(read.foreignKeys.map(\.extras) == [nil, "DEFERRABLE INITIALLY DEFERRED"])
        #expect(read.foreignKeys.last?.name == "shop_key" && read.foreignKeys.last?.columns == ["shop", "code"])
    }

    @Test func whatIsNotChangedStaysAsItWasTyped() throws {
        #expect(try text().sql() == Self.orders)
        #expect(try text().sql(named: "new \"one\"") == Self.orders.replacing("\"orders\"", with: "\"new \"\"one\"\"\"", maxReplacements: 1))
        var changed = try text()
        changed.setType("TEXT", of: "code")
        changed.setNullable(true, of: "code")
        changed.setDefault("'b'", of: "code")
        let expected = Self.orders.replacing(
            "[code] VARCHAR(20) COLLATE NOCASE NOT NULL ON CONFLICT ABORT DEFAULT 'a,)'", with: "[code] TEXT DEFAULT 'b' COLLATE NOCASE"
        )
        #expect(changed.sql() == expected)
    }

    @Test func aColumnWithoutATypeGetsOne() throws {
        var changed = try text("CREATE TABLE t (a, b)")
        changed.setType("INTEGER", of: "a")
        changed.setNullable(false, of: "b")
        #expect(changed.sql() == "CREATE TABLE t (a INTEGER, b NOT NULL)")
    }

    @Test func keysAreTakenOutAndAdded() throws {
        var changed = try text("CREATE TABLE t (a INT PRIMARY KEY, b INT REFERENCES p (id) -- of p\n)")
        changed.removePrimaryKey()
        changed.addPrimaryKey(["b"], name: nil)
        let key = try #require(changed.foreignKeys.first)
        changed.remove(key)
        #expect(changed.foreignKeys.isEmpty)
        #expect(changed.primaryKey?.columns == ["b"])
        let sql = try #require(changed.sql())
        #expect(sql.contains("a INT,") && sql.contains("PRIMARY KEY (\"b\")") && sql.contains("-- of p\n"))
        #expect(SQLiteTableText(sql)?.columnNames == ["a", "b"])
    }

    /// Only these make the column the number of the row
    /// (https://www.sqlite.org/lang_createtable.html#rowid).
    @Test(arguments: [
        ("CREATE TABLE t (a INTEGER PRIMARY KEY)", "a"), ("CREATE TABLE t (a INTEGER, PRIMARY KEY (a DESC))", "a"),
        ("CREATE TABLE t (a INTEGER PRIMARY KEY DESC)", nil), ("CREATE TABLE t (a INT PRIMARY KEY)", nil),
        ("CREATE TABLE t (a INTEGER PRIMARY KEY) WITHOUT ROWID", nil), ("CREATE TABLE t (a INTEGER, b INT, PRIMARY KEY (a, b))", nil),
    ] as [(String, String?)])
    func theNumberOfTheRow(sql: String, column: String?) throws {
        #expect(try text(sql).numberingColumn == column)
    }

    /// A part that was not understood could be lost with the table.
    @Test(arguments: [
        "CREATE VIRTUAL TABLE t USING fts5(a)", "CREATE TABLE t (a INT) SOMETHING NEW", "CREATE TABLE t (a INT",
        "CREATE TABLE t (a INT, CHECK (a > 0) UNIQUE (a))", "CREATE TABLE t (a INT PRIMARY KEY, b INT PRIMARY KEY)", "",
    ])
    func whatIsNotReadGivesNothing(sql: String) {
        #expect(SQLiteTableText(sql) == nil)
    }

    @Test func aTypeOrADefaultIsNothingElse() {
        for type in ["TEXT", "VARCHAR(20)", "decimal(10, 2)", "UNSIGNED BIG INT"] { #expect(SQLiteTableText.isType(type), "\(type)") }
        for type in ["", "TEXT NOT NULL", "TEXT, b INT", "INT) STRICT; --", "INT(", "INT CHECK (1)"] {
            #expect(!SQLiteTableText.isType(type), "\(type)")
        }
        #expect(SQLiteTableText.defaultText("-1.5") == "-1.5" && SQLiteTableText.defaultText("'it''s'") == "'it''s'")
        #expect(SQLiteTableText.defaultText("a || b") == "(a || b)" && SQLiteTableText.defaultText("(a) + (b)") == "((a) + (b))")
        #expect(SQLiteTableText.defaultText("(a + b)") == "(a + b)" && SQLiteTableText.defaultText("CURRENT_TIMESTAMP") == "CURRENT_TIMESTAMP")
        for value in ["1); DROP TABLE t", "'open", "1 -- x", "1; 2", ""] { #expect(SQLiteTableText.defaultText(value) == nil, "\(value)") }
    }

    @Test func theNullRuleCameWith353() {
        for version in ["3.53.0", "3.54.0", "4.0"] { #expect(SQLiteTableSourceReader.changesNullRule(version), "\(version)") }
        for version in ["3.52.9", "3.43.2", ""] { #expect(!SQLiteTableSourceReader.changesNullRule(version), "\(version)") }
    }
}
