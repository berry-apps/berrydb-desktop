import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Visual filter builder.
@Suite("FilterBuilder")
struct FilterBuilderTests {
    private let dialect = TestSQLDialect()

    private func condition(_ column: String, _ op: FilterBuilder.Operator, _ value: String = "")
        -> FilterBuilder.Condition {
        FilterBuilder.Condition(column: column, op: op, value: value)
    }

    @Test func rendersComparisonWithQuotedIdentifierAndValue() {
        #expect(FilterBuilder.render(condition("age", .greaterOrEqual, "18"), dialect: dialect)
            == "\"age\" >= '18'")
        #expect(FilterBuilder.render(condition("name", .notEquals, "Al"), dialect: dialect)
            == "\"name\" <> 'Al'")
    }

    @Test func rendersLikeForContainsAndStartsWith() {
        #expect(FilterBuilder.render(condition("email", .contains, "berry"), dialect: dialect)
            == "\"email\" LIKE '%berry%'")
        #expect(FilterBuilder.render(condition("email", .startsWith, "a"), dialect: dialect)
            == "\"email\" LIKE 'a%'")
    }

    @Test func nullOperatorsNeedNoValue() {
        #expect(FilterBuilder.render(condition("deleted_at", .isNull), dialect: dialect)
            == "\"deleted_at\" IS NULL")
        #expect(FilterBuilder.render(condition("deleted_at", .isNotNull), dialect: dialect)
            == "\"deleted_at\" IS NOT NULL")
        #expect(FilterBuilder.Operator.isNull.needsValue == false)
        #expect(FilterBuilder.Operator.equals.needsValue == true)
    }

    @Test func escapesSingleQuotesInValues() {
        #expect(FilterBuilder.render(condition("note", .equals, "O'Brien"), dialect: dialect)
            == "\"note\" = 'O''Brien'")
    }

    /// On MySQL a value with a backslash takes the dialect's
    /// mode-independent literal, so it cannot end the string early.
    @Test func usesTheDialectStringLiteral() {
        let mysql = MySQLDriver.dialect
        #expect(FilterBuilder.render(condition("path", .equals, #"C:\"#), dialect: mysql)
            == "`path` = _utf8mb4 X'433a5c'")
        #expect(FilterBuilder.render(condition("path", .startsWith, #"a\"#), dialect: mysql)
            == "`path` LIKE _utf8mb4 X'615c25'")
        #expect(FilterBuilder.render(condition("name", .contains, "O'B"), dialect: mysql)
            == "`name` LIKE '%O''B%'")
    }

    @Test func skipsIncompleteConditions() {
        // Empty value on a value operator → dropped; empty column → dropped.
        #expect(FilterBuilder.render(condition("age", .equals, ""), dialect: dialect) == nil)
        #expect(FilterBuilder.render(condition("", .isNull), dialect: dialect) == nil)
    }

    @Test func joinsValidConditionsWithAnd() {
        let clause = FilterBuilder.whereClause([
            condition("age", .greater, "18"),
            condition("name", .equals, ""),        // dropped
            condition("active", .isNull),
        ], dialect: dialect)
        #expect(clause == "\"age\" > '18' AND \"active\" IS NULL")
    }
}
