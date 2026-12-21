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

    /// `IDENTIFIED BY` takes a quoted string only, so a password without a
    /// backslash keeps the quoted form.
    @Test func passwordIsAQuotedString() {
        #expect(dialect.passwordRejection("it's") == nil)
        #expect(dialect.createUserSQL(username: "app", password: "it's", host: nil)
            == "CREATE USER `app`@`%` IDENTIFIED BY 'it''s'")
        #expect(dialect.alterUserPasswordSQL(username: "app", password: "it's", host: "localhost")
            == "ALTER USER `app`@`localhost` IDENTIFIED BY 'it''s'")
    }

    /// Under the default `sql_mode` a backslash starts an escape sequence
    /// inside `'…'`, so it is doubled, and `\'` could otherwise end the
    /// string early: with only quotes doubled, the third password here
    /// would close the string and add a second account, `evil`@`%`, with no
    /// password. The fourth is a backslash followed by a combining mark, one
    /// `Character`. Compared as UTF-8 bytes, since `String` equality treats
    /// canonically equivalent spellings as equal.
    @Test(arguments: [
        (#"a\b"#, #"'a\\b'"#),
        (#"x\"#, #"'x\\'"#),
        (#"\', `evil`@`%` -- "#, #"'\\'', `evil`@`%` -- '"#),
        ("\\\u{0301}", "'\\\\\u{0301}'"),
    ])
    func plainQuotedStringEscapesBackslashUnderDefaultMode(_ value: (text: String, expected: String)) throws {
        let dialect: any SQLDialect = MySQLDialect(noBackslashEscapes: false)
        #expect(Array(dialect.plainQuotedString(value.text).utf8) == Array(value.expected.utf8))
        #expect(dialect.passwordRejection(value.text) == nil)
        let create = try #require(dialect.createUserSQL(username: "app", password: value.text, host: nil))
        #expect(Array(create.utf8) == Array("CREATE USER `app`@`%` IDENTIFIED BY \(value.expected)".utf8))
    }

    /// Under `NO_BACKSLASH_ESCAPES` a backslash is an ordinary character
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes),
    /// so only the quote is doubled.
    @Test(arguments: [
        (#"a\b"#, #"'a\b'"#),
        (#"x\"#, #"'x\'"#),
        (#"\', `evil`@`%` -- "#, #"'\'', `evil`@`%` -- '"#),
    ])
    func plainQuotedStringKeepsBackslashUnderNoBackslashEscapes(_ value: (text: String, expected: String)) throws {
        let dialect: any SQLDialect = MySQLDialect(noBackslashEscapes: true)
        #expect(dialect.plainQuotedString(value.text) == value.expected)
        #expect(dialect.alterUserPasswordSQL(username: "app", password: value.text, host: "localhost")
            == "ALTER USER `app`@`localhost` IDENTIFIED BY \(value.expected)")
    }

    /// Before the session's `sql_mode` is read, no quoted form of a
    /// backslash is known to be right, so no statement is built and the
    /// dialect says why. The plain quoted form, which needs no mode, still
    /// works, and `plainQuotedString` falls back to the hexadecimal form,
    /// which `IDENTIFIED BY` rejects as a syntax error instead of setting
    /// another password.
    @Test(arguments: [#"a\b"#, #"x\"#, #"\', `evil`@`%` -- "#, "\\\u{0301}"])
    func passwordWithBackslashNeedsTheSessionMode(password: String) throws {
        #expect(dialect.createUserSQL(username: "app", password: password, host: nil) == nil)
        #expect(dialect.alterUserPasswordSQL(username: "app", password: password, host: "localhost") == nil)
        // The designer shows this reason while the read is still running
        // as well as after it failed, so it claims neither.
        let reason = try #require(dialect.passwordRejection(password))
        #expect(reason.contains("sql_mode"))
        #expect(reason.contains("not been read yet, or reading it failed"))
        #expect(dialect.plainQuotedString(password).hasPrefix("_utf8mb4 X'"))
        #expect(dialect.plainQuotedString("it's") == "'it''s'")
    }

    /// The mode is read with `SELECT @@SESSION.sql_mode`, a comma-separated
    /// list of mode names (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html).
    @Test func sessionModeSelectsTheBackslashEscaping() {
        #expect(dialect.quotingSettingsSQL() == "SELECT @@SESSION.sql_mode")
        let strict = dialect.adjustedForQuotingSettings(.text("STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION"))
        #expect(strict.plainQuotedString(#"a\b"#) == #"'a\\b'"#)
        let noEscapes = dialect.adjustedForQuotingSettings(.text("ANSI_QUOTES,NO_BACKSLASH_ESCAPES"))
        #expect(noEscapes.plainQuotedString(#"a\b"#) == #"'a\b'"#)
        #expect(dialect.adjustedForQuotingSettings(.text("")).plainQuotedString(#"a\b"#) == #"'a\\b'"#)
        // A mode name that only contains the word is a different mode.
        let other = dialect.adjustedForQuotingSettings(.text("XNO_BACKSLASH_ESCAPES"))
        #expect(other.plainQuotedString(#"a\b"#) == #"'a\\b'"#)
        let unread = dialect.adjustedForQuotingSettings(nil)
        #expect(unread.passwordRejection(#"a\b"#) != nil)
        #expect(dialect.adjustedForQuotingSettings(.null).passwordRejection(#"a\b"#) != nil)
        // `stringLiteral`'s hexadecimal form for a backslash reads the same
        // in every mode, so values need no mode, only passwords do.
        #expect(unread.literal(.text(#"a\b"#)) == "_utf8mb4 X'615c62'")
    }

    /// MySQL writes a timestamp without an offset whether the column is
    /// `DATETIME` or `TIMESTAMP`: the driver decodes both as the session's
    /// wall-clock time taken as UTC, so the same text written back is the
    /// same value in any session time zone.
    @Test func timestampLiteralHasNoOffset() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == "'2023-11-14 22:13:20.123456'")
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14 22:13:20.123456'")
    }

    /// A quote followed by a combining mark is one `Character`; the quote is
    /// still doubled. Compared as UTF-8 bytes, since `String` equality
    /// treats canonically equivalent spellings as equal.
    @Test func passwordQuoteBeforeCombiningMarkIsDoubled() throws {
        let sql = try #require(dialect.createUserSQL(username: "app", password: "a'\u{0301}b", host: nil))
        #expect(Array(sql.utf8) == Array("CREATE USER `app`@`%` IDENTIFIED BY 'a''\u{0301}b'".utf8))
    }

    /// A backtick followed by a combining mark is one `Character`; the
    /// backtick is still doubled, in a column name and in an account name.
    @Test func backtickBeforeCombiningMarkIsDoubled() throws {
        #expect(Array(dialect.quoteIdentifier("a`\u{0301}b").utf8) == Array("`a``\u{0301}b`".utf8))
        let drop = try #require(dialect.dropUserSQL(username: "`\u{0301}", host: nil))
        #expect(Array(drop.utf8) == Array("DROP USER ```\u{0301}`@`%`".utf8))
    }

    @Test func quotedLiteralRefusesOnlyABackslash() {
        #expect(MySQLStringLiteral.quoted("O'Brien") == "'O''Brien'")
        #expect(MySQLStringLiteral.quoted("") == "''")
        #expect(MySQLStringLiteral.quoted(#"a\b"#) == nil)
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
