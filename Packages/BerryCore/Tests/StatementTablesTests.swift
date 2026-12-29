import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("Tables of a statement")
struct StatementTablesTests {
    private static let objects = [("public", "customers"), ("public", "orders"), ("public", "order_items"), ("sales", "orders"), ("public", "Tags"), ("public", "tags")]
        .map { SchemaObject(kind: .table, name: $0.1, database: $0.0) } + [SchemaObject(kind: .view, name: "open_orders", database: "public")]

    private func read(_ sql: String, _ objects: [SchemaObject] = objects, driver: DriverID = .postgres) -> StatementTables {
        StatementTables(in: sql, among: TableNames(objects, defaultSchema: "public"), driver: driver)
    }

    private func names(_ tables: StatementTables) -> [String] { tables.tables.map { ($0.database.map { $0 + "." } ?? "") + $0.name } }

    @Test func eachTableIsListedOnce() {
        let tables = read("""
        SELECT * FROM Customers c JOIN orders o ON o.customer_id = c.id
        LEFT JOIN "public"."order_items" i ON i.order_id = o.id
        WHERE o.id IN (SELECT id FROM orders)
        """)
        #expect(names(tables) == ["public.customers", "public.orders", "public.order_items"])
        #expect(tables.unknown.isEmpty)
    }

    @Test func aSchemaIsFollowed() {
        #expect(names(read("SELECT * FROM sales.orders")) == ["sales.orders"])
        #expect(names(read("SELECT * FROM shop.sales.orders")) == ["sales.orders"])
        #expect(read("SELECT * FROM hr.orders").unknown == ["hr.orders"])
    }

    @Test func theSpellingDecidesBetweenTwo() {
        #expect(names(read(#"SELECT * FROM "Tags""#)) == ["public.Tags"])
        #expect(names(read("SELECT * FROM tags")) == ["public.tags"])
    }

    @Test func aNameWithoutASchemaIsReadAsTheEngineDoes() {
        let objects = ["dbo", "public", "shop"].map { SchemaObject(kind: .table, name: "orders", database: $0) }
        func schema(_ driver: DriverID, _ database: String?) -> String? {
            StatementTables(in: "SELECT * FROM orders", among: TableNames(objects, driver: driver, database: database), driver: driver).tables.first?.database
        }
        #expect(schema(.postgres, "shop") == "public")
        #expect(schema(.sqlserver, "shop") == "dbo")
        #expect(schema(.mysql, "shop") == "shop")
        // Nothing says which of the three is meant.
        #expect(schema(.mysql, nil) == nil)
        #expect(schema(.sqlite, "shop") == nil)
    }

    @Test func whatIsNoTableIsNamed() {
        let tables = read("SELECT * FROM orders JOIN open_orders USING (id) JOIN staging s USING (id)")
        #expect(names(tables) == ["public.orders"])
        #expect(tables.unknown == ["open_orders", "staging"])
        let two = ["a", "b"].map { SchemaObject(kind: .table, name: "logs", database: $0) }
        #expect(read("SELECT * FROM logs", two).unknown == ["logs"])
    }

    @Test func resultsOfTheStatementItselfAreNotTables() {
        let tables = read("""
        WITH recent AS (SELECT * FROM orders), gone AS (DELETE FROM order_items RETURNING *)
        SELECT * FROM recent, (SELECT 1) one, generate_series(1, 3) n
        """)
        #expect(names(tables) == ["public.orders", "public.order_items"])
        #expect(tables.unknown.isEmpty)
    }

    @Test func theFromOfAFunctionIsNoSource() {
        let tables = read("SELECT extract(year FROM ordered_at), trim(both ' ' FROM note), substring(code FROM 2) FROM orders")
        #expect(names(tables) == ["public.orders"])
        #expect(tables.unknown.isEmpty)
    }

    @Test func aFileHasTablesWithoutASchema() {
        let objects = [SchemaObject(kind: .table, name: "orders")]
        #expect(names(read("UPDATE main.orders SET id = 1", objects, driver: .sqlite)) == ["orders"])
        #expect(read("SELECT * FROM temp.orders", objects, driver: .sqlite).unknown == ["temp.orders"])
    }

    @Test func everyTableThatANameCanMeanIsGiven() {
        func candidates(_ path: [String], _ driver: DriverID, kinds: Set<SchemaObjectKind> = [.table, .view]) -> [String] {
            TableNames(Self.objects, kinds: kinds, driver: driver, database: nil).candidates(path).map { ($0.database ?? "") + "." + $0.name }
        }
        #expect(candidates(["orders"], .postgres) == ["public.orders", "sales.orders"])
        #expect(candidates(["sales", "orders"], .postgres) == ["sales.orders"])
        #expect(candidates(["open_orders"], .postgres) == ["public.open_orders"])
        #expect(candidates(["open_orders"], .postgres, kinds: [.table]).isEmpty)
        #expect(candidates(["ORDERS"], .postgres).isEmpty)
        #expect(candidates(["ORDERS"], .mysql) == ["public.orders", "sales.orders"])
        #expect(candidates(["Tags"], .mysql) == ["public.Tags"])
        #expect(candidates(["TAGS"], .mysql) == ["public.Tags", "public.tags"])
        #expect(candidates([], .mysql).isEmpty)
    }

    /// The exact spelling decides within one schema only: the other one has a
    /// table that is meant as well.
    @Test func theSpellingDecidesWithinASchema() {
        let objects = [("shop", "Orders"), ("archive", "orders")].map { SchemaObject(kind: .table, name: $0.1, database: $0.0) }
        let names = TableNames(objects, kinds: [.table], driver: .mysql, database: nil)
        #expect(names.candidates(["orders"]).map(\.database) == ["shop", "archive"])
    }
}
