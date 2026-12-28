import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryGraph
import Testing

@Suite("Joins of the statements of a history")
struct DiagramJoinTests {
    @Test func aStatementCountsOnceHoweverOftenItRan() {
        func side(_ table: String, _ column: String) -> DiagramJoin.Side { .init(table: TableRef(name: table), column: column) }
        let names = TableNames(["orders", "order_items"].map { SchemaObject(kind: .table, name: $0) }, defaultSchema: nil)
        let join = "SELECT * FROM orders o JOIN order_items i ON i.order_id = o.id"
        let counts = DiagramJoin.counts(in: [join, join, join + " WHERE o.id = 1", "SELECT 1"], among: names, driver: .postgres)
        #expect(counts == [DiagramJoin(side("order_items", "order_id"), side("orders", "id")): 2])
    }
}
