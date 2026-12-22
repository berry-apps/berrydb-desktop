import BerryDriverKit
import Testing

@testable import BerryDriverSQLServer

/// The names the introspector writes into its catalog queries, without a
/// server. `SQLServerBulkIntrospectionTests.unicodeNamesRoundTrip` runs those
/// queries on one.
@Suite("SQL Server introspector SQL")
struct SQLServerIntrospectorTests {
    /// The dialect adds the `N` itself, so a second one in front of it would
    /// be a syntax error.
    @Test func unicodeLiteralHasSinglePrefix() {
        #expect(
            SQLServerIntrospector.scopeFilter(.schemas(["dbo", "sơ'đồ"]), schemaColumn: "s.name")
                == "s.name IN ('dbo', N'sơ''đồ')"
        )
    }
}
