import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLServer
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
            == "\"email\" LIKE '%berry%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("email", .startsWith, "a"), dialect: dialect)
            == "\"email\" LIKE 'a%' ESCAPE '!'")
    }

    /// The typed value matches as text: `%`, `_` and the escape character
    /// itself are escaped, and the explicit `ESCAPE` names the character on
    /// every engine and in every MySQL `sql_mode`.
    @Test func likeEscapesWildcardsInTheValue() {
        #expect(FilterBuilder.render(condition("code", .contains, "50%_off!"), dialect: dialect)
            == "\"code\" LIKE '%50!%!_off!!%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("code", .startsWith, "a_b"), dialect: dialect)
            == "\"code\" LIKE 'a!_b%' ESCAPE '!'")
        // `[` is a wildcard only on SQL Server.
        #expect(FilterBuilder.render(condition("code", .contains, "[a]"), dialect: dialect)
            == "\"code\" LIKE '%[a]%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("code", .contains, "[a]_"), dialect: SQLServerDriver.dialect)
            == "[code] LIKE '%![a]!_%' ESCAPE '!'")
    }

    /// A `%` followed by a combining mark is one `Character`; the `%` is
    /// still escaped. Compared as UTF-8 bytes, since `String` equality
    /// treats canonically equivalent spellings as equal.
    @Test func likeEscapesAWildcardBeforeACombiningMark() throws {
        let sql = try #require(FilterBuilder.render(condition("v", .startsWith, "%\u{0301}"), dialect: dialect))
        #expect(Array(sql.utf8) == Array("\"v\" LIKE '!%\u{0301}%' ESCAPE '!'".utf8))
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
    /// mode-independent literal, so it cannot end the string early. In a
    /// LIKE pattern the backslash is an ordinary character, since `!` is the
    /// escape character.
    @Test func usesTheDialectStringLiteral() {
        let mysql = MySQLDriver.dialect
        #expect(FilterBuilder.render(condition("path", .equals, #"C:\"#), dialect: mysql)
            == "`path` = _utf8mb4 X'433a5c'")
        #expect(FilterBuilder.render(condition("path", .startsWith, #"a\%"#), dialect: mysql)
            == "`path` LIKE _utf8mb4 X'615c212525' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("name", .contains, "O'B_"), dialect: mysql)
            == "`name` LIKE '%O''B!_%' ESCAPE '!'")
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
