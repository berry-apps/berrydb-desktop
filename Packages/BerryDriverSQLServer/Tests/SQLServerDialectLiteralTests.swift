import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// T-SQL types a string literal without the `N` prefix in the code page of
/// the database's collation, so text with a character outside ASCII carries
/// the prefix
/// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
/// ASCII text stays a plain literal: every code page holds ASCII, and an
/// `nvarchar` constant compared with a `varchar` column converts the column,
/// which costs the column's index seek under a SQL collation; the doc
/// comment of `SQLServerDialect.stringLiteral` links the evidence. The cases go
/// through `SQLServerDriver.dialect`, an `any SQLDialect`, as grid edits, CSV
/// import and SQL export hold it: a `stringLiteral` that only shadowed the
/// protocol extension would pass on the concrete type and still be skipped
/// there.
@Suite("SQL Server dialect literals")
struct SQLServerDialectLiteralTests {
    private let dialect = SQLServerDriver.dialect

    @Test func textOutsideASCIIIsUnicode() {
        #expect(dialect.literal(.text("Văn")) == "N'Văn'")
        #expect(dialect.literal(.text("café")) == "N'café'")
        #expect(dialect.literal(.json(#"{"tên":"Ấn"}"#)) == #"N'{"tên":"Ấn"}'"#)
    }

    @Test func asciiTextIsAPlainLiteral() {
        #expect(dialect.literal(.text("Van")) == "'Van'")
        #expect(dialect.literal(.text("")) == "''")
        #expect(dialect.literal(.json(#"{"id":1}"#)) == #"'{"id":1}'"#)
    }

    @Test func quoteIsDoubledWithOrWithoutThePrefix() {
        #expect(dialect.literal(.text("it's")) == "'it''s'")
        #expect(dialect.stringLiteral("'") == "''''")
        #expect(dialect.literal(.text("Ấn's")) == "N'Ấn''s'")
    }

    /// A quote followed by a combining mark is one `Character`, which does
    /// not equal `'`; the quote is still doubled, and the mark, outside
    /// ASCII, still adds the prefix. Compared as UTF-8 bytes, since
    /// `String` equality treats canonically equivalent spellings as equal.
    @Test func quoteBeforeACombiningMarkIsDoubled() throws {
        let value = "x'\u{0301}y"
        let expected = "N'x''\u{0301}y'"
        #expect(Array(dialect.stringLiteral(value).utf8) == Array(expected.utf8))
        #expect(Array(dialect.literal(.text(value)).utf8) == Array(expected.utf8))
        #expect(Array(dialect.stringLiteral("\u{0301}").utf8) == Array("N'\u{0301}'".utf8))
        let login = try #require(dialect.createUserSQL(username: "u", password: "p'\u{0301}", host: nil))
        #expect(Array(login.utf8) == Array("CREATE LOGIN [u] WITH PASSWORD = N'p''\u{0301}'".utf8))
    }

    @Test func quotedValuesOfOtherTypesArePlainLiterals() throws {
        let uuid = try #require(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        #expect(dialect.literal(.uuid(uuid)) == "'6f9619ff-8b86-d011-b42d-00c04fc964ff'")
        #expect(dialect.literal(.date(DateComponents(year: 2024, month: 2, day: 29))) == "'2024-02-29'")
        #expect(dialect.literal(.decimal("1--")) == "'1--'")
    }

    @Test func unquotedValuesKeepTheirForm() {
        #expect(dialect.literal(.null) == "NULL")
        #expect(dialect.literal(.int(42)) == "42")
        #expect(dialect.literal(.decimal("12.50")) == "12.50")
        #expect(dialect.literal(.bytes(Data([0xDE, 0xAD]))) == "0xdead")
    }

    @Test func loginPasswordIsUnicodeOnlyOutsideASCII() {
        #expect(
            dialect.createUserSQL(username: "u", password: "Mật'khẩu", host: nil)
                == "CREATE LOGIN [u] WITH PASSWORD = N'Mật''khẩu'"
        )
        #expect(
            dialect.alterUserPasswordSQL(username: "u", password: "Mật'khẩu", host: nil)
                == "ALTER LOGIN [u] WITH PASSWORD = N'Mật''khẩu'"
        )
        #expect(
            dialect.createUserSQL(username: "u", password: "Pass'w0rd", host: nil)
                == "CREATE LOGIN [u] WITH PASSWORD = 'Pass''w0rd'"
        )
        #expect(
            dialect.alterUserPasswordSQL(username: "u", password: "Pass'w0rd", host: nil)
                == "ALTER LOGIN [u] WITH PASSWORD = 'Pass''w0rd'"
        )
    }

    @Test func grantLookupNameFollowsTheSameRule() {
        #expect(dialect.listGrantsSQL(for: "Ấn", host: nil)?.contains("WHERE m.name = N'Ấn'") == true)
        #expect(dialect.listGrantsSQL(for: "app", host: nil)?.contains("WHERE m.name = 'app'") == true)
    }
}
