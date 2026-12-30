import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Schema facts of MySQL")
struct SchemaFactsTests {
    @Test func anEmptyInnoDBTableHasZeroRows() throws {
        let answer = ActivityRows(
            columns: ["table_schema", "table_name", "table_rows", "bytes", "storage", "largest_size", "version"],
            rows: [[.text("shop"), .text("orders"), .int(0), .int(16_384), .text("InnoDB"), .int(0), .text("8.4.13")]]
        )
        var table = SchemaFacts.Table()
        table.take(try #require(answer.records.first), isCounted: false)
        #expect(table == SchemaFacts.Table(rows: 0, bytes: 16_384, storage: "InnoDB"))
    }

    /// Without one of them 0 rows would pass for a number.
    @Test(arguments: [.mysql, .mariadb] as [KeptPlan.Engine])
    func theQueryReadsWhatTellsATableThatDoesNotOpen(engine: KeptPlan.Engine) throws {
        let session = Session(
            id: UUID(), profileID: nil, config: ConnectionConfig(driver: .mysql, name: "Shop", database: "shop"),
            connection: RecordedConnection(), capabilities: Capabilities(), dialect: MySQLDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        let queries = SchemaFactQueries(tables: [TableRef(database: "shop", name: "orders")], session: session, engine: engine)
        let sizes = try #require(queries.sizes.first)
        for column in ["ENGINE AS storage", "MAX_DATA_LENGTH AS largest_size", "VERSION() AS version"] {
            #expect(sizes.contains(column), "\(column)")
        }
    }
}
