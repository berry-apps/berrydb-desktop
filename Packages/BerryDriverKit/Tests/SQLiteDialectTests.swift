import BerryDriverKit
import Foundation
import Testing

/// SQLite reads only a doubled `'` as special inside a string literal
/// (https://www.sqlite.org/lang_expr.html#literal_values_constants_), so a
/// backslash is written as it is.
@Suite("SQLite dialect literals")
struct SQLiteDialectTests {
    private let dialect: any SQLDialect = SQLiteDialect()

    @Test func estimatedPlanUsesQueryPlan() throws {
        let steps = try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .estimated))
        #expect(steps == PlanSteps(plan: "EXPLAIN QUERY PLAN SELECT 1", format: .sqliteQueryPlan))
        #expect(!steps.switchesSession)
    }

    @Test func actualPlanIsUnsupported() {
        #expect(dialect.planSupport == PlanSupport(estimated: true, actualForReads: false))
        #expect(throws: PlanRequestRefused.unsupported(.actual)) {
            try dialect.planSteps(for: PlanRequest(statement: "SELECT 1", kind: .actual))
        }
    }

    @Test func stringLiteralDoublesQuotesOnly() {
        #expect(dialect.stringLiteral(#"C:\new\it's"#) == #"'C:\new\it''s'"#)
        #expect(dialect.plainQuotedString(#"a\'b"#) == #"'a\''b'"#)
        #expect(dialect.literal(.text(#"x\"#)) == #"'x\'"#)
    }

    /// The mark is a character that the text does not have.
    @Test func aStatementHoldsNoNUL() {
        #expect(dialect.stringLiteral("a\0'b") == "replace('a\u{E000}''b', char(57344), char(0))")
        #expect(dialect.stringLiteral("\u{E000}\0") == "replace('\u{E000}\u{E001}', char(57345), char(0))")
    }

    @Test func infinityIsANumber() {
        #expect(dialect.literal(.double(.infinity)) == "9e999" && dialect.literal(.double(-.infinity)) == "-9e999")
    }

    @Test func timestampLiteralKeepsMicroseconds() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == "'2023-11-14 22:13:20.123456'")
    }
}
