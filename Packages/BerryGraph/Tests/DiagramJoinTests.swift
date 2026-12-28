import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryGraph
import Testing

@Suite("Joins of statements")
struct DiagramJoinTests {
    @Test func eachJoinHasThePlacesOfItsStatements() {
        func side(_ table: String, _ column: String) -> DiagramJoin.Side { .init(table: TableRef(name: table), column: column) }
        let names = TableNames(["orders", "order_items", "customers"].map { SchemaObject(kind: .table, name: $0) }, defaultSchema: nil)
        let items = "SELECT * FROM orders o JOIN order_items i ON i.order_id = o.id"
        let places = DiagramJoin.places(in: [
            items, "SELECT 1",
            // Twice in one statement, and written the other way round.
            items + " WHERE o.id = i.order_id", "SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id",
            items + " -- " + String(repeating: "x", count: 100_000),
        ], among: names, driver: .postgres)
        #expect(places == [
            DiagramJoin(side("order_items", "order_id"), side("orders", "id")): [0, 2],
            DiagramJoin(side("orders", "customer_id"), side("customers", "id")): [3],
        ])
    }
}
