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

    @Test func plansAreAskedForWithExplain() throws {
        #expect(dialect.planSupport == PlanSupport(estimated: true, actualForReads: true))
        #expect(try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .estimated))
            == PlanSteps(plan: "EXPLAIN SELECT 1", format: .mysqlTable))
        #expect(try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .actual))
            == PlanSteps(plan: "EXPLAIN ANALYZE SELECT 1", format: .mysqlTree, kind: .actual))
        #expect(try dialect.planSteps(for: PlanRequest(statement: "DELETE FROM t", kind: .estimated, detail: .structured))
            == PlanSteps(
                plan: "EXPLAIN FORMAT=JSON DELETE FROM t", fallback: "EXPLAIN FORMAT=TRADITIONAL DELETE FROM t",
                format: .mysqlJSON
            ))
    }

    @Test func spellsTransactionStatements() {
        let transactions = dialect.transactions
        #expect(transactions.support == .sql)
        #expect(transactions.begin == "START TRANSACTION")
        #expect(transactions.commit == "COMMIT")
        #expect(transactions.rollback == "ROLLBACK")
        #expect(transactions.savepoint("s") == "SAVEPOINT s")
        #expect(transactions.rollbackToSavepoint("s") == "ROLLBACK TO SAVEPOINT s")
        #expect(transactions.releaseSavepoint("s") == "RELEASE SAVEPOINT s")
    }

    /// A CREATE, ALTER or DROP commits the open transaction
    /// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html), so a
    /// caller must not promise that a rollback undoes one.
    @Test func mysqlMarksDDLAsImplicitCommit() {
        #expect(dialect.transactions.ddl == .implicitCommit)
    }

    /// The statements of
    /// https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html, a
    /// dump's executable comments, and a call, whose body can commit.
    @Test(arguments: [
        "CREATE TABLE t (id INT)", "create  table t (id INT)", "ALTER TABLE t ADD c INT", "DROP TABLE t",
        "TRUNCATE TABLE t", "RENAME TABLE t TO u", "CREATE USER a", "GRANT SELECT ON t TO a", "REVOKE SELECT ON t FROM a",
        "SET PASSWORD = 'x'", "LOCK TABLES t WRITE", "UNLOCK TABLES", "ANALYZE TABLE t", "FLUSH TABLES", "CALL p()",
        "/*!40000 ALTER TABLE `t` DISABLE KEYS */", "/*!50003 CREATE*/ /*!50017 DEFINER=CURRENT_USER*/ /*!50003 TRIGGER g",
        "/*M!100100 CREATE TABLE t (id INT) */", "# a comment\nDROP TABLE t", "CREATE OR REPLACE TABLE t (id INT)",
        "CREATE TABLE temporary (id INT)",
    ])
    func statementsThatMayCommit(statement: String) {
        #expect(dialect.transactions.mayCommitImplicitly(statement))
    }

    /// Any failure can be a deadlock. A statement that succeeded ends the
    /// transaction unannounced only by committing it, and one that opens or
    /// ends it says so.
    @Test(arguments: [
        ("CREATE TABLE t (id INT)", true), ("ALTER TABLE t ADD a INT", true), ("TRUNCATE t", true), ("CALL p()", true),
        ("CREATE TEMPORARY TABLE t (id INT)", false), ("INSERT INTO t VALUES (1)", false), ("SELECT 1", false),
        ("START TRANSACTION", false), ("BEGIN", false), ("COMMIT", false), ("ROLLBACK", false), ("SAVEPOINT a", false),
        ("SET autocommit = 0", false),
    ])
    func statementsThatMayEndTheTransactionUnannounced(statement: String, whenItSucceeds: Bool) {
        let transactions = MySQLDialect().transactions
        #expect(transactions.mayEndTransactionUnannounced(statement, failed: true))
        #expect(transactions.mayEndTransactionUnannounced(statement, failed: false) == whenItSucceeds)
    }

    /// Temporary tables are the documented exception of the same page.
    @Test(arguments: [
        "INSERT INTO t VALUES (1)", "REPLACE INTO t VALUES (1)", "UPDATE t SET a = 1", "DELETE FROM t", "SELECT 1",
        "(SELECT 1)", "WITH c AS (SELECT 1) SELECT * FROM c", "SET NAMES utf8mb4", "/*!40101 SET NAMES utf8 */",
        "USE shop", "SHOW TABLES", "CREATE TEMPORARY TABLE t (id INT)", "DROP TEMPORARY TABLE t",
        "CREATE OR REPLACE TEMPORARY TABLE t (id INT)", "",
    ])
    func statementsThatNeverCommit(statement: String) {
        #expect(!dialect.transactions.mayCommitImplicitly(statement))
    }

    /// Turning `autocommit` on commits an open transaction and turning it
    /// off leaves the session in one after the next COMMIT
    /// (https://dev.mysql.com/doc/refman/8.4/en/commit.html).
    @Test(arguments: [
        "BEGIN", "BEGIN WORK", "START TRANSACTION", "START TRANSACTION READ ONLY", "COMMIT", "COMMIT AND CHAIN",
        "ROLLBACK", "ROLLBACK TO SAVEPOINT a", "SAVEPOINT a", "RELEASE SAVEPOINT a", "XA START 'x'",
        "SET autocommit = 0", "SET AUTOCOMMIT=1", "SET SESSION autocommit = ON", "SET @@autocommit := 0",
        "SET @@session.autocommit = 0", "SET UNIQUE_CHECKS=0, AUTOCOMMIT=0", "SET sql_mode='it\\'s', autocommit=0",
        "/*!40101 SET autocommit=0 */",
        "/*!40101 COMMIT */", "# a comment\nCOMMIT",
    ])
    func transactionControl(statement: String) {
        #expect(dialect.transactions.isTransactionControl(statement))
    }

    /// A server that skips the comment runs what stands behind it, so a text
    /// counts when either reading does.
    @Test(arguments: [
        "/*!999999 SELECT 1 */ COMMIT", "/*!80000 SHOW TABLES */ START TRANSACTION", "/*M!100100 SELECT 1 */ ROLLBACK",
        "/*!999999 COMMIT */ SELECT 1", "/*!999999 SELECT a b c */ /*!80000 COMMIT */",
        "/*!80000 SELECT a b c */ /*!999999 SELECT a b c */ COMMIT", "SET /*!999999 @ */ autocommit = 0",
        "BEGIN /*!999999 NOT ATOMIC SELECT 1 */", "/*!999999 SELECT ' */ COMMIT -- ' */",
        // A server that skips the comment skips the one inside it too.
        "/*!999999 SHOW /* a */ SELECT */ COMMIT", "/*!999999 SHOW '/*' */ SELECT ' */ COMMIT -- '",
    ])
    func transactionControlInEitherReading(statement: String) {
        #expect(dialect.transactions.isTransactionControl(statement))
    }

    @Test(arguments: [
        "/*!999999 SELECT 1 */ DROP TABLE t", "/*!80000 SHOW */ CREATE TABLE t (id INT)", "/*M!100100 SELECT 1 */ FLUSH TABLES",
        "CREATE /*!999999 TEMPORARY */ TABLE t (id INT)", "SET /*!999999 @a = 1, */ PASSWORD = 'x'",
    ])
    func implicitCommitInEitherReading(statement: String) {
        #expect(dialect.transactions.mayCommitImplicitly(statement))
    }

    /// A comment every supported server reads, or one behind the first
    /// words, changes nothing.
    @Test(arguments: [
        "/*!50100 SELECT 1 */ COMMIT", "INSERT /*!80000 IGNORE */ INTO t VALUES (1)", "SELECT /*!80000 a, */ b FROM t",
        "/*!80000 SET @berry = 1 */", "/*M!100616 SET NOTE_VERBOSITY=@OLD_NOTE_VERBOSITY */",
        "/*!50100 /* a */ SELECT 1 */",
    ])
    func oneAnswerInEveryReading(statement: String) {
        #expect(!dialect.transactions.isTransactionControl(statement))
        #expect(!dialect.transactions.mayCommitImplicitly(statement))
    }

    /// The words outside the comment do not say that the transaction ends.
    @Test(arguments: ["/*!80000 COMMIT */", "/*!50100 ROLLBACK */", "/*!999999 COMMIT */ SELECT 1"])
    func aCommitInACommentIsUnannounced(statement: String) {
        #expect(dialect.transactions.mayEndTransactionUnannounced(statement, failed: false))
    }

    /// Reading `autocommit` or naming a user variable after it changes
    /// nothing, `START REPLICA` starts no transaction, and MariaDB's `BEGIN
    /// NOT ATOMIC` opens a compound statement
    /// (https://mariadb.com/kb/en/begin-end/).
    @Test(arguments: [
        "SET @OLD_AUTOCOMMIT=@@AUTOCOMMIT", "SET @autocommit = 1", "START REPLICA", "BEGIN NOT ATOMIC SELECT 1; END",
        "INSERT INTO t VALUES ('COMMIT')", "SET NAMES utf8mb4",
    ])
    func notTransactionControl(statement: String) {
        #expect(!dialect.transactions.isTransactionControl(statement))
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

    private static func inSession(_ utc: String) -> String { "CONVERT_TZ(TIMESTAMP'\(utc)', '+00:00', @@SESSION.time_zone)" }

    /// MariaDB and MySQL before 8.0.19 refuse an offset in a literal.
    @Test func aMomentIsWrittenInTheZoneOfTheSession() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == Self.inSession("2023-11-14 22:13:20.123456"))
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14 22:13:20.123456'")
    }

    @Test func aTextWithAZoneIsAMomentInATimestamp() {
        let texts = [
            ("2024-03-04T03:00:00.123Z", "2024-03-04 03:00:00.123"), ("2024-03-04T03:00:00+00:00", "2024-03-04 03:00:00"),
            ("2024-03-01 03:00:00+07:00", "2024-02-29 20:00:00"), ("2024-12-31T20:30:15.5-03:30", "2025-01-01 00:00:15.5"),
            ("2024-03-04 10:00+07", "2024-03-04 03:00:00"),
        ]
        for (text, utc) in texts {
            #expect(dialect.literalWriter(to: "timestamp(3)")(.text(text)) == Self.inSession(utc), "\(text)")
            #expect(dialect.literal(.text(text), catalogType: "timestamp") == Self.inSession(utc), "\(text)")
            #expect(dialect.literalWriter(to: "datetime(3)")(.text(text)) == "'\(text)'")
        }
        // Without a zone, no day, and out of the range of a TIMESTAMP.
        for text in ["2024-03-04T03:00:00", "2024-03-04", "0000-00-00 00:00:00Z", "2024-02-30 10:00Z", "2038-01-19 03:14:08Z", "Z", ""] {
            #expect(dialect.literalWriter(to: "timestamp")(.text(text)) == "'\(text)'", "\(text)")
        }
    }

    /// CONVERT_TZ converts nothing out of its range.
    @Test func aMomentNoServerStoresIsComparedAsOneBeforeOrAfterAll() {
        let before = "TIMESTAMP'1969-12-30 00:00:00'", after = "TIMESTAMP'9999-12-31 00:00:00'"
        let texts = [
            ("1970-01-01T00:00:00Z", before), ("0001-01-01T00:00:00+07:00", before), ("1970-01-01T00:00:01Z", Self.inSession("1970-01-01 00:00:01")),
            ("2038-01-19T03:14:07.5Z", Self.inSession("2038-01-19 03:14:07.5")), ("2050-06-01T07:00:00+07:00", Self.inSession("2050-06-01 00:00:00")),
            ("2106-02-07T06:28:15Z", Self.inSession("2106-02-07 06:28:15")), ("2106-02-07T06:28:16Z", after),
            ("9999-12-31T23:59:59-05:00", after),
        ]
        for (text, literal) in texts { #expect(MySQLDialect().comparedMomentLiteral(text) == literal, "\(text)") }
        #expect(MySQLDialect().comparedMomentLiteral("2024-03-04T03:00:00") == nil)
        // What is stored still has to be in the range of every server.
        #expect(MySQLDialect().momentLiteral("2050-06-01T00:00:00Z") == nil)
    }

    @Test func theOtherMomentWithTheSameTimeIsAShiftAway() {
        let dialect = MySQLDialect()
        let sql = dialect.countOfSameTime(as: "'2024-10-27 02:30:00'")
        #expect(sql.hasPrefix("(SELECT COUNT(*) FROM (SELECT CAST('2024-10-27 02:30:00' AS DATETIME(6)) AS moment) AS shown WHERE moment IN ("))
        #expect(sql.contains("FROM_UNIXTIME(UNIX_TIMESTAMP(moment) - 3600), FROM_UNIXTIME(UNIX_TIMESTAMP(moment) + 3600)"))
        #expect(dialect.isMomentType("timestamp(3)") && !dialect.isMomentType("datetime"))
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

    /// MySQL 8.0 and later can answer with the number of the day before, and
    /// ANALYZE TABLE helps where there is something to refresh.
    @Test(arguments: [
        ("InnoDB", "8.4.3", true, "ANALYZE TABLE"),
        ("InnoDB", "5.7.44-log", false, "ANALYZE TABLE"),
        ("InnoDB", "11.8.10-MariaDB", false, "ANALYZE TABLE"),
        ("MyISAM", "8.4.3", true, "ANALYZE TABLE"),
        ("MyISAM", "11.8.10-MariaDB", false, nil),
        ("MEMORY", "8.4.3", true, nil),
        ("InnoDB", "8.0.11-TiDB-v8.5.0", false, "ANALYZE TABLE"),
        ("InnoDB", "8.0.30-Vitess", false, "ANALYZE TABLE"),
    ] as [(String, String, Bool, String?)])
    func aRowCountSaysHowItIsKnown(engine: String, version: String, isKept: Bool, command: String?) {
        let evidence = MySQLIntrospector.rowEvidence(engine: engine, version: MySQLVersion(version))
        let source: Evidence.Source = engine == "MyISAM" ? .tableCount : .statistics(.notGiven)
        #expect(evidence == Evidence(count: .estimate, source: source, isKeptForADay: isKept, refreshCommand: command))
    }

    private func stats(
        _ rows: Int64?, _ size: Int64?, _ engine: String?, _ comment: String?, version: String, type: String = "BASE TABLE", largest: Int64? = 0
    ) -> TableStats {
        func number(_ value: Int64?) -> BerryValue { value.map(BerryValue.int) ?? .null }
        func text(_ value: String?) -> BerryValue { value.map(BerryValue.text) ?? .null }
        return MySQLIntrospector.tableStats(
            from: [number(rows), number(size), text(engine), text(comment), .text("NO"), .text(version), .text(type), number(largest)]
        )
    }

    /// The error of the server is no comment of the table, and 0 no number of
    /// its rows. The rows are those of the servers named here, and the third
    /// is a table that MariaDB opened and then could not read.
    @Test func aTableThatCannotBeOpenedHasNoNumbers() {
        let missing = "Can't find file: './d/gone.MYI' (errno: 2 \"No such file or directory\")"
        let unopened = [
            (stats(0, 0, "MyISAM", "Incorrect file format 't'", version: "8.4.13"), "Incorrect file format 't'"),
            (stats(nil, nil, nil, missing, version: "13.1.2-MariaDB", largest: nil), missing),
            (stats(nil, 0, "MyISAM", "Table 't' is marked as crashed", version: "11.8.10-MariaDB"), "Table 't' is marked as crashed"),
        ]
        for (found, words) in unopened {
            #expect(found.estimatedRowCount == nil && found.sizeBytes == nil && found.comment == nil)
            #expect(found.rowEvidence == Evidence(count: .notCounted, reason: .failed(words)))
        }
        let silent = stats(0, 0, "MyISAM", nil, version: "8.4.13")
        #expect(silent.estimatedRowCount == nil && silent.rowEvidence.reason == .notGiven)
    }

    /// Partitions of MyISAM have no largest size on MariaDB.
    @Test func aTableThatOpensKeepsItsCommentAndItsNumbers() {
        let opened = [
            stats(0, 1_024, "MyISAM", "stock", version: "8.4.13", largest: 1_970_324_836_974_591),
            stats(0, 0, "MEMORY", "stock", version: "8.4.13"),
            stats(0, 2_048, "MyISAM", "stock", version: "11.8.10-MariaDB"),
        ]
        for found in opened {
            #expect(found.estimatedRowCount == 0 && found.sizeBytes != nil && found.comment == "stock")
            #expect(found.rowEvidence.count == .estimate && found.rowEvidence.reason == nil)
        }
        for version in ["8.4.13", "11.8.10-MariaDB"] {
            let view = stats(nil, nil, nil, "VIEW", version: version, type: "VIEW", largest: nil)
            #expect(view.comment == "VIEW" && view.rowEvidence.reason == nil)
        }
    }
}
