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
            [DiagramJoin(side("order_items", "order_id"), side("orders", "id"))]: [0, 2],
            [DiagramJoin(side("orders", "customer_id"), side("customers", "id"))]: [3],
        ])
    }

    /// Each alone as well, for a key of one column.
    @Test func joinsOfOneConditionAreAlsoThereAsAWhole() {
        func join(_ column: String, _ key: String) -> DiagramJoin {
            DiagramJoin(.init(table: TableRef(name: "orders"), column: column), .init(table: TableRef(name: "customers"), column: key))
        }
        let names = TableNames(["orders", "customers"].map { SchemaObject(kind: .table, name: $0) }, defaultSchema: nil)
        let places = DiagramJoin.places(in: [
            "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant AND c.id = o.buyer",
            "SELECT 1 FROM orders o JOIN customers c ON c.tenant = o.tenant JOIN customers b ON b.id = o.buyer",
        ], among: names, driver: .postgres)
        let tenant = join("tenant", "tenant"), buyer = join("buyer", "id")
        #expect(places == [[tenant]: [0, 1], [buyer]: [0, 1], [tenant, buyer]: [0]])
    }

    /// From the query of a view, and from the whole statement that made it
    /// (`ViewStatement`).
    @Test(arguments: [(.postgres, "app", ""), (.sqlite, nil, "CREATE VIEW v AS ")] as [(SchemaSnapshot.Engine, String?, String)])
    func joinsOfViewsAreEvidence(engine: SchemaSnapshot.Engine, schema: String?, head: String) throws {
        func name(_ table: String) -> String { (schema.map { $0 + "." } ?? "") + table }
        func side(_ table: String, _ column: String) -> DiagramJoin.Side {
            .init(table: TableRef(database: schema, name: table), column: column)
        }
        let join = "SELECT o.id FROM \(name("orders")) o JOIN \(name("customers")) c ON ((c.id = o.buyer))"
        let snapshot = Compared.snapshot(engine, [
            Compared.view("open_orders", in: schema, head + join), Compared.view("late_orders", in: schema, head + join + " WHERE o.late"),
            // Its text was not given, and the other one joins nothing.
            Compared.view("hidden", in: schema, nil), Compared.view("all_orders", in: schema, head + "SELECT id FROM \(name("orders"))"),
            Compared.table("customers", in: schema, [Compared.column("id", key: true)]),
            Compared.table("orders", in: schema, [Compared.column("id", key: true), Compared.column("buyer")]),
        ])
        let views = snapshot.joinsOfViews
        #expect(views == [[DiagramJoin(side("orders", "buyer"), side("customers", "id"))]: [name("late_orders"), name("open_orders")]])
        let found = try LikelyRelationships.find(in: GraphReader.StoredDiagram(of: snapshot).model, views: views)
        #expect(found.map(\.constraint.source.name) == ["orders"])
        #expect(found.first?.evidence == DiagramEvidence(matchesName: false, views: [name("late_orders"), name("open_orders")]))
    }

    /// The text does not say which of the two it reads.
    @Test func aNameThatTwoSchemasHaveIsNoEvidence() {
        let id = Compared.column("id", key: true)
        let snapshot = Compared.snapshot(.sqlserver, [
            Compared.table("customers", in: "a", [id]), Compared.table("customers", in: "b", [id]),
            Compared.table("orders", in: "a", [id, Compared.column("buyer")]),
            Compared.view("v", in: "a", "CREATE VIEW a.v AS SELECT o.id FROM orders o JOIN customers c ON c.id = o.buyer"),
        ])
        #expect(snapshot.joinsOfViews.isEmpty)
    }

    /// The name can mean the view, which has no key that a row refers to.
    @Test func aNameThatAViewHasTooCountsOnlyWithItsSchema() {
        func joins(_ name: String) -> [Set<DiagramJoin>: [String]] {
            Compared.snapshot(.sqlserver, [
                Compared.table("customers", in: "crm", [Compared.column("id", key: true)]), Compared.view("customers", in: "dbo", nil),
                Compared.table("orders", in: "dbo", [Compared.column("id", key: true), Compared.column("buyer")]),
                Compared.view("v", in: "dbo", "CREATE VIEW dbo.v AS SELECT o.id FROM orders o JOIN \(name) c ON c.id = o.buyer"),
            ]).joinsOfViews
        }
        func side(_ schema: String, _ table: String, _ column: String) -> DiagramJoin.Side {
            .init(table: TableRef(database: schema, name: table), column: column)
        }
        #expect(joins("customers").isEmpty && joins("dbo.customers").isEmpty)
        #expect(joins("crm.customers") == [[DiagramJoin(side("dbo", "orders", "buyer"), side("crm", "customers", "id"))]: ["dbo.v"]])
    }
}
