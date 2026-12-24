import BerryDriverKit
import Testing

@testable import BerryDiagram

struct DiagramGroupingTests {
    private static func grouping(
        _ names: [String], _ keys: [(child: String, parent: String)] = [], largest: Int = 200, count: Int = 60
    ) -> DiagramGrouping {
        DiagramGrouping(tables: names.map(table), keys: keys.enumerated().map { key($1.child, $1.parent, $0) }, largest: largest, count: count)
    }

    private static func table(_ name: String) -> TableRef { TableRef(database: "public", name: name) }

    private static func key(_ child: String, _ parent: String, _ ordinal: Int = 0) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: table(child), target: table(parent), ordinal: ordinal, pairs: [.init(column: "a", referencedColumn: "id")],
            isEnforced: true, isValidated: true
        )
    }

    private static func names(_ grouping: DiagramGrouping) -> [String?] { grouping.groups.map(\.name) }
    private static func tables(_ grouping: DiagramGrouping) -> [[String]] { grouping.groups.map { $0.tables.map(\.name) } }

    /// 2,000 tables in 40 areas. In each, ten tables refer to one of five,
    /// and every table refers to `accounts`.
    private static let areas: (names: [String], keys: [(child: String, parent: String)]) = {
        var names = ["accounts"]
        var keys: [(child: String, parent: String)] = []
        for area in 0..<40 {
            for table in 0..<50 {
                let name = "area\(area)_table\(table)"
                names.append(name)
                keys.append((child: name, parent: "accounts"))
                if table >= 5 { keys.append((child: name, parent: "area\(area)_table\(table % 5)")) }
            }
        }
        return (names, keys)
    }()

    @Test func tablesAreGroupedByTheirKeysAndNotByTheOneThatAllReferTo() {
        let grouping = Self.grouping(
            ["users", "orders", "lines", "payments", "posts", "comments", "likes"],
            [
                ("orders", "users"), ("payments", "users"), ("posts", "users"), ("comments", "users"), ("likes", "users"),
                ("lines", "orders"), ("payments", "orders"), ("comments", "posts"), ("likes", "posts"),
            ]
        )
        let tables = Self.tables(grouping)
        #expect(tables.contains { Set($0).isSuperset(of: ["orders", "lines", "payments"]) && !$0.contains("posts") })
        #expect(tables.contains { Set($0).isSuperset(of: ["posts", "comments", "likes"]) && !$0.contains("orders") })
        #expect(Set(Self.names(grouping)) == ["orders", "users"])
    }

    @Test(arguments: [
        (["billing_note", "billing_item", "billing_rule"], "billing_*"),
        (["BillingNote", "BillingItem", "BillingRule"], "Billing*"),
        // The longer beginning has to fit nearly all.
        (["sales_order_a", "sales_order_b", "sales_order_c", "sales_quote"], "sales_*"),
        (["sales_order_a", "sales_order_b", "sales_order_c"], "sales_order_*"),
        (["order", "orders_a", "orders_b"], "orders_*"),
    ])
    func withoutKeysTheBeginningOfTheNamesMakesAGroup(names: [String], name: String) {
        let grouping = Self.grouping(names + ["x_a", "y_b", "z_c"])
        #expect(Self.names(grouping) == [name, nil])
        #expect(Self.tables(grouping) == [names.sorted(), ["x_a", "y_b", "z_c"]])
    }

    /// `app_` says nothing about a table when all of them begin with it.
    @Test func whatAllNamesBeginWithMakesNoGroup() {
        let names = ["app_a_1", "app_a_2", "app_a_3", "app_b_1", "app_b_2", "app_b_3"]
        #expect(Self.names(Self.grouping(names)) == ["app_a_*", "app_b_*"])
    }

    @Test func aLargeSchemaIsGroupedByItsAreas() {
        let grouping = Self.grouping(Self.areas.names, Self.areas.keys)
        #expect(grouping.groups.count == 40)
        #expect(grouping.groups.allSatisfy { group in group.tables.count { $0.name.hasPrefix(group.name?.dropLast() ?? "-") } == 50 })
        #expect(grouping.groups.reduce(0) { $0 + $1.tables.count } == 2_001)
        #expect(Set(grouping.groups.map(\.name)).count == 40)
    }

    @Test func theOrderOfTheInputDoesNotMatter() {
        let expected = Self.grouping(Self.areas.names, Self.areas.keys)
        let keys = Self.areas.keys.enumerated().map { Self.key($1.child, $1.parent, $0) }
        let other = DiagramGrouping(
            tables: Self.areas.names.reversed().map(Self.table), keys: keys.reversed() + keys, largest: 200, count: 60
        )
        #expect(other == expected)
    }

    /// 300 tables that only refer to `hub` cannot be divided in a way that
    /// says something. They are left over, and no group is too large.
    @Test func aGroupThatIsTooLargeIsDivided() {
        let names = (0..<300).map { "\(String(UnicodeScalar(97 + UInt8($0 % 26))))\($0)" }
        let grouping = Self.grouping(names + ["hub"], names.map { (child: $0, parent: "hub") })
        #expect(grouping.groups.filter { $0.name != nil }.allSatisfy { $0.tables.count <= 200 })
        #expect(Set(Self.tables(grouping).joined()) == Set(names + ["hub"]))

        let areas = Self.grouping(Self.areas.names, Self.areas.keys, largest: 30)
        #expect(areas.groups.filter { $0.name != nil }.allSatisfy { $0.tables.count <= 30 })
        #expect(areas.groups.reduce(0) { $0 + $1.tables.count } == 2_001)
    }

    @Test func theSmallestGroupsBeyondTheCountAreLeftOver() {
        let names = ["a_1", "a_2", "a_3", "a_4", "b_1", "b_2", "b_3", "c_1", "c_2", "c_3", "d"]
        #expect(Self.names(Self.grouping(names, count: 4)) == ["a_*", "b_*", "c_*", nil])
        let few = Self.grouping(names, count: 3)
        #expect(Self.names(few) == ["a_*", "b_*", nil])
        #expect(Self.tables(few).last == ["c_1", "c_2", "c_3", "d"])
        #expect(Self.names(Self.grouping(names.dropLast(), count: 3)) == ["a_*", "b_*", "c_*"])
    }

    /// Two groups can begin alike. The second is called by its table.
    @Test func noTwoGroupsHaveOneName() {
        let grouping = Self.grouping(Self.areas.names, Self.areas.keys, largest: 30)
        let names = Self.names(grouping)
        #expect(Set(names).count == names.count)
    }

    /// One line for both directions, to the group that more keys refer to.
    @Test func theKeysBetweenTwoGroupsAreOneLink() {
        let names = (1...4).flatMap { ["a_\($0)", "b_\($0)", "c_\($0)"] }
        let within = ["a", "b", "c"].flatMap { group in (2...4).map { (child: "\(group)_\($0)", parent: "\(group)_1") } }
        let between = [("a_2", "b_1"), ("a_3", "b_1"), ("b_2", "a_1"), ("c_2", "a_1"), ("b_2", "b_2"), ("b_3", "gone")]
        let grouping = Self.grouping(names, within + between.map { (child: $0.0, parent: $0.1) })
        #expect(Self.names(grouping) == ["a_*", "b_*", "c_*"])
        #expect(grouping.links == [.init(child: 0, parent: 1, keys: 3), .init(child: 2, parent: 0, keys: 1)])
    }

    /// How many rows are at each end is known of a key and not of several.
    @Test func theLineBetweenTwoGroupsHasNoEnds() throws {
        let grouping = Self.grouping(["a_1", "a_2", "a_3", "b_1", "b_2", "b_3"], [("a_2", "a_1"), ("a_3", "a_1"), ("b_2", "b_1"), ("b_3", "b_1"), ("a_1", "b_1")])
        let model = DiagramModel(grouping) { "\($0.name ?? "") \($0.tables.count)" }
        #expect(model.tables.map(\.ref.name) == ["a_* 3", "b_* 3"] && Set(model.tables.map(\.id)).count == 2)
        let scene = DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
        #expect(scene.trunks.count == 1 && scene.trunks.allSatisfy { $0.marks.isEmpty })
        #expect(scene.cards.allSatisfy { $0.footnote == nil })
        #expect(scene.place(ofKey: try #require(model.relationships.first).id) != nil)
    }

    @Test func noTablesHaveNoGroups() {
        #expect(Self.grouping([]).groups.isEmpty)
        #expect(Self.names(Self.grouping(["a"])) == [nil])
    }
}
