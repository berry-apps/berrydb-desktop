import BerryDriverKit
import Testing

@testable import BerryDriverSQLServer

@Suite("Calls of SQL Server with values")
struct SQLServerCallTests {
    private let parameters = [
        TypedParameter(name: "@id", type: .integer, value: .int(5)),
        TypedParameter(name: "@name", type: .text, value: .text("")),
        TypedParameter(name: "@price", type: .decimal, value: .text("12.50")),
        TypedParameter(name: "@at", type: .timestamp, value: .text("2026-12-31 10:00:00+07:00")),
        TypedParameter(name: "@none", type: .date, value: .null),
    ]

    @Test func eachParameterIsDeclaredWithItsType() {
        #expect(parameters.map { SQLServerCall.declaration(of: $0) } == [
            "@id bigint", "@name nvarchar(4000) = N''", "@price decimal(4, 2)", "@at datetimeoffset", "@none date",
        ])
        let long = TypedParameter(name: "@long", type: .text, value: .text(String(repeating: "a", count: 4001)))
        #expect(SQLServerCall.declaration(of: long) == "@long nvarchar(max)")
    }

    @Test func aPlannedStatementHasNoValue() {
        #expect(SQLServerCall.planned("SELECT @id, @name", declaring: Array(parameters.prefix(2)))
            == "DECLARE @id bigint, @name nvarchar(4000); SELECT @id, @name")
        #expect(SQLServerCall.planned("SELECT 1", declaring: []) == "SELECT 1")
    }
}
