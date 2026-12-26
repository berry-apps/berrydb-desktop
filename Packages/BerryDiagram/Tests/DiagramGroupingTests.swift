import BerryDriverKit
import Testing

@testable import BerryDiagram

struct DiagramGroupingTests {
    private static func grouping(
        _ names: [String], _ keys: [(child: String, parent: String)] = [], largest: Int = 200, count: Int = 60
    ) throws -> DiagramGrouping {
        try DiagramGrouping(tables: names.map(table), keys: keys.enumerated().map { key($1.child, $1.parent, $0) }, largest: largest, count: count)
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

    @Test func tablesAreGroupedByTheirKeysAndNotByTheOneThatAllReferTo() throws {
        let grouping = try Self.grouping(
            ["users", "orders", "lines", "payments", "posts", "comments", "likes"],
            [
                ("orders", "users"), ("payments", "users"), ("posts", "users"), ("comments", "users"), ("likes", "users"),
                ("lines", "orders"), ("payments", "orders"), ("comments", "posts"), ("likes", "posts"),
            ]
        )
        let tables = Self.tables(grouping)
        #expect(tables.contains { Set($0).isSuperset(of: ["orders", "lines", "payments"]) && !$0.contains("posts") })
        #expect(tables.contains { Set($0).isSuperset(of: ["posts", "comments", "likes"]) && !$0.contains("orders") })
        #expect(Set(Self.names(grouping)) == ["orders, …", "users, …"])
        #expect(grouping.groups.allSatisfy { $0.name == $0.mostReferenced[0] + ", …" })
    }

    @Test(arguments: [
        (["billing_note", "billing_item", "billing_rule"], "billing_*"),
        (["BillingNote", "BillingItem", "BillingRule"], "Billing*"),
        // The longer beginning has to fit nearly all.
        (["sales_order_a", "sales_order_b", "sales_order_c", "sales_quote"], "sales_*"),
        (["sales_order_a", "sales_order_b", "sales_order_c"], "sales_order_*"),
        // One of three begins with another word.
        (["order", "orders_a", "orders_b"], "orders_*, …"),
    ])
    func withoutKeysTheBeginningOfTheNamesMakesAGroup(names: [String], name: String) throws {
        let grouping = try Self.grouping(names + ["x_a", "y_b", "z_c"])
        #expect(Self.names(grouping) == [name, nil])
        #expect(Self.tables(grouping) == [names.sorted(), ["x_a", "y_b", "z_c"]])
    }

    /// `app_` says nothing about a table when all of them begin with it.
    @Test func whatAllNamesBeginWithMakesNoGroup() throws {
        let names = ["app_a_1", "app_a_2", "app_a_3", "app_b_1", "app_b_2", "app_b_3"]
        #expect(Self.names(try Self.grouping(names)) == ["app_a_*", "app_b_*"])
        // It does for those that begin with another word.
        let others = try Self.grouping((0..<256).map { "orders_\($0)" } + (0..<12).map { "log_\($0)" })
        #expect(Self.names(others) == ["orders_0 – 128", "orders_129 – 255", "log_*"])
    }

    private static let loose = (0..<40).map { "\(UnicodeScalar(97 + UInt8($0 % 26)))x\($0)" }

    /// Nothing but the number tells the tables apart.
    @Test(arguments: [0, 1, 6]) func aFamilyOfTooManyTablesIsDividedInItsOrder(times: Int) throws {
        let names = (0..<256).map { "orders_" + String(repeating: "0", count: 3 - String($0).count) + "\($0)" }
        let others = (0..<times).flatMap { round in Self.loose.map { $0 + "r\(round)" } }
        let grouping = try Self.grouping(names + others)
        #expect(Self.names(grouping) == ["orders_000 – 128", "orders_129 – 255"] + (times > 0 ? [nil] : []))
        #expect(Self.tables(grouping).prefix(2).flatMap(\.self) == names)
    }

    /// Three quarters of the schema begin with `app`.
    @Test func aFamilyOfTooManyTablesIsDividedByItsNextWord() throws {
        let areas = ["billing", "crm", "mail", "report", "stock"]
        let names = areas.flatMap { area in (0..<150).map { "app_\(area)_\($0)" } }
        let grouping = try Self.grouping(names + (0..<250).map { Self.loose[$0 % 40] + "r\($0)" })
        #expect(Self.names(grouping) == areas.map { "app_\($0)_*" } + [nil])
        #expect(grouping.groups.prefix(5).allSatisfy { $0.tables.count == 150 })
    }

    /// The keys all lead to `hub`, and the names say more.
    @Test func aFamilyAroundOneTableIsDividedByName() throws {
        let names = (0..<300).map { "orders_\($0)" }
        let grouping = try Self.grouping(names + ["hub"], names.map { (child: $0, parent: "hub") })
        #expect(Self.names(grouping) == ["orders_0 – 150", "orders_151 – 299"])
    }

    /// `tbl_cust_*` has a card of its own, in the middle of the first part.
    @Test func aRangeOfNamesHoldsForAllBetweenItsEnds() throws {
        let letters = (97...122).map { String(UnicodeScalar(UInt8($0))) }
        let names = letters.prefix(10).flatMap { first in letters.prefix(25).map { "tbl_" + first + $0 } }
        let grouping = try Self.grouping(names + ["a", "b", "c"].map { "tbl_cust_" + $0 })
        #expect(Self.names(grouping).contains("tbl_cust_*"))
        let ranges = grouping.groups.filter { $0.name?.contains(" – ") == true }
        #expect(!ranges.isEmpty)
        for range in ranges {
            let tables = range.tables.map(\.name)
            let between = (names + ["tbl_cust_a"]).filter { $0 >= tables[0] && $0 <= tables[tables.count - 1] }.sorted()
            #expect(tables == between, "\(range.name ?? "")")
        }
    }

    /// The names of groups are the ids of their cards.
    @Test func twoSpellingsOfOneLetterAreTwoNames() throws {
        let grouping = try DiagramGrouping(
            tables: ["caf\u{E9}", "cafe\u{301}"].flatMap { hub in [hub] + (0..<4).map { "\(hub.unicodeScalars.count)x\($0)y" } }.map { TableRef(name: $0) },
            keys: ["caf\u{E9}", "cafe\u{301}"].flatMap { hub in (0..<4).map { index in
                ForeignKeyConstraint(
                    source: TableRef(name: "\(hub.unicodeScalars.count)x\(index)y"), target: TableRef(name: hub), ordinal: index,
                    pairs: [.init(column: "a", referencedColumn: "id")], isEnforced: true, isValidated: true
                )
            } },
            largest: 6, count: 60
        )
        let names = Self.names(grouping).compactMap(\.self)
        #expect(Set(names).count == names.count)
    }

    /// A name that promises one kind of table holds for nine of ten.
    @Test(arguments: [(1, "billing_*"), (3, "billing_*, …"), (9, "center, …")])
    func theNameOfAGroupHoldsForItsTables(others: Int, name: String) throws {
        func chain(_ names: [String]) -> [(child: String, parent: String)] { zip(names.dropFirst(), names).map { (child: $0, parent: $1) } }
        let names = (0..<10).map { "billing_\($0)" } + Self.loose.prefix(others - 1)
        let far = (0..<400).map { "\(Self.loose[$0 % 40])far\($0)" }
        let grouping = try Self.grouping(names + ["center"] + far, names.map { (child: $0, parent: "center") } + chain(names) + chain(far))
        let group = try #require(grouping.groups.first { $0.tables.contains(Self.table("center")) })
        #expect(group.name == name && group.tables.count == 10 + others)
    }

    @Test func namesAreOrderedAsInTheFinder() throws {
        let names = ["billing_a", "billing2_a", "Billing3_a", "billing10_a", "billing10_b", "catalog"]
        #expect(names.reversed().sorted { $0.naturalOrder < $1.naturalOrder } == names)
        let areas = ["billing", "billing2", "billing10"].flatMap { area in (0..<3).map { "\(area)_\($0)" } }
        let model = DiagramModel(try Self.grouping(areas + Self.loose)) { $0.name ?? "" }
        #expect(model.tables.sorted { $0.id.rawValue < $1.id.rawValue }.map(\.ref.name) == ["billing_*", "billing2_*", "billing10_*", ""])
    }

    @Test func groupingEndsWithItsTask() async throws {
        let grouping = Task {
            while !Task.isCancelled { await Task.yield() }
            return try Self.grouping(Self.areas.names, Self.areas.keys)
        }
        grouping.cancel()
        await #expect(throws: CancellationError.self) { try await grouping.value }
    }

    @Test func aLargeSchemaIsGroupedByItsAreas() throws {
        let grouping = try Self.grouping(Self.areas.names, Self.areas.keys)
        #expect(grouping.groups.count == 40)
        #expect(grouping.groups.allSatisfy { group in group.tables.count { $0.name.hasPrefix(group.name?.dropLast() ?? "-") } == 50 })
        #expect(grouping.groups.reduce(0) { $0 + $1.tables.count } == 2_001)
        #expect(Set(grouping.groups.map(\.name)).count == 40)
    }

    @Test func theOrderOfTheInputDoesNotMatter() throws {
        let expected = try Self.grouping(Self.areas.names, Self.areas.keys)
        let keys = Self.areas.keys.enumerated().map { Self.key($1.child, $1.parent, $0) }
        let other = try DiagramGrouping(
            tables: Self.areas.names.reversed().map(Self.table), keys: keys.reversed() + keys, largest: 200, count: 60
        )
        #expect(other == expected)
    }

    /// 300 tables that only refer to `hub` cannot be divided in a way that
    /// says something. They are left over, and no group is too large.
    @Test func aGroupThatIsTooLargeIsDivided() throws {
        let names = (0..<300).map { "\(String(UnicodeScalar(97 + UInt8($0 % 26))))\($0)" }
        let grouping = try Self.grouping(names + ["hub"], names.map { (child: $0, parent: "hub") })
        #expect(grouping.groups.filter { $0.name != nil }.allSatisfy { $0.tables.count <= 200 })
        #expect(Set(Self.tables(grouping).joined()) == Set(names + ["hub"]))

        let areas = try Self.grouping(Self.areas.names, Self.areas.keys, largest: 30)
        #expect(areas.groups.filter { $0.name != nil }.allSatisfy { $0.tables.count <= 30 })
        #expect(areas.groups.reduce(0) { $0 + $1.tables.count } == 2_001)
    }

    @Test func theSmallestGroupsBeyondTheCountAreLeftOver() throws {
        let names = ["a_1", "a_2", "a_3", "a_4", "b_1", "b_2", "b_3", "c_1", "c_2", "c_3", "d"]
        #expect(Self.names(try Self.grouping(names, count: 4)) == ["a_*", "b_*", "c_*", nil])
        let few = try Self.grouping(names, count: 3)
        #expect(Self.names(few) == ["a_*", "b_*", nil])
        #expect(Self.tables(few).last == ["c_1", "c_2", "c_3", "d"])
        #expect(Self.names(try Self.grouping(names.dropLast(), count: 3)) == ["a_*", "b_*", "c_*"])
    }

    /// Two groups can begin alike. The second is called after its table.
    @Test func noTwoGroupsHaveOneName() throws {
        let grouping = try Self.grouping(Self.areas.names, Self.areas.keys, largest: 30)
        let names = Self.names(grouping)
        #expect(Set(names).count == names.count)
    }

    /// One line for both directions, to the group that more keys refer to.
    @Test func theKeysBetweenTwoGroupsAreOneLink() throws {
        let names = (1...4).flatMap { ["a_\($0)", "b_\($0)", "c_\($0)"] }
        let within = ["a", "b", "c"].flatMap { group in (2...4).map { (child: "\(group)_\($0)", parent: "\(group)_1") } }
        let between = [("a_2", "b_1"), ("a_3", "b_1"), ("b_2", "a_1"), ("c_2", "a_1"), ("b_2", "b_2"), ("b_3", "gone")]
        let grouping = try Self.grouping(names, within + between.map { (child: $0.0, parent: $0.1) })
        #expect(Self.names(grouping) == ["a_*", "b_*", "c_*"])
        #expect(grouping.links == [.init(child: 0, parent: 1, keys: .init(there: 2, back: 1)), .init(child: 2, parent: 0, keys: .init(there: 1))])
    }

    /// How many rows are at each end is known of a key and not of several.
    @Test func theLineBetweenTwoGroupsHasNoEnds() throws {
        let grouping = try Self.grouping(["a_1", "a_2", "a_3", "b_1", "b_2", "b_3"], [("a_2", "a_1"), ("a_3", "a_1"), ("b_2", "b_1"), ("b_3", "b_1"), ("a_1", "b_1")])
        let model = DiagramModel(grouping) { "\($0.name ?? "") \($0.tables.count)" }
        #expect(model.tables.map(\.ref.name) == ["a_* 3", "b_* 3"] && Set(model.tables.map(\.id)).count == 2)
        let scene = DiagramScene(try DiagramLayout.arrange(model, measuring: FixedWidthText()), of: model, measuring: FixedWidthText())
        #expect(scene.trunks.count == 1 && scene.trunks.allSatisfy { $0.marks.isEmpty })
        #expect(scene.cards.allSatisfy { $0.footnote == nil })
        #expect(scene.place(ofKey: try #require(model.relationships.first).id) != nil)
    }

    @Test func noTablesHaveNoGroups() throws {
        #expect(try Self.grouping([]).groups.isEmpty)
        #expect(Self.names(try Self.grouping(["a"])) == [nil])
    }
}
