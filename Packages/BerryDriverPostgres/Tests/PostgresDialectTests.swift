import BerryDriverKit
import Foundation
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

    /// With `standard_conforming_strings` on, the default since PostgreSQL
    /// 9.1, a backslash in `'…'` is an ordinary character
    /// (https://www.postgresql.org/docs/current/runtime-config-compatible.html#GUC-STANDARD-CONFORMING-STRINGS),
    /// so only the quote is doubled, in a value and in a password.
    @Test func stringLiteralDoublesQuotesOnly() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        #expect(dialect.stringLiteral(#"C:\new\it's"#) == #"'C:\new\it''s'"#)
        #expect(dialect.plainQuotedString(#"a\'b"#) == #"'a\''b'"#)
        #expect(dialect.createUserSQL(username: "app", password: #"p\w'd"#, host: nil)
            == #"CREATE ROLE "app" WITH LOGIN PASSWORD 'p\w''d'"#)
        #expect(dialect.alterUserPasswordSQL(username: "app", password: #"p\w'd"#, host: nil)
            == #"ALTER ROLE "app" WITH PASSWORD 'p\w''d'"#)
    }

    /// A `timestamptz` literal without an offset is read in the session's
    /// `TimeZone` (https://www.postgresql.org/docs/current/datatype-datetime.html),
    /// so a value decoded as an instant is written with `+00:00`.
    @Test func timestamptzLiteralCarriesUTCOffset() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == "'2023-11-14 22:13:20.123456+00:00'")
    }

    /// A `timestamp` without time zone is decoded as its wall-clock time in
    /// UTC and written back as that wall-clock time, with no offset.
    @Test func plainTimestampLiteralHasNoOffset() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14 22:13:20.123456'")
    }

    @Test func dateLiteralIsISODate() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        #expect(dialect.literal(.date(DateComponents(year: 2024, month: 2, day: 29))) == "'2024-02-29'")
    }
}
