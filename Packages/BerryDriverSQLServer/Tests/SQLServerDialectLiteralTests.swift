import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// T-SQL types a string literal without the `N` prefix in the code page of
/// the database's collation, so every string the dialect writes carries it
/// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
/// The cases go through `SQLServerDriver.dialect`, an `any SQLDialect`, as
/// grid edits, CSV import and SQL export hold it: a `stringLiteral` that only
/// shadowed the protocol extension would pass on the concrete type and still
/// be skipped there.
@Suite("SQL Server dialect literals")
struct SQLServerDialectLiteralTests {
    private let dialect = SQLServerDriver.dialect

    @Test func textLiteralIsUnicode() {
        #expect(dialect.literal(.text("Văn")) == "N'Văn'")
    }

    @Test func quoteInTextIsDoubledInsideTheUnicodeLiteral() {
        #expect(dialect.literal(.text("it's")) == "N'it''s'")
        #expect(dialect.stringLiteral("'") == "N''''")
    }

    @Test func everyQuotedValueIsUnicode() throws {
        let uuid = try #require(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))
        #expect(dialect.literal(.json(#"{"tên":"Ấn"}"#)) == #"N'{"tên":"Ấn"}'"#)
        #expect(dialect.literal(.uuid(uuid)) == "N'6f9619ff-8b86-d011-b42d-00c04fc964ff'")
        #expect(dialect.literal(.date(DateComponents(year: 2024, month: 2, day: 29))) == "N'2024-02-29'")
        #expect(dialect.literal(.decimal("1--")) == "N'1--'")
    }

    @Test func unquotedValuesKeepTheirForm() {
        #expect(dialect.literal(.null) == "NULL")
        #expect(dialect.literal(.int(42)) == "42")
        #expect(dialect.literal(.decimal("12.50")) == "12.50")
        #expect(dialect.literal(.bytes(Data([0xDE, 0xAD]))) == "0xdead")
    }

    @Test func loginStatementsCarryAUnicodePassword() {
        #expect(
            dialect.createUserSQL(username: "u", password: "Mật'khẩu", host: nil)
                == "CREATE LOGIN [u] WITH PASSWORD = N'Mật''khẩu'"
        )
        #expect(
            dialect.alterUserPasswordSQL(username: "u", password: "Mật'khẩu", host: nil)
                == "ALTER LOGIN [u] WITH PASSWORD = N'Mật''khẩu'"
        )
        #expect(dialect.listGrantsSQL(for: "Ấn", host: nil)?.contains("WHERE m.name = N'Ấn'") == true)
    }
}
