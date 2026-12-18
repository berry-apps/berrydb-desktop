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
}
