import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Pure `SQLDialect` string generation. Unlike `SQLServerConformanceTests`,
/// these tests touch no server, so they run without `BERRYDB_TEST_SQLSERVER`.
@Suite("SQL Server dialect (no live server needed)")
struct SQLServerDialectTests {
    /// A plain `BEGIN` starts a T-SQL `BEGIN...END` block, so the dialect
    /// spells out `BEGIN TRANSACTION`. The app reads the dialect through
    /// `any SQLDialect`, so the override must be the protocol requirement's
    /// implementation, not a method only the concrete type sees.
    @Test func opensATransactionWithBeginTransaction() {
        #expect(SQLServerDialect().beginTransactionSQL() == "BEGIN TRANSACTION")
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(dialect.beginTransactionSQL() == "BEGIN TRANSACTION")
    }

    /// A `]` followed by a combining mark is one `Character`, which does not
    /// equal `]`; the bracket is still doubled, so the name cannot close the
    /// identifier early. Compared as UTF-8 bytes, since `String` equality
    /// treats canonically equivalent spellings as equal.
    @Test func closingBracketBeforeACombiningMarkIsDoubled() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(Array(dialect.quoteIdentifier("a]\u{0301}b").utf8)
            == Array("[a]]\u{0301}b]".utf8))
        #expect(dialect.quoteIdentifier("a]b") == "[a]]b]")
        #expect(dialect.quoteIdentifier("[x]") == "[[x]]]")
    }

    /// `datetime` holds at most three fraction digits, and a literal with
    /// more fails to convert
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql),
    /// so SQL Server keeps three where the other dialects write six. The
    /// fraction is rounded to the millisecond, which is where `datetime`
    /// rounds to its own ticks of .000, .003 and .007 seconds.
    @Test func datetimeLiteralKeepsThreeFractionDigits() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14 22:13:20.123'")
        let tick = Date(timeIntervalSince1970: 1_700_000_000 + 2.0 / 300.0)
        #expect(dialect.literal(.timestamp(tick, hasTimezone: false)) == "'2023-11-14 22:13:20.007'")
    }

    /// Passwords keep the form `stringLiteral` writes: `N'…'` outside ASCII.
    @Test func plainQuotedStringMatchesTheStringLiteral() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(dialect.plainQuotedString("it's") == "'it''s'")
        #expect(dialect.plainQuotedString("Mật") == "N'Mật'")
    }
}
