import BerryDriverKit
import Testing

@testable import BerryDiagram

@Suite("Finding tables on a diagram")
struct DiagramSearchTests {
    private typealias Match = DiagramSearch.Match

    private static func id(_ name: String) -> DiagramNodeID { DiagramNodeID(TableRef(name: name)) }

    private func found(_ text: String, in model: DiagramModel = DiagramSample.sampleDatabase.model) throws -> [Match] {
        try DiagramSearch(model.tables).matches(for: text).found
    }

    @Test func aColumnIsFoundInEveryTable() throws {
        let tables = DiagramSample.sampleDatabase.model.tables.filter { $0.columns.contains { $0.name == "product_id" } }
        let matches = try found("product_id")
        #expect(tables.count > 1 && matches.count == tables.count)
        for table in tables { #expect(matches.contains(Match(table: table.id, column: "product_id"))) }
    }

    @Test func theClosestNameIsFirst() throws {
        let matches = try found("orders")
        #expect(matches.first == Match(table: Self.id("orders")))
        let order = try found("order")
        #expect(order.prefix(2) == [Match(table: Self.id("orders")), Match(table: Self.id("order_items"))])
        #expect(order.contains(Match(table: Self.id("order_items"), column: "order_id")))
    }

    @Test func caseAndAccentsDoNotMatter() throws {
        let tables = [TableRef(database: "public", name: "Résumé"), TableRef(database: "hr", name: "Đơn_hàng")]
        let search = DiagramSearch(tables)
        #expect(try search.matches(for: "resume").found.map(\.table) == [DiagramNodeID(tables[0])])
        #expect(try search.matches(for: " HANG ").found.map(\.table) == [DiagramNodeID(tables[1])])
        #expect(try search.matches(for: "don_hang").found.map(\.table) == [DiagramNodeID(tables[1])])
    }

    @Test func theSameLettersComeFirst() throws {
        let tables = [TableRef(name: "DON_VI"), TableRef(name: "Mã_đơn")]
        #expect(try DiagramSearch(tables).matches(for: "đơn").found.map(\.table) == [DiagramNodeID(tables[1]), DiagramNodeID(tables[0])])
    }

    @Test func aDotLooksInTheNameBeforeIt() throws {
        #expect(try found("orders.customer") == [Match(table: Self.id("orders"), column: "customer_id")])
        let search = DiagramSearch([TableRef(database: "sales", name: "orders"), TableRef(database: "archive", name: "orders")])
        #expect(try search.matches(for: "archive.or").found.count == 1)
    }

    @Test func nothingTypedFindsNothing() throws {
        #expect(try found("  ").isEmpty)
        #expect(try found("no such name").isEmpty)
    }

    @Test func theListIsCutAndTheNumberIsNot() throws {
        let result = try DiagramSearch((0..<5000).map { TableRef(name: "table_\($0)") }).matches(for: "table", limit: 100)
        #expect(result.found.count == 100 && result.total == 5000)
    }

    @Test func aSearchNobodyWaitsForEnds() async {
        let search = DiagramSearch((0..<5000).map { TableRef(name: "table_\($0)") })
        let work = Task {
            while !Task.isCancelled { await Task.yield() }
            return try search.matches(for: "table").total
        }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}

@Suite("Paths between tables")
struct DiagramPathTests {
    private static let shop = DiagramSample.sampleDatabase.constraints

    private func names(_ from: String, _ to: String, in keys: [ForeignKeyConstraint] = shop, limit: Int = 100) throws -> [[String]] {
        let start = TableRef(name: from)
        return try DiagramPaths(from: start, to: TableRef(name: to), in: keys, limit: limit).paths.map { path in
            DiagramPaths.tables(of: path, from: start).map(\.name)
        }
    }

    @Test func theShortestChainIsFoundInBothDirections() throws {
        #expect(try names("categories", "orders") == [["categories", "products", "order_items", "orders"]])
        #expect(try names("orders", "categories") == [["orders", "order_items", "products", "categories"]])
    }

    /// `orders` refers to `addresses` twice.
    @Test func twoKeysMakeTwoPaths() throws {
        let result = try DiagramPaths(from: TableRef(name: "addresses"), to: TableRef(name: "orders"), in: Self.shop)
        #expect(Set(result.paths.map { $0.map(\.pairs[0].column) }) == [["shipping_address_id"], ["billing_address_id"]])
        #expect(!result.isCut)
        // The keys of two reads are the same ones.
        #expect(try names("addresses", "orders", in: Self.shop + Self.shop).count == 2)
    }

    @Test func severalWaysOfOneLengthAreAllFound() throws {
        let keys = DiagramSample("diamond", [
            SampleTable("a", ["id*"]),
            SampleTable("b", ["id*", "a_id"], keys: [.init(columns: ["a_id"], parent: "a", parentColumns: ["id"])]),
            SampleTable("c", ["id*", "a_id"], keys: [.init(columns: ["a_id"], parent: "a", parentColumns: ["id"])]),
            SampleTable("d", ["id*", "b_id", "c_id"], keys: [
                .init(columns: ["b_id"], parent: "b", parentColumns: ["id"]), .init(columns: ["c_id"], parent: "c", parentColumns: ["id"]),
            ]),
        ]).constraints
        #expect(try names("a", "d", in: keys) == [["a", "b", "d"], ["a", "c", "d"]])
        #expect(try names("a", "d", in: keys, limit: 1) == [["a", "b", "d"]])
        #expect(try DiagramPaths(from: TableRef(name: "a"), to: TableRef(name: "d"), in: keys, limit: 1).isCut)
    }

    @Test func thereIsNoPathWithoutKeys() throws {
        #expect(try names("customers", "nowhere").isEmpty)
        #expect(try names("categories", "categories").isEmpty)
        let hidden = ForeignKeyConstraint(
            source: TableRef(name: "a"), target: ForeignKeyConstraint.unknownTarget, ordinal: 0,
            pairs: [.init(column: "x", referencedColumn: nil)], isEnforced: true, isValidated: true
        )
        let other = ForeignKeyConstraint(
            source: TableRef(name: "b"), target: ForeignKeyConstraint.unknownTarget, ordinal: 0,
            pairs: [.init(column: "x", referencedColumn: nil)], isEnforced: true, isValidated: true
        )
        #expect(try names("a", "b", in: [hidden, other]).isEmpty)
    }

    // MARK: Join

    private func join(_ keys: [ForeignKeyConstraint], from: TableRef, to: TableRef) throws -> String? {
        let path = try #require(try DiagramPaths(from: from, to: to, in: keys).paths.first)
        return DiagramPaths.join(path, from: from, dialect: SQLiteDialect())
    }

    @Test func aJoinQuotesNamesAndHasEveryColumnPair() throws {
        let (seats, flights) = (TableRef(database: "my air", name: "seats"), TableRef(database: "my air", name: #"fli"ghts"#))
        let key = ForeignKeyConstraint(
            source: seats, target: flights, ordinal: 0,
            pairs: [.init(column: "flight number", referencedColumn: "number"), .init(column: "day", referencedColumn: "Day")],
            isEnforced: true, isValidated: true
        )
        #expect(try join([key], from: flights, to: seats) == #"""
        SELECT *
        FROM "my air"."fli""ghts"
        JOIN "my air"."seats" ON "my air"."seats"."flight number" = "my air"."fli""ghts"."number" AND "my air"."seats"."day" = "my air"."fli""ghts"."Day"
        """#)
    }

    @Test func everyTableIsJoinedOnce() throws {
        let text = try #require(try join(Self.shop, from: TableRef(name: "categories"), to: TableRef(name: "orders")))
        #expect(text.split(separator: "\n").count == 5)
        #expect(text.contains(#"JOIN "orders" ON "order_items"."order_id" = "orders"."id""#))
    }

    @Test func aPeriodIsJoinedWhereItOverlaps() throws {
        let key = ForeignKeyConstraint(
            source: TableRef(name: "stays"), target: TableRef(name: "rooms"), ordinal: 0,
            pairs: [.init(column: "room_id", referencedColumn: "id"), .init(column: "during", referencedColumn: "open")],
            isEnforced: true, isValidated: true, matchesPeriod: true
        )
        let text = try join([key], from: TableRef(name: "stays"), to: TableRef(name: "rooms"))
        #expect(text?.hasSuffix(#""stays"."room_id" = "rooms"."id" AND "stays"."during" && "rooms"."open""#) == true)
    }

    @Test func aColumnThatIsNotKnownMakesNoJoin() throws {
        let key = ForeignKeyConstraint(
            source: TableRef(name: "a"), target: TableRef(name: "b"), ordinal: 0, pairs: [.init(column: "x", referencedColumn: nil)],
            isEnforced: true, isValidated: true
        )
        #expect(try join([key], from: TableRef(name: "a"), to: TableRef(name: "b")) == nil)
    }
}
