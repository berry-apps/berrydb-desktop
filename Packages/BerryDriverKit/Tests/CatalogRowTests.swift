import BerryDriverKit
import Testing

/// Rows of a server's catalog, which are read by position.
@Suite("Catalog rows")
struct CatalogRowTests {
    @Test func rowsWithTheColumnsAskedForAreHandedOn() throws {
        let rows: [[BerryValue]] = [[.int(1), .null], [.int(2), .text("a"), .null]]
        #expect(try rows.requiring(columns: 2) == rows)
        let none: [[BerryValue]] = []
        #expect(try none.requiring(columns: 2).isEmpty)
    }

    @Test(arguments: [0, 1])
    func oneShorterRowIsAnError(count: Int) {
        let rows: [[BerryValue]] = [[.int(1), .null], Array(repeating: .null, count: count)]
        let error = #expect(throws: DriverError.self) { try rows.requiring(columns: 2) }
        #expect(error?.errorDescription == DriverError.incompleteCatalogAnswer.errorDescription)
    }

    @Test func aPositionOutsideTheListIsNothing() {
        let list = ["a", "b"]
        #expect([BerryValue.int(1)].item(0, of: list) == "b")
        for place in [-1, 2, Int64.min, .max] { #expect([BerryValue.int(place)].item(0, of: list) == nil) }
        #expect([BerryValue.text("1")].item(0, of: list) == nil)
        #expect([BerryValue]().item(0, of: list) == nil)
    }
}
