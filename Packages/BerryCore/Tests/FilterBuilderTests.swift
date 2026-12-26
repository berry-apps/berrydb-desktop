import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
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

    /// In the zone the column is shown in, whatever that of the session is.
    @Test func aTimeIsComparedAsTheGridShowsIt() {
        func render(_ value: String, _ type: String, _ driver: DriverID, _ dialect: any SQLDialect) -> String? {
            let input = ColumnInput(catalogType: type, driver: driver, isNullable: true)
            return FilterBuilder.render(condition("at", .less, value), dialect: dialect, input: input)
        }
        let postgres = PostgresDriver.dialect, sqlServer = SQLServerDriver.dialect
        let moment = "timestamp with time zone", local = "timestamp without time zone"
        #expect(render("2024-03-04 10:00", moment, .postgres, postgres) == "\"at\" < '2024-03-04T10:00:00+00:00'")
        #expect(render("2024-03-04T10:00:00.000Z", moment, .postgres, postgres) == "\"at\" < '2024-03-04T10:00:00+00:00'")
        #expect(render("2024-03-04 10:00+07", moment, .postgres, postgres) == "\"at\" < '2024-03-04T10:00:00+07:00'")
        #expect(render("2024-03-04T10:00:00.500", local, .postgres, postgres) == "\"at\" < '2024-03-04T10:00:00.5'")
        let offset = render("2024-03-04 10:00:00-03:30", "datetimeoffset(7)", .sqlserver, sqlServer)
        #expect(offset?.hasSuffix("'2024-03-04T10:00:00-03:30'") == true)
        #expect(render("2024-3-4", "date", .postgres, postgres) == "\"at\" < '2024-03-04'")
        #expect(render("007", "integer", .postgres, postgres) == "\"at\" < '007'")
    }

    /// The end of a day is often written with more digits than the column
    /// keeps. MySQL and PostgreSQL compare with all of them.
    @Test func theEndOfADayIsComparedWithItsDigits() throws {
        let mysql = MySQLDriver.dialect, postgres = PostgresDriver.dialect
        let end = "2024-03-04 23:59:59.999"
        let cases: [(value: String, type: String, driver: DriverID, dialect: any SQLDialect, inUTC: Bool, expected: String)] = [
            (end, "datetime", .mysql, mysql, false, "`at` <= '2024-03-04T23:59:59.999'"),
            (end, "timestamp", .mysql, mysql, false, "`at` <= '2024-03-04T23:59:59.999'"),
            (end, "timestamp", .mysql, mysql, true,
             "`at` <= CONVERT_TZ(TIMESTAMP'2024-03-04 23:59:59.999', '+00:00', @@SESSION.time_zone)"),
            (end, "timestamp(0) without time zone", .postgres, postgres, false, "\"at\" <= '2024-03-04T23:59:59.999'"),
            ("23:59:59.999", "time", .mysql, mysql, false, "`at` <= '23:59:59.999'"),
        ]
        for (value, type, driver, dialect, inUTC, expected) in cases {
            let column = ColumnInput(catalogType: type, driver: driver, isNullable: true)
            let input = inUTC ? column.shownInUTC : column
            let typed = condition("at", .lessOrEqual, value)
            #expect(FilterBuilder.refusal(of: typed, input: input) == nil, "\(type)")
            #expect(FilterBuilder.render(typed, dialect: dialect, input: input) == expected, "\(type)")
            // A value that is stored still has to fit.
            #expect(throws: CellInput.Refusal.tooPrecise(0)) { try column.entered(value) }
        }
    }

    /// Every stored value is before 2040 or after the start of 1970, and
    /// MariaDB stores some that are later.
    @Test func aTimestampIsComparedWithADayItCannotStore() {
        let column = ColumnInput(catalogType: "timestamp", driver: .mysql, isNullable: true)
        let cases: [(value: String, inUTC: Bool, expected: String)] = [
            ("2040-01-01", true, "CONVERT_TZ(TIMESTAMP'2040-01-01 00:00:00', '+00:00', @@SESSION.time_zone)"),
            ("1970-01-01", true, "TIMESTAMP'1969-12-30 00:00:00'"), ("2200-01-01", true, "TIMESTAMP'9999-12-31 00:00:00'"),
            ("2040-01-01", false, "'2040-01-01T00:00:00'"), ("1970-01-01", false, "'1970-01-01T00:00:00'"),
        ]
        for (value, inUTC, expected) in cases {
            let typed = condition("at", .less, value)
            let written = FilterBuilder.render(typed, dialect: MySQLDriver.dialect, input: inUTC ? column.shownInUTC : column)
            #expect(written == "`at` < \(expected)", "\(value) \(inUTC)")
            #expect(throws: CellInput.Refusal.outOfRange("1970-01-02", "2038-01-18")) { try column.entered(value) }
        }
    }

    /// SQL Server rounds such a text up to the next day, and read others by
    /// the language of the login.
    @Test func aTimeTheServerWouldChangeIsNotSent() {
        let cases: [(value: String, type: String, driver: DriverID, refusal: CellInput.Refusal)] = [
            ("2024-03-04 23:59:59", "smalldatetime", .sqlserver, .tooPreciseForMinutes),
            ("2024-03-04 23:59:59.999", "datetime", .sqlserver, .betweenTicks),
            ("2024-03-04 23:59:59.999", "datetime2(0)", .sqlserver, .tooPrecise(0)),
            ("2024-03-04 23:59:59.9999999", "timestamp", .mysql, .tooPrecise(6)),
            ("yesterday", "timestamp with time zone", .postgres, .notTemporal(example: "2025-01-31 14:30:00+07:00")),
        ]
        for (value, type, driver, refusal) in cases {
            let input = ColumnInput(catalogType: type, driver: driver, isNullable: true)
            let typed = condition("at", .lessOrEqual, value)
            #expect(FilterBuilder.refusal(of: typed, input: input) == refusal, "\(value)")
            #expect(FilterBuilder.render(typed, dialect: dialect, input: input) == nil, "\(value)")
            #expect(FilterBuilder.refusal(of: condition("at", .contains, value), input: input) == nil)
            #expect(FilterBuilder.refusal(of: condition("at", .isNull, value), input: input) == nil)
            #expect(FilterBuilder.refusal(of: typed, input: nil) == nil)
        }
        let number = ColumnInput(catalogType: "integer", driver: .postgres, isNullable: true)
        #expect(FilterBuilder.refusal(of: condition("n", .equals, "x"), input: number) == nil)
    }

    @Test func aWordForADayIsLeftToTheWhereField() {
        func isWord(_ value: String, _ type: String, _ driver: DriverID) -> Bool {
            let input = ColumnInput(catalogType: type, driver: driver, isNullable: true)
            let typed = condition("at", .greaterOrEqual, value)
            return FilterBuilder.isWordForDay(typed, input: input) && FilterBuilder.refusal(of: typed, input: input) != nil
        }
        #expect(isWord("yesterday", "timestamp with time zone", .postgres) && isWord(" Today ", "date", .postgres))
        #expect(!isWord("tuesday", "date", .postgres) && !isWord("today", "time without time zone", .postgres))
        #expect(!isWord("today", "datetime", .mysql) && !isWord("today", "text", .postgres))
    }

    @Test func theTextOfAMomentIsNotMatched() {
        func offers(_ type: String, _ driver: DriverID, inUTC: Bool = false) -> Bool {
            let input = ColumnInput(catalogType: type, driver: driver, isNullable: true)
            return FilterBuilder.Operator.offered(for: inUTC ? input.shownInUTC : input).contains(.contains)
        }
        #expect(!offers("timestamp with time zone", .postgres) && !offers("timestamp", .mysql, inUTC: true))
        #expect(offers("timestamp", .mysql) && offers("datetime", .mysql, inUTC: true) && offers("text", .postgres))
        #expect(FilterBuilder.Operator.offered(for: nil) == FilterBuilder.Operator.allCases)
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
    }

    /// PostgreSQL and SQLite have no wildcard but `%` and `_`, so `[` and `^`
    /// stay as typed.
    @Test func postgresAndSQLiteEscapeWithTheEscapeClause() {
        #expect(FilterBuilder.render(condition("code", .contains, "50%_off!"), dialect: PostgresDriver.dialect)
            == "\"code\" LIKE '%50!%!_off!!%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("code", .startsWith, "[a]^"), dialect: PostgresDriver.dialect)
            == "\"code\" LIKE '[a]^%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("code", .contains, "50%_off!"), dialect: SQLiteDialect())
            == "\"code\" LIKE '%50!%!_off!!%' ESCAPE '!'")
        #expect(FilterBuilder.render(condition("code", .startsWith, "[a]^"), dialect: SQLiteDialect())
            == "\"code\" LIKE '[a]^%' ESCAPE '!'")
    }

    /// Azure Synapse Analytics connects through the SQL Server dialect and
    /// accepts no `ESCAPE` clause, so SQL Server wraps each of `%`, `_` and
    /// `[` in brackets instead. `]` and `^` are ordinary outside a bracket
    /// set, and `!` is no escape character there, so all three stay as
    /// typed.
    @Test func sqlServerEscapesWildcardsWithBrackets() {
        let sqlServer = SQLServerDriver.dialect
        #expect(FilterBuilder.render(condition("code", .contains, "[a]_"), dialect: sqlServer)
            == "[code] LIKE '%[[]a][_]%'")
        #expect(FilterBuilder.render(condition("code", .contains, "50%_off!"), dialect: sqlServer)
            == "[code] LIKE '%50[%][_]off!%'")
        #expect(FilterBuilder.render(condition("code", .startsWith, "%]"), dialect: sqlServer)
            == "[code] LIKE '[%]]%'")
        #expect(FilterBuilder.render(condition("code", .startsWith, "[^a"), dialect: sqlServer)
            == "[code] LIKE '[[]^a%'")
        #expect(FilterBuilder.render(condition("code", .contains, "^]"), dialect: sqlServer)
            == "[code] LIKE '%^]%'")
        #expect(FilterBuilder.render(condition("name", .contains, "O'B_"), dialect: sqlServer)
            == "[name] LIKE '%O''B[_]%'")
    }

    /// A `%` followed by a combining mark is one `Character`; the `%` is
    /// still escaped. Compared as UTF-8 bytes, since `String` equality
    /// treats canonically equivalent spellings as equal.
    @Test func likeEscapesAWildcardBeforeACombiningMark() throws {
        let sql = try #require(FilterBuilder.render(condition("v", .startsWith, "%\u{0301}"), dialect: dialect))
        #expect(Array(sql.utf8) == Array("\"v\" LIKE '!%\u{0301}%' ESCAPE '!'".utf8))
    }

    /// SQL Server's bracket set holds the wildcard together with the
    /// combining marks after it, since a mark after the closing bracket
    /// would attach to the `]`. Values outside ASCII take the `N` prefix.
    @Test(arguments: [
        ("%\u{0301}", "[v] LIKE N'[%\u{0301}]%'"),
        ("%\u{0301}\u{0302}", "[v] LIKE N'[%\u{0301}\u{0302}]%'"),
        ("_\u{0301}", "[v] LIKE N'[_\u{0301}]%'"),
        ("[\u{0301}a", "[v] LIKE N'[[\u{0301}]a%'"),
        ("a\u{0301}%", "[v] LIKE N'a\u{0301}[%]%'"),
    ])
    func sqlServerKeepsCombiningMarksInsideTheBrackets(value: String, expected: String) throws {
        let sql = try #require(
            FilterBuilder.render(condition("v", .startsWith, value), dialect: SQLServerDriver.dialect)
        )
        #expect(Array(sql.utf8) == Array(expected.utf8))
    }

    /// PartiQL for DynamoDB has no `LIKE` operator, but `contains` and
    /// `begins_with`, which take the typed text itself: nothing in it is a
    /// wildcard, so only the quote is escaped.
    @Test func partiQLContainsDoesNotUseLike() {
        let partiQL = DynamoDBDriver.dialect
        #expect(FilterBuilder.render(condition("code", .contains, "50%_off!"), dialect: partiQL)
            == "contains(\"code\", '50%_off!')")
        #expect(FilterBuilder.render(condition("code", .startsWith, #"[a]\"#), dialect: partiQL)
            == #"begins_with("code", '[a]\')"#)
        #expect(FilterBuilder.render(condition("name", .contains, "O'Brien"), dialect: partiQL)
            == "contains(\"name\", 'O''Brien')")
        #expect(FilterBuilder.render(condition("na\"me", .equals, "50%"), dialect: partiQL)
            == "\"na\"\"me\" = '50%'")
    }

    /// Without the `N`, SQL Server replaces the characters outside the code
    /// page of the database's collation before it compares.
    @Test func sqlServerValueHasNPrefix() {
        let sqlServer = SQLServerDriver.dialect
        #expect(FilterBuilder.render(condition("name", .equals, "Đặng"), dialect: sqlServer) == "[name] = N'Đặng'")
        #expect(FilterBuilder.render(condition("name", .contains, "Đặng_"), dialect: sqlServer)
            == "[name] LIKE N'%Đặng[_]%'")
        #expect(FilterBuilder.render(condition("name", .equals, "Dang"), dialect: sqlServer) == "[name] = 'Dang'")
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
