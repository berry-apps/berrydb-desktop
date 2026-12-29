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

    @Test func actualPlanUsesAnalyzeBuffers() throws {
        let dialect: any SQLDialect = PostgresDialect()
        #expect(dialect.planSupport == PlanSupport(estimated: true, actualForReads: true))
        #expect(try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .estimated))
            == PlanSteps(plan: "EXPLAIN SELECT 1", format: .postgresText))
        #expect(try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .actual))
            == PlanSteps(plan: "EXPLAIN (ANALYZE, BUFFERS) SELECT 1", format: .postgresText, kind: .actual))
    }

    @Test func structuredPlansAreAskedForAsJSON() throws {
        func steps(_ kind: PlanKind) throws -> PlanSteps {
            try PostgresDriver.dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: kind, detail: .structured))
        }
        #expect(try steps(.estimated)
            == PlanSteps(plan: "EXPLAIN (VERBOSE, FORMAT JSON) SELECT 1", format: .postgresJSON))
        #expect(try steps(.actual) == PlanSteps(
            plan: "EXPLAIN (ANALYZE, VERBOSE, BUFFERS, SETTINGS, FORMAT JSON) SELECT 1", format: .postgresJSON,
            kind: .actual
        ))
        let withPlaceholders = PlanRequest(statement: "SELECT $1", kind: .estimated, detail: .structured, lacksValues: true)
        #expect(try PostgresDriver.dialect.planSteps(for: withPlaceholders).plan == "EXPLAIN (GENERIC_PLAN, VERBOSE, FORMAT JSON) SELECT $1")
    }

    @Test func spellsTransactionStatements() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        let transactions = dialect.transactions
        #expect(transactions.support == .sql)
        #expect(transactions.ddl == .transactional)
        #expect(transactions.begin == "BEGIN")
        #expect(transactions.commit == "COMMIT")
        #expect(transactions.rollback == "ROLLBACK")
        #expect(transactions.savepoint("s") == "SAVEPOINT s")
        #expect(transactions.rollbackToSavepoint("s") == "ROLLBACK TO SAVEPOINT s")
        #expect(transactions.releaseSavepoint("s") == "RELEASE SAVEPOINT s")
        #expect(!transactions.mayCommitImplicitly("CREATE TABLE t (id int)"))
    }

    @Test(arguments: [
        "BEGIN", "BEGIN ISOLATION LEVEL SERIALIZABLE", "START TRANSACTION", "COMMIT", "COMMIT AND CHAIN", "END", "ABORT",
        "ROLLBACK", "ROLLBACK TO a", "SAVEPOINT a", "RELEASE a", "PREPARE TRANSACTION 'x'", "COMMIT PREPARED 'x'",
        "/* outer /* nested */ still a comment */ COMMIT",
    ])
    func transactionControl(statement: String) {
        #expect(PostgresDialect().transactions.isTransactionControl(statement))
    }

    @Test(arguments: [
        "PREPARE p AS SELECT 1", "SET TRANSACTION READ ONLY", "DO $$ BEGIN END $$",
        "CREATE FUNCTION f() RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT 1; END", "SELECT 1",
        "/* outer /* nested */ COMMIT */ SELECT 1",
    ])
    func notTransactionControl(statement: String) {
        #expect(!PostgresDialect().transactions.isTransactionControl(statement))
    }

    @Test(arguments: [
        ("COMMIT", true), ("commit work;", true), ("/* a /* b */ c */ COMMIT AND CHAIN", true), ("END", true),
        ("PREPARE TRANSACTION 'x'", true), ("PREPARE p AS SELECT 1", false), ("PREPARE", false),
        ("ROLLBACK", false), ("ABORT", false), ("BEGIN", false), ("SELECT 'COMMIT'", false), ("-- COMMIT", false),
    ])
    func statementsThatMayRollBackInsteadOfCommitting(statement: String, expected: Bool) {
        #expect(PostgresDialect().transactions.mayRollBackInsteadOfCommitting(statement) == expected)
        #expect(!TransactionDialect.mysql.mayRollBackInsteadOfCommitting(statement))
    }

    /// Only these can take the open transaction with them when they fail, and
    /// a connection is asked about nothing else.
    @Test(arguments: [
        ("COMMIT", true), ("commit work;", true), ("END", true), ("ROLLBACK", true), ("abort", true),
        ("/* a /* b */ c */ COMMIT AND CHAIN", true), ("PREPARE TRANSACTION 'x'", true),
        ("PREPARE p AS SELECT 1", false), ("BEGIN", false), ("SAVEPOINT a", false), ("RELEASE a", false),
        ("INSERT INTO t VALUES (1)", false), ("CREATE TABLE t (id int)", false), ("SELECT 'COMMIT'", false), ("", false),
    ])
    func statementsThatMayEndTheTransactionByFailing(statement: String, expected: Bool) {
        let transactions = PostgresDialect().transactions
        #expect(transactions.mayEndTransactionUnannounced(statement, failed: true) == expected)
        #expect(!transactions.mayEndTransactionUnannounced(statement, failed: false))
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

    /// A backslash is written in the one form that reads the same whatever
    /// `standard_conforming_strings` says
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE),
    /// in a value, a password, a pattern and binary data. Text without one
    /// stays in the standard form.
    @Test func aBackslashIsWrittenAsAnEscape() {
        let dialect: any SQLDialect = PostgresDriver.dialect
        #expect(dialect.stringLiteral(#"C:\new\it's"#) == #"E'C:\\new\\it''s'"#)
        #expect(dialect.stringLiteral("it's \u{0301}'\u{0301}") == "'it''s \u{0301}''\u{0301}'")
        #expect(dialect.literal(.json(#"{"a": "x\ny"}"#)) == #"E'{"a": "x\\ny"}'"#)
        #expect(dialect.plainQuotedString(#"a\'b"#) == #"E'a\\''b'"#)
        #expect(dialect.likePattern(#"a\%"#, match: .prefix).map(dialect.likeLiteral) == #"E'a\\!%%' ESCAPE '!'"#)
        #expect(dialect.blobLiteral(Data([0x00, 0xFF])) == #"E'\\x00ff'"#)
        #expect(dialect.blobLiteral(Data()) == #"E'\\x'"#)
        #expect(dialect.createUserSQL(username: "app", password: #"p\w'd"#, host: nil)
            == #"CREATE ROLE "app" WITH LOGIN PASSWORD E'p\\w''d'"#)
        #expect(dialect.alterUserPasswordSQL(username: "app", password: #"p\w'd"#, host: nil)
            == #"ALTER ROLE "app" WITH PASSWORD E'p\\w''d'"#)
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
