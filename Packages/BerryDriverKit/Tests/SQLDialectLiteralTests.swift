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

    /// A timestamp keeps its microseconds: the six-digit fraction a
    /// PostgreSQL `timestamp(6)` or a MySQL `DATETIME(6)` holds, so a cell
    /// written back or a key compared in a `WHERE` clause keeps its value.
    @Test func timestampLiteralKeepsNonZeroMicroseconds() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14 22:13:20.123456'")
        #expect(dialect.timestampLiteral(date, hasTimezone: false) == "'2023-11-14 22:13:20.123456'")
        // The default writes no offset; only PostgreSQL adds one.
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == "'2023-11-14 22:13:20.123456'")
    }

    /// The fraction is rounded once, from the whole instant, so a fraction
    /// that rounds up carries into the second instead of printing seven
    /// digits, and an instant before 1970 keeps a fraction counted forward
    /// from its whole second.
    @Test(arguments: [
        (1_700_000_000.9999996, "'2023-11-14 22:13:21.000000'"),
        (1_700_000_000.0000004, "'2023-11-14 22:13:20.000000'"),
        (1_700_000_000.000001, "'2023-11-14 22:13:20.000001'"),
        (-0.25, "'1969-12-31 23:59:59.750000'"),
        (-86_400.000001, "'1969-12-30 23:59:59.999999'"),
        (0, "'1970-01-01 00:00:00.000000'"),
    ])
    func timestampFractionIsRoundedFromTheWholeInstant(_ value: (seconds: Double, expected: String)) {
        let date = Date(timeIntervalSince1970: value.seconds)
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == value.expected)
    }

    @Test func dateLiteralIsISODate() {
        #expect(dialect.literal(.date(DateComponents(year: 2024, month: 2, day: 29))) == "'2024-02-29'")
        #expect(dialect.dateLiteral(DateComponents(year: 7, month: 1, day: 2)) == "'0007-01-02'")
    }

    /// Each literal is a protocol requirement, so a dialect's own spelling
    /// is reached through `any SQLDialect`, the type ChangeSet, CSV import,
    /// the SQL export and the clipboard hold. A method only declared in an
    /// extension of the protocol would be dispatched statically to the
    /// extension's body.
    @Test func literalsDispatchThroughTheProtocol() {
        let dialect: any SQLDialect = SpelledDialect()
        #expect(dialect.literal(.int(1)) == "spelled")
        #expect(StampedDialect().literal(.timestamp(Date(timeIntervalSince1970: 0), hasTimezone: true)) == "stamp(true)")
        let stamped: any SQLDialect = StampedDialect()
        #expect(stamped.literal(.timestamp(Date(timeIntervalSince1970: 0), hasTimezone: false)) == "stamp(false)")
        #expect(stamped.literal(.date(DateComponents(year: 2024, month: 1, day: 2))) == "day(2024-1-2)")
        #expect(stamped.plainQuotedString("x") == "plain(x)")
    }

    /// A dialect with nothing to say about a column's type writes the literal
    /// it always writes, its own `literal(_:)` included.
    @Test func catalogTypeIsIgnoredByDefault() {
        let dialects: [any SQLDialect] = [SQLiteDialect(), TestSQLDialect(), SpelledDialect()]
        for dialect in dialects {
            for value: BerryValue in [.text("Ấn"), .int(1), .bool(true), .null] {
                #expect(dialect.literal(value, catalogType: "varchar") == dialect.literal(value))
                #expect(dialect.literal(value, catalogType: nil) == dialect.literal(value))
            }
        }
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

    /// SQL Server leaves out a backslash in front of a line break, and the
    /// break unless it is a carriage return alone. Compared as UTF-8 bytes,
    /// since a carriage return and a line feed are one `Character`.
    @Test(arguments: [
        ("a\\\nb", "'a\\\\\n\nb'"),
        ("a\\\r\nb", "'a\\\\\n\r\nb'"),
        ("a\\\\\\\nb", "'a\\\\\\\\\n\nb'"),
        ("a\\\nb\\\r\nc", "'a\\\\\n\nb\\\\\n\r\nc'"),
        ("\\\n\\\n", "'\\\\\n\n\\\\\n\n'"),
        ("a\\\n'b", "'a\\\\\n\n''b'"),
        ("\\'\\\nb", "'\\''\\\\\n\nb'"),
        ("a\\\rb", "'a\\\\\n\rb'"),
        ("a\\\r", "'a\\\\\n\r'"),
        ("a\\\r\r\nb", "'a\\\\\n\r\r\nb'"),
        ("a\\\r\\\nb", "'a\\\\\n\r\\\\\n\nb'"),
    ])
    func backslashBeforeALineBreakForSQLServer(text: String, written: String) {
        #expect(Array(SQLQuoting.transactSQL(text).utf8) == Array(written.utf8))
        #expect(Array(SQLQuoting.unicode(text).utf8) == Array("N\(written)".utf8))
    }

    @Test(arguments: ["", "it's", "C:\\temp\\", "a\\ \nb", "a\r\\b", "a\n\\b", "a\r\nb"])
    func otherTextForSQLServerIsOnlyQuoted(text: String) {
        #expect(Array(SQLQuoting.transactSQL(text).utf8) == Array(SQLQuoting.quoted(text, open: "'", close: "'").utf8))
    }

    @Test func bytesAreWrittenInHexadecimal() {
        let bytes = Data([0x00, 0x0F, 0xA0, 0xFF])
        #expect(dialect.blobLiteral(bytes) == "X'000fa0ff'")
        #expect(dialect.blobLiteral(Data()) == "X''")
        // The indexes of a slice do not start at zero.
        #expect(SQLQuoting.hex(bytes.dropFirst(2), prefix: "0x") == "0xa0ff")
    }
}

/// Overrides `literal(_:)` itself.
private struct SpelledDialect: SQLDialect {
    func quoteIdentifier(_ identifier: String) -> String { identifier }
    func limitClause(_ limit: Int) -> String { "" }
    func stringLiteral(_ s: String) -> String { "'\(s)'" }
    func plainQuotedString(_ s: String) -> String { "'\(s)'" }
    func likePattern(_ value: String, match: LikeMatch) -> LikePattern? { nil }
    var transactions: TransactionDialect { .none }
    func literal(_ value: BerryValue) -> String { "spelled" }
}

/// Keeps the default `literal(_:)` and overrides the typed literals it
/// calls.
private struct StampedDialect: SQLDialect {
    func quoteIdentifier(_ identifier: String) -> String { identifier }
    func limitClause(_ limit: Int) -> String { "" }
    func stringLiteral(_ s: String) -> String { "'\(s)'" }
    func plainQuotedString(_ s: String) -> String { "plain(\(s))" }
    func likePattern(_ value: String, match: LikeMatch) -> LikePattern? { nil }
    var transactions: TransactionDialect { .none }
    func timestampLiteral(_ date: Date, hasTimezone: Bool) -> String { "stamp(\(hasTimezone))" }
    func dateLiteral(_ components: DateComponents) -> String {
        "day(\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0))"
    }
}
