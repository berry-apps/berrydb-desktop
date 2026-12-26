import BerryDriverKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Pure `SQLDialect` string generation. Unlike `SQLServerConformanceTests`,
/// these tests touch no server, so they run without `BERRYDB_TEST_SQLSERVER`.
@Suite("SQL Server dialect (no live server needed)")
struct SQLServerDialectTests {
    /// A plain `BEGIN` starts a T-SQL `BEGIN...END` block, so the dialect
    /// spells out `BEGIN TRANSACTION`. The app reads the dialect through
    /// `any SQLDialect`, so this does too.
    @Test func sqlServerUsesBeginTransaction() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        let transactions = dialect.transactions
        #expect(transactions.support == .sql)
        #expect(transactions.ddl == .transactional)
        #expect(transactions.begin == "BEGIN TRANSACTION")
        #expect(transactions.commit == "COMMIT TRANSACTION")
        #expect(transactions.rollback == "ROLLBACK TRANSACTION")
    }

    /// T-SQL sets a savepoint with SAVE and has no statement that releases
    /// one (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/save-transaction-transact-sql).
    @Test func savepointsUseSaveTransactionAndAreNeverReleased() {
        let transactions = SQLServerDialect().transactions
        #expect(transactions.savepoint("s") == "SAVE TRANSACTION s")
        #expect(transactions.rollbackToSavepoint("s") == "ROLLBACK TRANSACTION s")
        #expect(transactions.releaseSavepoint("s") == nil)
    }

    /// `SET SHOWPLAN_XML` must be alone in its batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql),
    /// and the statement is sent as the user wrote it: a comment at its end
    /// must not reach the batch that switches back.
    @Test func estimatedPlanUsesThreeSeparateBatches() throws {
        let statement = "SELECT 1 -- one\nFROM t -- two"
        let steps = try SQLServerDialect().planSteps(for: PlanRequest(statement: statement, kind: .estimated))
        #expect(steps.setup == ["SET SHOWPLAN_XML ON"])
        #expect(steps.plan == statement)
        #expect(steps.cleanup == ["SET SHOWPLAN_XML OFF"])
        #expect(steps.format == .sqlServerShowplanXML)
        #expect(steps.switchesSession)
        #expect(SQLServerDriver.capabilities.explain)
    }

    @Test func actualPlanIsUnsupported() {
        #expect(!SQLServerDialect().planSupport.actualForReads)
        #expect(throws: PlanRequestRefused.unsupported(.actual)) {
            try SQLServerDialect().planSteps(for: PlanRequest(statement: "SELECT 1", kind: .actual))
        }
    }

    @Test(arguments: [
        "BEGIN TRAN", "BEGIN TRANSACTION", "begin transaction t1", "BEGIN DISTRIBUTED TRANSACTION", "COMMIT", "COMMIT WORK",
        "COMMIT TRAN", "ROLLBACK", "ROLLBACK TRANSACTION s", "SAVE TRAN s", "SAVE TRANSACTION s",
    ])
    func transactionControl(statement: String) {
        #expect(SQLServerDialect().transactions.isTransactionControl(statement))
    }

    /// `BEGIN` alone, `BEGIN TRY` and `END` open and close blocks.
    @Test(arguments: ["BEGIN SELECT 1 END", "BEGIN TRY SELECT 1 END TRY", "END", "SELECT 1", "SET XACT_ABORT ON"])
    func notTransactionControl(statement: String) {
        #expect(!SQLServerDialect().transactions.isTransactionControl(statement))
    }

    /// As the driver reads them: ten-thousandths, in two halves or in one.
    /// DB-Library rounded them to two decimals before its release 1.1.
    @Test(arguments: [
        ([0, 12_345], SYBMONEY, "1.2345"), ([-1, -12_399], SYBMONEY, "-1.2399"),
        ([Int32.min, 0], SYBMONEY, "-922337203685477.5808"), ([-1], SYBMONEY4, "-0.0001"),
    ] as [([Int32], Int, String)])
    func moneyKeepsItsFourDecimals(halves: [Int32], type: Int, text: String) async throws {
        try await SQLServerRuntime.shared.prepare()
        var halves = halves
        let read = halves.withUnsafeMutableBytes { bytes in
            SQLServerConnection.convertToString(
                bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), len: DBINT(bytes.count), srcType: Int32(type)
            )
        }
        #expect(read == text)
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
    /// rounds to its own ticks of .000, .003 and .007 seconds. The `T` makes
    /// the form independent of `SET DATEFORMAT` and `SET LANGUAGE`.
    @Test func datetimeLiteralIsISO8601WithThreeFractionDigits() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: false)) == "'2023-11-14T22:13:20.123'")
        let tick = Date(timeIntervalSince1970: 1_700_000_000 + 2.0 / 300.0)
        #expect(dialect.literal(.timestamp(tick, hasTimezone: false)) == "'2023-11-14T22:13:20.007'")
    }

    /// A fraction that rounds up to a whole second carries into the date, and
    /// an instant the driver marks as having a zone is written in UTC all the
    /// same, without an offset, which `datetime` does not take.
    @Test func datetimeLiteralCarriesAndNamesNoOffset() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        let lastMoment = Date(timeIntervalSince1970: 1_704_067_199.9996)
        #expect(dialect.literal(.timestamp(lastMoment, hasTimezone: true)) == "'2024-01-01T00:00:00.000'")
    }

    /// `yyyyMMdd` does not depend on `SET DATEFORMAT` either.
    @Test func dateLiteralHasNoSeparators() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(dialect.literal(.date(DateComponents(year: 987, month: 3, day: 4))) == "'09870304'")
    }

    /// Passwords keep the form `stringLiteral` writes: `N'…'` outside ASCII.
    @Test func plainQuotedStringMatchesTheStringLiteral() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        #expect(dialect.plainQuotedString("it's") == "'it''s'")
        #expect(dialect.plainQuotedString("Mật") == "N'Mật'")
    }

    /// `OFFSET ... FETCH` is part of `ORDER BY` in T-SQL
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-order-by-clause-transact-sql),
    /// so a limited read without a sort needs one that orders nothing.
    @Test func aLimitedSelectAlwaysHasAnOrderBy() {
        let dialect: any SQLDialect = SQLServerDriver.dialect
        let table = TableRef(database: "dbo", name: "t")
        let limit = "OFFSET 0 ROWS FETCH NEXT 5 ROWS ONLY"

        #expect(dialect.selectAll(from: table, limit: 5) == "SELECT * FROM [dbo].[t] ORDER BY (SELECT NULL) \(limit)")
        #expect(
            dialect.select(from: table, whereClause: "id > 1", orderBy: nil, limit: 5)
                == "SELECT * FROM [dbo].[t] WHERE id > 1 ORDER BY (SELECT NULL) \(limit)"
        )
        #expect(
            dialect.select(from: table, whereClause: nil, orderBy: ("id", false), limit: 5)
                == "SELECT * FROM [dbo].[t] ORDER BY [id] DESC \(limit)"
        )
        // The text field for the filter takes an ORDER BY as well.
        #expect(
            dialect.select(from: table, whereClause: "id > 1 order by id", orderBy: nil, limit: 5)
                == "SELECT * FROM [dbo].[t] WHERE id > 1 order by id \(limit)"
        )
        #expect(dialect.selectAll(from: table, limit: nil) == "SELECT * FROM [dbo].[t]")
    }
}
