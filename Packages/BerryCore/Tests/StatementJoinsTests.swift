import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Joins of a statement")
struct StatementJoinsTests {
    private static let names = TableNames(
        ["customers", "orders", "items"].map { SchemaObject(kind: .table, name: $0, database: "public") }, defaultSchema: "public"
    )

    private func read(_ sql: String) -> Set<String> {
        Set(StatementJoins(in: sql, among: Self.names, driver: .postgres).pairs.map { pair in
            [pair.0, pair.1].map { "\($0.table.name).\($0.column)" }.sorted().joined(separator: " = ")
        })
    }

    @Test func aliasesAndNamesAreFollowed() {
        #expect(read("SELECT * FROM orders o JOIN customers AS c ON c.id = o.customer_id") == ["customers.id = orders.customer_id"])
        #expect(read(#"SELECT * FROM orders, "items" WHERE public.orders.id = items."orderId" AND orders.id = 3"#) == ["items.orderId = orders.id"])
        #expect(read("SELECT * FROM orders JOIN items USING (order_id, region)") == ["items.order_id = orders.order_id", "items.region = orders.region"])
        #expect(read("SELECT * FROM orders a JOIN orders b ON a.parent = b.id") == ["orders.id = orders.parent"])
    }

    @Test(arguments: [
        "SELECT * FROM orders o JOIN customers c ON c.id = customer_id",
        "SELECT * FROM orders o JOIN customers c ON c.id = o.customer_id + 1",
        "SELECT * FROM orders o JOIN customers c ON c.id <> o.customer_id",
        "SELECT * FROM orders o JOIN customers c ON 2 * c.id = o.customer_id",
        "UPDATE orders SET customer = customers.name FROM customers",
        "UPDATE orders o SET o.note = o.name",
        "SELECT * FROM (SELECT * FROM orders) o JOIN customers c ON c.id = o.customer_id",
        "SELECT * FROM orders x WHERE x.id IN (SELECT 1 FROM customers x WHERE x.id = x.y)",
        "SELECT * FROM nowhere n JOIN customers c ON c.id = n.customer_id",
        "SELECT * FROM orders o -- JOIN customers c ON c.id = o.customer_id",
        "SELECT * FROM orders JOIN items ON true JOIN customers USING (id)",
        "SELECT 'a.b = c.d'",
    ])
    func whatIsNoPlainJoinIsLeftOut(sql: String) {
        #expect(read(sql).isEmpty)
    }
}
