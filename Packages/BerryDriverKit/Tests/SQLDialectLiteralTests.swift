import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@Suite("SQLDialect literals")
struct SQLDialectLiteralTests {
    private let dialect = TestSQLDialect()

    /// Text made of digits, signs, dots and `e` that is not one number. Each
    /// would change the statement if written unquoted, or is not a number in
    /// any SQL engine (digits of other scripts, a trailing newline).
    @Test(arguments: [
        "1--", "1-1", "--1", "1e", "1e+", ".", "+", "-", "", "1..2", "1.2.3",
        "1e5e5", "e5", "1\n", " 1", "1 ", "\u{0663}", "\u{FF11}",
    ])
    func decimalWithDoubleDashIsQuoted(text: String) {
        #expect(!SQLNumericLiteral.isValid(text))
        let quoted = "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
        #expect(dialect.literal(.decimal(text)) == quoted)
    }

    @Test(arguments: [
        "0", "-1.5", "+2", "1.", ".5", "1E+10", "1e-5", "-0.001e3", "12345678901234567890.123456789",
    ])
    func decimalScientificNotationStaysRaw(text: String) {
        #expect(SQLNumericLiteral.isValid(text))
        #expect(dialect.literal(.decimal(text)) == text)
    }

    @Test func nonFiniteDoubleIsRejected() {
        #expect(dialect.literal(.double(.infinity)) == "'Infinity'")
        #expect(dialect.literal(.double(-.infinity)) == "'-Infinity'")
        #expect(dialect.literal(.double(.nan)) == "'NaN'")
        #expect(dialect.literal(.double(-.nan)) == "'NaN'")
        #expect(dialect.literal(.double(1.5)) == "1.5")
    }

    /// A quote followed by a combining mark such as U+0301 is one
    /// `Character`, which does not equal `'`, while SQLite reads the quote
    /// on its own and ends the literal there (see `SQLQuoting`). The
    /// quote is doubled all the same, so the rest of the value stays inside
    /// the literal. Compared as UTF-8 bytes, since `String` equality treats
    /// canonically equivalent spellings as equal.
    @Test(arguments: [
        ("x'\u{0301}y", "'x''\u{0301}y'"),
        ("it'\u{0301}", "'it''\u{0301}'"),
        ("'\u{0301}'", "'''\u{0301}'''"),
        ("\u{0301}", "'\u{0301}'"),
        ("\u{0301}x", "'\u{0301}x'"),
        ("it's", "'it''s'"),
        ("", "''"),
        // Multi-byte UTF-8 text is copied byte for byte.
        ("Ấn's \u{1F600}", "'Ấn''s \u{1F600}'"),
    ])
    func quoteBeforeACombiningMarkIsDoubled(_ value: (text: String, expected: String)) {
        #expect(Array(dialect.stringLiteral(value.text).utf8) == Array(value.expected.utf8))
        #expect(Array(dialect.literal(.text(value.text)).utf8) == Array(value.expected.utf8))
    }

    /// The same holds for a double quote inside a SQLite or libSQL
    /// identifier.
    @Test func sqliteIdentifierQuoteBeforeACombiningMarkIsDoubled() {
        let sqlite = SQLiteDialect()
        #expect(Array(sqlite.quoteIdentifier("a\"\u{0301}b").utf8) == Array("\"a\"\"\u{0301}b\"".utf8))
        #expect(Array(sqlite.quoteIdentifier("\u{0301}").utf8) == Array("\"\u{0301}\"".utf8))
        #expect(sqlite.quoteIdentifier(#"a"b"#) == #""a""b""#)
        #expect(sqlite.quoteIdentifier("orders") == #""orders""#)
    }

    /// Only the closing delimiter is doubled, as T-SQL brackets need, and
    /// it is found before a combining mark too.
    @Test func quotingDoublesOnlyTheClosingDelimiter() {
        #expect(Array(SQLQuoting.quoted("a]\u{0301}[b", open: "[", close: "]").utf8) == Array("[a]]\u{0301}[b]".utf8))
        #expect(SQLQuoting.quoted("", open: "'", close: "'") == "''")
        #expect(SQLQuoting.quoted("O'Brien", open: "'", close: "'") == "'O''Brien'")
    }
}
