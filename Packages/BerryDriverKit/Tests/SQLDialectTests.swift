import BerryDriverKit
import Testing

@Suite("SQL dialect session ids")
struct SQLDialectTests {
    /// A session id is written into `KILL` or `pg_terminate_backend`
    /// unquoted. `Character.isNumber` is true for digits of every script and
    /// for characters such as a superscript two, none of which a server
    /// reads as a number.
    @Test func sessionIDRejectsNonASCIIDigits() {
        #expect(SQLiteDialect.isValidSessionID("42"))
        #expect(SQLiteDialect.isValidSessionID("9223372036854775807"))

        // Arabic-Indic digits, fullwidth digits, a superscript two.
        #expect(!SQLiteDialect.isValidSessionID("\u{0664}\u{0662}"))
        #expect(!SQLiteDialect.isValidSessionID("\u{FF14}\u{FF12}"))
        #expect(!SQLiteDialect.isValidSessionID("4\u{00B2}"))
        // More digits than a 64-bit id holds.
        #expect(!SQLiteDialect.isValidSessionID("9223372036854775808"))
        #expect(!SQLiteDialect.isValidSessionID(""))
        #expect(!SQLiteDialect.isValidSessionID("-1"))
        #expect(!SQLiteDialect.isValidSessionID("+1"))
        #expect(!SQLiteDialect.isValidSessionID("1 "))
        #expect(!SQLiteDialect.isValidSessionID("1; DROP TABLE x"))
    }
}
