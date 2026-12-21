import BerryDriverKit
import Testing

@testable import BerryDriverPostgres

/// Pure `SQLDialect` string generation — unlike `PostgresConformanceTests`,
/// these don't touch a real server, so they always run regardless of
/// `BERRYDB_TEST_POSTGRES`.
@Suite("Postgres dialect (no live server needed)")
struct PostgresDialectTests {
    @Test func truncateUsesTheDefaultTruncateTableStatement() {
        let sql = PostgresDialect().truncateSQL(TableRef(database: "shop", name: "orders"))
        #expect(sql == "TRUNCATE TABLE \"shop\".\"orders\";")
    }

    /// `BEGIN` opens a transaction on PostgreSQL; the dialect keeps the default.
    @Test func opensATransactionWithBegin() {
        #expect(PostgresDialect().beginTransactionSQL() == "BEGIN")
    }

    /// A quote followed by a combining mark is one `Character`, which does
    /// not equal the quote; the quote is still doubled in an identifier and
    /// in a string literal, which the catalog queries build schema and
    /// object names with. Compared as UTF-8 bytes, since `String` equality
    /// treats canonically equivalent spellings as equal.
    @Test func quoteBeforeACombiningMarkIsDoubled() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        #expect(Array(dialect.quoteIdentifier("a\"\u{0301}b").utf8) == Array("\"a\"\"\u{0301}b\"".utf8))
        #expect(Array(dialect.stringLiteral("it'\u{0301}s").utf8) == Array("'it''\u{0301}s'".utf8))
        #expect(Array(dialect.quoteIdentifier("\u{0301}a").utf8) == Array("\"\u{0301}a\"".utf8))
        #expect(Array(dialect.stringLiteral("\u{0301}a").utf8) == Array("'\u{0301}a'".utf8))
        #expect(dialect.quoteIdentifier(#"a"b"#) == #""a""b""#)
        #expect(dialect.stringLiteral("it's") == "'it''s'")
    }
}
