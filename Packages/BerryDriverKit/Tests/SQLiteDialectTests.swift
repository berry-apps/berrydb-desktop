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
        #expect(dialect.stringLiteral("a\0it's") == "('a'||char(0)||'it''s')")
        #expect(dialect.plainQuotedString(#"a\'b"#) == #"'a\''b'"#)
        #expect(dialect.literal(.text(#"x\"#)) == #"'x\'"#)
    }

    @Test func timestampLiteralKeepsMicroseconds() {
        let date = Date(timeIntervalSince1970: 1_700_000_000.123456)
        #expect(dialect.literal(.timestamp(date, hasTimezone: true)) == "'2023-11-14 22:13:20.123456'")
    }
}
