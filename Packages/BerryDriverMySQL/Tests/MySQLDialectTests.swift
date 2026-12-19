import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Pure `SQLDialect` string generation — unlike `MySQLConformanceTests`,
/// these don't touch a real server, so they always run regardless of
/// `BERRYDB_TEST_MYSQL`.
@Suite("MySQL dialect (no live server needed)")
struct MySQLDialectTests {
    /// Held as the protocol type, the way ChangeSet, CSV import and the SQL
    /// export reach it, so a literal written only on `MySQLDialect` and not
    /// reached through `SQLDialect` fails here.
    private let dialect: any SQLDialect = MySQLDriver.dialect

    @Test func truncateUsesTheDefaultTruncateTableStatement() {
        let sql = MySQLDialect().truncateSQL(TableRef(database: "shop", name: "orders"))
        #expect(sql == "TRUNCATE TABLE `shop`.`orders`;")
    }

    /// `BEGIN` opens a transaction on MySQL; the dialect keeps the default.
    @Test func opensATransactionWithBegin() {
        #expect(MySQLDialect().beginTransactionSQL() == "BEGIN")
    }

    /// Text without a backslash reads the same under every `sql_mode`, so it
    /// keeps the quoted form, byte for byte what the shared default writes.
    @Test(arguments: ["", "plain", "O'Brien", "''", "Tiếng Việt", "100%_", "line\nbreak"])
    func textWithoutBackslashStaysQuoted(text: String) {
        let quoted = "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
        #expect(dialect.literal(.text(text)) == quoted)
        #expect(dialect.stringLiteral(text) == quoted)
    }

    /// Text with a backslash is written as its UTF-8 bytes in hexadecimal
    /// with a utf8mb4 introducer, which holds no backslash for either mode
    /// to read.
    @Test(arguments: [
        (#"C:\dir\"#, "_utf8mb4 X'433a5c6469725c'"),
        (#"x\"#, "_utf8mb4 X'785c'"),
        (#"a\'b"#, "_utf8mb4 X'615c2762'"),
        (#"a\b"#, "_utf8mb4 X'615c62'"),
        ("\u{00E9}\\", "_utf8mb4 X'c3a95c'"),
        ("\\\u{0301}", "_utf8mb4 X'5ccc81'"),
    ])
    func textWithBackslashIsWrittenAsUTF8Hex(_ value: (text: String, expected: String)) {
        #expect(dialect.literal(.text(value.text)) == value.expected)
        #expect(dialect.stringLiteral(value.text) == value.expected)
        #expect(!value.expected.contains("\\"))
    }

    /// JSON escapes a quote with a backslash, so a JSON value takes the same
    /// form, introducer included: without it the literal is a binary string.
    @Test func jsonWithBackslashIsAUTF8MB4String() {
        #expect(dialect.literal(.json(#"{"a":"x\"y"}"#)) == "_utf8mb4 X'7b2261223a22785c2279227d'")
        #expect(dialect.literal(.json(#"{"a":1}"#)) == #"'{"a":1}'"#)
    }

    @Test func decimalTextWithBackslashIsQuotedTheSameWay() {
        #expect(dialect.literal(.decimal(#"1\"#)) == "_utf8mb4 X'315c'")
    }

    /// Account names are quoted as identifiers, in which a backslash is an
    /// ordinary character under every mode; a backtick is doubled.
    @Test func accountNamesAreQuotedAsIdentifiers() {
        #expect(dialect.dropUserSQL(username: #"a\b"#, host: nil) == #"DROP USER `a\b`@`%`"#)
        #expect(dialect.dropUserSQL(username: "o`k", host: "10.0.0.%") == "DROP USER `o``k`@`10.0.0.%`")
        #expect(dialect.grantSQL(privilege: "SELECT", on: "shop", to: "app", host: "localhost")
            == "GRANT SELECT ON `shop`.* TO `app`@`localhost`")
    }

    /// `IDENTIFIED BY` takes a quoted string only, so the password keeps the
    /// quoted form even with a backslash in it.
    @Test func passwordStaysAQuotedString() {
        #expect(dialect.createUserSQL(username: "app", password: "it's", host: nil)
            == "CREATE USER `app`@`%` IDENTIFIED BY 'it''s'")
        #expect(dialect.alterUserPasswordSQL(username: "app", password: #"a\b"#, host: "localhost")
            == #"ALTER USER `app`@`localhost` IDENTIFIED BY 'a\b'"#)
    }

    /// The GRANTEE value is compared, not parsed as an account name, so it
    /// takes the mode-independent literal.
    @Test func grantsLookupComparesWithTheModeIndependentLiteral() throws {
        let plain = try #require(dialect.listGrantsSQL(for: "app", host: nil))
        #expect(plain.contains(#"WHERE GRANTEE = '''app''@''%'''"#))
        let backslash = try #require(dialect.listGrantsSQL(for: #"a\b"#, host: nil))
        #expect(backslash.contains("WHERE GRANTEE = _utf8mb4 X'27615c622740272527'"))
    }
}
