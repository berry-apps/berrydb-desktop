import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Joins of a statement")
struct StatementJoinsTests {
    private static let names = TableNames(
        ["customers", "orders", "items"].map { SchemaObject(kind: .table, name: $0, database: "public") }, defaultSchema: "public"
    )

    private func texts(_ pairs: [(StatementJoins.Side, StatementJoins.Side)]) -> Set<String> {
        Set(pairs.map { pair in
            [pair.0, pair.1].map { "\($0.table.name).\($0.column)" }.sorted().joined(separator: " = ")
        })
    }

    private func read(_ sql: String) -> Set<String> { texts(StatementJoins(in: sql, among: Self.names, driver: .postgres).pairs) }

    private func together(_ sql: String, _ driver: DriverID = .postgres) -> Set<Set<String>> {
        Set(StatementJoins(in: sql, among: Self.names, driver: driver).together.map(texts))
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

    // MARK: What one condition has together

    private static let whole: Set<Set<String>> = [["customers.tenant = orders.tenant", "customers.id = orders.buyer"]]

    @Test(arguments: [
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer",
        "SELECT * FROM orders o LEFT JOIN customers c ON c.tenant = o.tenant AND o.buyer = c.id LEFT JOIN items i ON i.id = o.item",
        "SELECT * FROM orders o, customers c WHERE c.tenant = o.tenant AND c.id = o.buyer ORDER BY o.id",
        "SELECT * FROM orders o, customers c WHERE c.tenant = o.tenant AND c.id = o.buyer LIMIT 5;",
        // As PostgreSQL and MySQL write the query of a view.
        "SELECT o.id FROM (public.orders o LEFT JOIN public.customers c ON (((c.tenant = o.tenant) AND (c.id = o.buyer)))) WHERE (o.id > 1)",
        #"SELECT 1 FROM ("orders" "o" JOIN "customers" "c" ON((("o"."tenant" = "c"."tenant") AND ("c"."id" = "o"."buyer"))))"#,
        // The others have to hold as well.
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND (o.state = 1 OR o.state = 2) AND c.id = o.buyer",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND o.at BETWEEN 1 AND 2 AND NOT c.gone AND c.id = o.buyer",
        // A row that is looked for, and each query of a UNION for itself.
        "SELECT * FROM orders o WHERE NOT EXISTS (SELECT 1 FROM customers c WHERE c.tenant = o.tenant AND c.id = o.buyer)",
        "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer UNION SELECT 1 FROM items",
        "CREATE VIEW v AS SELECT 1 AS n FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer",
    ])
    func onePairOfSourcesInOneConditionIsOneJoin(sql: String) {
        #expect(together(sql) == Self.whole)
        #expect(read(sql).isSuperset(of: ["customers.tenant = orders.tenant", "customers.id = orders.buyer"]))
    }

    @Test func aViewOfSQLServerIsOneStatement() {
        let query = "SELECT o.id FROM [orders] o INNER JOIN [customers] c ON c.tenant = o.tenant AND c.id = o.buyer"
        #expect(together("CREATE VIEW dbo.v AS " + query, .sqlserver) == Self.whole)
        #expect(together("WITH old AS (SELECT 1 AS n) " + query + " OPTION (RECOMPILE)", .sqlserver) == Self.whole)
    }

    @Test func eachAliasHasAJoinOfItsOwn() {
        #expect(together("""
            SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer
            JOIN customers p ON p.tenant = o.tenant AND p.id = o.payer
            """) == [["customers.tenant = orders.tenant", "customers.id = orders.buyer"], ["customers.tenant = orders.tenant", "customers.id = orders.payer"]])
    }

    @Test func columnsInUsingAreOneJoin() {
        #expect(together("SELECT * FROM orders JOIN items USING (order_id, region)") == [["items.order_id = orders.order_id", "items.region = orders.region"]])
        #expect(together("SELECT * FROM orders JOIN items USING (order_id)").isEmpty)
    }

    /// Each has both pairs, and no two rows that they are both about.
    @Test(arguments: [
        // Two aliases of one table, in two conditions and in one.
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant JOIN customers b ON b.id = o.buyer",
        "SELECT * FROM orders o, customers c, customers b WHERE c.tenant = o.tenant AND b.id = o.buyer",
        #"SELECT * FROM orders o, customers c, customers "C" WHERE c.tenant = o.tenant AND "C".id = o.buyer"#,
        // One of them is enough.
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant OR c.id = o.buyer",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer OR o.id = 1",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer AND LEFT(o.note, 1) = 'x' OR o.id = 1",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND (c.id = o.buyer OR c.id = o.payer)",
        "SELECT * FROM orders o JOIN customers c ON NOT (c.tenant = o.tenant AND c.id = o.buyer)",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND CASE WHEN o.id = 1 AND c.id = o.buyer AND o.id = 2 THEN 1 END = 1",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND o.at BETWEEN 1 AND c.id = o.buyer",
        // Two queries, and a condition of its own for each pair.
        "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant UNION SELECT 1 FROM orders o JOIN customers c ON c.id = o.buyer",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant WHERE c.id = o.buyer",
        "SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND o.id IN (SELECT 1 FROM customers c WHERE c.id = o.buyer)",
        // Several statements.
        "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant; SELECT 1 FROM orders o JOIN customers c ON c.id = o.buyer",
    ])
    func pairsOfOneTextCanBeOfDifferentRows(sql: String) {
        #expect(read(sql).isSuperset(of: ["customers.tenant = orders.tenant", "customers.id = orders.buyer"]))
        #expect(together(sql).isEmpty)
    }

    /// Also without a semicolon, as SQL Server takes it.
    @Test func aBatchSaysNothingAboutPairs() {
        let query = "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer"
        #expect(together(query, .sqlserver) == Self.whole)
        #expect(together(query + " " + query, .sqlserver).isEmpty && together(query + "; " + query).isEmpty)
    }

    /// `||` joins two conditions there.
    @Test func anOrOfMySQL() {
        #expect(together("SELECT * FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer || o.id = 1", .mysql).isEmpty)
    }
}
