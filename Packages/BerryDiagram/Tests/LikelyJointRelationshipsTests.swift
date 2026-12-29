import BerryDriverKit
import Foundation
import Testing

@testable import BerryDiagram

@Suite("Likely relationships over several columns")
struct LikelyJointRelationshipsTests {
    /// `id*` is a column of the primary key.
    private static func table(_ name: String, _ columns: String..., unique: [[String]] = [], schema: String? = nil) -> TableDetail {
        let infos = columns.map { text in
            let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
            return ColumnInfo(
                name: parts[0].filter { $0 != "*" }, declaredType: parts.count > 1 ? parts[1] : "integer", isNullable: true,
                defaultValue: nil, isPrimaryKey: parts[0].hasSuffix("*")
            )
        }
        return TableDetail(
            ref: TableRef(database: schema, name: name), columns: infos, indexes: [], foreignKeys: [],
            uniqueKeys: unique.map { UniqueKey(name: nil, columns: $0) }
        )
    }

    private static func key(_ child: String, _ columns: [String], _ parent: String, _ referenced: [String]) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(name: child), target: TableRef(name: parent),
            // Two keys of one table are told apart by it.
            name: columns.joined(separator: "_"), ordinal: 0,
            pairs: zip(columns, referenced).map { .init(column: $0, referencedColumn: $1) }, isEnforced: nil, isValidated: nil
        )
    }

    private static func join(_ one: (String, String), _ other: (String, String)) -> DiagramJoin {
        func side(_ side: (String, String)) -> DiagramJoin.Side { .init(table: TableRef(name: side.0), column: side.1) }
        return DiagramJoin(side(one), side(other))
    }

    /// Those of several columns alone.
    private func lines(
        _ tables: [TableDetail], keys: [ForeignKeyConstraint] = [], joins: [Set<DiagramJoin>: [Int]] = [:],
        views: [Set<DiagramJoin>: [String]] = [:]
    ) throws -> [DiagramRelationship] {
        try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: keys), joins: joins, views: views)
            .filter { $0.constraint.pairs.count > 1 }
    }

    private func names(_ lines: [DiagramRelationship]) -> [String] {
        lines.map { line in
            func side(_ table: TableRef, _ columns: [String]) -> String {
                (table.database.map { $0 + "." } ?? "") + table.name + "(" + columns.joined(separator: ", ") + ")"
            }
            let pairs = line.constraint.pairs
            return side(line.constraint.source, pairs.map(\.column)) + " → " + side(line.constraint.target, pairs.compactMap(\.referencedColumn))
        }
    }

    // MARK: The same names

    @Test func allColumnsOfTheKeyAreNeeded() throws {
        let lines = Self.table("order_lines", "order_id*", "line_no*", "sku text")
        let whole = Self.table("shipments", "id*", "line_no", "order_id")
        let found = try self.lines([lines, whole, Self.table("notes", "id*", "order_id"), Self.table("marks", "id*", "line_no", "note text")])
        #expect(names(found) == ["shipments(order_id, line_no) → order_lines(order_id, line_no)"])
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: true)])
        // Neither with a type that cannot be compared, and in any style.
        #expect(try self.lines([lines, Self.table("shipments", "id*", "line_no text", "order_id")]).isEmpty)
        #expect(try names(self.lines([lines, Self.table("Shipments", "Id*", "OrderId", "LineNo")]))
            == ["Shipments(OrderId, LineNo) → order_lines(order_id, line_no)"])
    }

    @Test func aUniqueKeyIsATargetToo() throws {
        let child = Self.table("budgets", "id*", "region_id", "year")
        #expect(try names(lines([Self.table("plans", "id*", "region_id", "year", unique: [["year", "region_id"]]), child]))
            == ["budgets(region_id, year) → plans(region_id, year)"])
        // Its first column finds the row alone, so the second one adds nothing.
        #expect(try lines([Self.table("plans", "region_id*", "year", unique: [["region_id", "year"]]), child]).isEmpty)
    }

    /// `created_at` tells about the row that it stands in, and so do `id` and
    /// `version`.
    @Test func columnsOfEveryTableAreNoReason() throws {
        #expect(try lines([Self.table("drafts", "draft_no*", "version*"), Self.table("marks", "id*", "draft_no", "version")]).isEmpty)
        #expect(try lines([
            Self.table("events", "event_id*", "created_at* timestamp"), Self.table("logs", "id*", "event_id", "created_at timestamp"),
        ]).isEmpty)
        #expect(try lines([Self.table("stock", "region_id*", "code* text"), Self.table("shops", "id*", "region_id", "code text")]).isEmpty)
    }

    @Test func ofTwoTablesWithOneKeyTheNameDecides() throws {
        let settings = Self.table("preferences", "tenant_id*", "customer_id*")
        let customers = Self.table("customers", "tenant_id*", "customer_id*"), orders = Self.table("orders", "id*", "tenant_id", "customer_id")
        #expect(try names(lines([settings, customers, orders])) == [
            "orders(tenant_id, customer_id) → customers(tenant_id, customer_id)",
            "preferences(tenant_id, customer_id) → customers(tenant_id, customer_id)",
        ])
        // Which of the two is the first cannot be known.
        #expect(try lines([settings, Self.table("limits", "tenant_id*", "customer_id*"), orders]).isEmpty)
    }

    /// Each of the two columns has a table of its own, and an order needs no
    /// membership.
    @Test func aKeyOverColumnsOfOtherTablesNeedsAJoin() throws {
        let members = Self.table("memberships", "id*", "account_id", "user_id", unique: [["account_id", "user_id"]])
        let orders = Self.table("orders", "id*", "account_id", "user_id")
        let owners = [Self.table("accounts", "id*"), Self.table("users", "id*")]
        #expect(try lines(owners + [members, orders]).isEmpty)
        let both: Set = [
            Self.join(("orders", "account_id"), ("memberships", "account_id")), Self.join(("memberships", "user_id"), ("orders", "user_id")),
        ]
        let found = try lines(owners + [members, orders], joins: [both: [4]])
        #expect(names(found) == ["orders(account_id, user_id) → memberships(account_id, user_id)"])
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: false, queryCount: 1)])
        // Without a table of users, the pair can be what identifies one.
        #expect(try lines([owners[0], members, orders]).count == 1)
        // A name that says nothing can still have a foreign key.
        let codes = Self.table("grants", "holder*", "badge*"), uses = Self.table("uses", "id*", "holder", "badge")
        let keys = [Self.key("grants", ["holder"], "users", ["id"]), Self.key("grants", ["badge"], "accounts", ["id"])]
        #expect(try lines(owners + [codes, uses]).count == 1)
        #expect(try lines(owners + [codes, uses], keys: keys).isEmpty)
    }

    /// `order_id` leads to a key of several columns, and that is a table of its
    /// own too.
    @Test func aKeyOverColumnsOfLargerKeysNeedsAJoin() throws {
        #expect(try names(lines([
            Self.table("tenants", "id*"), Self.table("authors", "id*"), Self.table("orders", "tenant_id*", "id*"),
            Self.table("order_notes", "tenant_id*", "order_id*", "author_id*"),
            Self.table("payments", "id*", "tenant_id", "order_id", "author_id"),
        ])) == ["order_notes(tenant_id, order_id) → orders(tenant_id, id)", "payments(tenant_id, order_id) → orders(tenant_id, id)"])
    }

    // MARK: A column that most tables have

    @Test func tenantColumnsDoNotMakeEveryTableAChild() throws {
        let tables = [
            Self.table("tenants", "id*"), Self.table("customers", "tenant_id*", "id*", "name text"),
            Self.table("orders", "tenant_id*", "id*", "customer_id", "billing_customer_id"),
            Self.table("invoices", "tenant_id*", "id*", "order_id"), Self.table("logs", "id*", "tenant_id"),
            // Without the tenant, nothing says whose customer it is.
            Self.table("visits", "id*", "customer_id"),
        ]
        #expect(try names(lines(tables)) == [
            "invoices(tenant_id, order_id) → orders(tenant_id, id)",
            "orders(tenant_id, billing_customer_id) → customers(tenant_id, id)",
            "orders(tenant_id, customer_id) → customers(tenant_id, id)",
        ])
    }

    @Test func aRowCanReferToAnotherOneOfItsTable() throws {
        #expect(try names(lines([Self.table("categories", "tenant_id*", "id*", "parent_category_id")]))
            == ["categories(tenant_id, parent_category_id) → categories(tenant_id, id)"])
    }

    /// The key can say itself what it is the key of.
    @Test func aRoleBeforeTheWholeNameOfAKeyIsRead() throws {
        #expect(try names(lines([
            Self.table("customers", "tenant_id*", "customer_id*"), Self.table("orders", "id*", "tenant_id", "billing_customer_id"),
            Self.table("categories", "tenant_id*", "category_id*", "parent_category_id"),
        ])) == [
            "categories(tenant_id, parent_category_id) → categories(tenant_id, category_id)",
            "orders(tenant_id, billing_customer_id) → customers(tenant_id, customer_id)",
        ])
    }

    /// `version` counts the changes of the comment, and `year` is its own, so
    /// one column alone says something about the other table.
    @Test func aColumnOfTheRowItselfIsNoReasonBesideTheNameOfATable() throws {
        for own in ["version", "year", "code"] {
            let tables = [Self.table("documents", "id*", "\(own)*"), Self.table("comments", "id*", "document_id", own)]
            #expect(try lines(tables).isEmpty, "\(own)")
            let both: Set = [Self.join(("comments", "document_id"), ("documents", "id")), Self.join(("comments", own), ("documents", own))]
            #expect(try names(lines(tables, joins: [both: [0]])) == ["comments(document_id, \(own)) → documents(id, \(own))"])
        }
    }

    /// `order_item_id` is about `order_items`, whose key is one column.
    @Test func theLongestNameDecides() throws {
        #expect(try lines([
            Self.table("items", "tenant_id*", "id*"), Self.table("order_items", "id*"),
            Self.table("returns", "id*", "tenant_id", "order_item_id"),
        ]).isEmpty)
    }

    @Test func theDatabaseOfTheTableComesFirst() throws {
        let tables = ["a", "b"].map { Self.table("customers", "tenant_id*", "id*", schema: $0) }
        #expect(try names(lines(tables + [Self.table("orders", "id*", "tenant_id", "customer_id", schema: "b")]))
            == ["b.orders(tenant_id, customer_id) → b.customers(tenant_id, id)"])
        #expect(try lines(tables + [Self.table("orders", "id*", "tenant_id", "customer_id", schema: "c")]).isEmpty)
    }

    /// Keys whose other columns the table does not have say nothing about it,
    /// however many there are.
    @Test func ofTablesWithOneNameTheOneWhoseColumnsAreThereCounts() throws {
        let tables = (0..<20).map { Self.table("customers", "region*", "id*", schema: "s\($0)") }
        let other = Self.table("customers", "tenant_id*", "id*", schema: "other")
        #expect(try names(lines(tables + [other, Self.table("orders", "id*", "tenant_id", "customer_id", schema: "s3")]))
            == ["s3.orders(tenant_id, customer_id) → other.customers(tenant_id, id)"])
        #expect(try lines(tables + [Self.table("orders", "id*", "customer_id", schema: "s3")]).isEmpty)
        // With the columns of both, the own schema comes first.
        #expect(try names(lines(tables + [other, Self.table("orders", "id*", "tenant_id", "region", "customer_id", schema: "s3")]))
            == ["s3.orders(region, customer_id) → s3.customers(region, id)"])
    }

    // MARK: Joins

    @Test func otherNamesNeedAJoinOfAllColumns() throws {
        let tables = [Self.table("shops", "region*", "number*"), Self.table("orders", "id*", "area", "shop_no")]
        let region = Self.join(("shops", "region"), ("orders", "area")), number = Self.join(("orders", "shop_no"), ("shops", "number"))
        #expect(try lines(tables).isEmpty)
        #expect(try lines(tables, joins: [[region]: [0, 1]]).isEmpty)
        // Both in one statement, and no condition has them together.
        #expect(try lines(tables, joins: [[region]: [0, 1], [number]: [1]], views: [[region]: ["v"], [number]: ["v"]]).isEmpty)
        let found = try lines(
            tables, joins: [[region]: [0, 1, 4], [number]: [1, 2, 4], [region, number]: [1, 4]], views: [[region, number]: ["v", "u"]]
        )
        #expect(names(found) == ["orders(area, shop_no) → shops(region, number)"])
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: false, queryCount: 2, views: ["u", "v"])])
    }

    @Test func aColumnThatIsJoinedTwiceDoesNotSayWhichOneGoesWithTheRest() throws {
        let tables = [Self.table("shops", "region*", "number*"), Self.table("orders", "id*", "area", "other_area", "shop_no")]
        let area = Self.join(("shops", "region"), ("orders", "area")), other = Self.join(("shops", "region"), ("orders", "other_area"))
        let number = Self.join(("shops", "number"), ("orders", "shop_no"))
        #expect(try lines(tables, joins: [[area, other, number]: [0]]).isEmpty)
        // Under two aliases each has its own line, and one statement counts
        // once however many conditions of it lead there.
        let found = try lines(tables, joins: [
            [area, number]: [0], [other, number]: [0], [area, number, Self.join(("shops", "id"), ("orders", "id"))]: [0, 1],
        ])
        #expect(names(found) == ["orders(area, shop_no) → shops(region, number)", "orders(other_area, shop_no) → shops(region, number)"])
        #expect(found.map(\.evidence?.queryCount) == [2, 1])
    }

    /// Each side is a whole key, so the join alone does not say which table
    /// refers to the other.
    @Test func aJoinOfTwoKeysFollowsTheNames() throws {
        func joins(_ one: String, _ other: String) -> [Set<DiagramJoin>: [Int]] {
            [[Self.join((one, "tenant_id"), (other, "tenant_id")), Self.join((one, "customer_id"), (other, "customer_id"))]: [0]]
        }
        let limits = Self.table("limits", "tenant_id*", "customer_id*"), other = Self.table("preferences", "tenant_id*", "customer_id*")
        #expect(try lines([limits, other], joins: joins("limits", "preferences")).isEmpty)
        let found = try lines([limits, Self.table("customers", "tenant_id*", "customer_id*")], joins: joins("limits", "customers"))
        #expect(names(found) == ["limits(tenant_id, customer_id) → customers(tenant_id, customer_id)"])
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: true, queryCount: 1)])
    }

    // MARK: Limits

    @Test func aKeyOfFiveColumnsIsLeftOut() throws {
        func tables(_ columns: [String]) -> [TableDetail] {
            func table(_ name: String, _ columns: [String], isKey: Bool) -> TableDetail {
                TableDetail(ref: TableRef(name: name), columns: columns.map {
                    ColumnInfo(name: $0, declaredType: "integer", isNullable: false, defaultValue: nil, isPrimaryKey: isKey)
                }, indexes: [], foreignKeys: [], uniqueKeys: [])
            }
            return [table("cells", columns, isKey: true), table("readings", columns, isKey: false)]
        }
        #expect(try lines(tables(["site", "hall", "row", "rack"])).count == 1)
        #expect(try lines(tables(["site", "hall", "row", "rack", "slot"])).isEmpty)
    }

    @Test func aKeyThatFitsTooManyTablesNeedsAJoin() throws {
        func tables(_ count: Int) -> [TableDetail] {
            [Self.table("order_lines", "order_id*", "line_no*")] + (0..<count).map { Self.table("t\($0)x", "id*", "order_id", "line_no") }
        }
        #expect(try lines(tables(20)).count == 20)
        #expect(try lines(tables(21)).isEmpty)
        let joined = Set(["order_id", "line_no"].map { Self.join(("t7x", $0), ("order_lines", $0)) })
        let found = try lines(tables(21), joins: [joined: [3]])
        #expect(names(found) == ["t7x(order_id, line_no) → order_lines(order_id, line_no)"])
    }

    /// The name is the reason there, and one that many tables have.
    @Test func aColumnThatNamesTheTableNeedsNoJoin() throws {
        for key in ["id", "customer_id"] {
            let tables = [Self.table("customers", "tenant_id*", "\(key)*")] + (0..<25).map {
                Self.table("t\($0)x", "id*", "tenant_id", "customer_id")
            }
            #expect(try lines(tables).count == 25, "\(key)")
        }
        // Also beside a key that too many tables fit.
        let both = [Self.table("customers", "tenant_id*", "id*"), Self.table("order_lines", "order_id*", "line_no*")] + (0..<21).map {
            Self.table("t\($0)x", "id*", "tenant_id", "customer_id", "order_id", "line_no")
        }
        let found = try lines(both)
        #expect(found.count == 21 && Set(found.map(\.constraint.target.name)) == ["customers"])
    }

    // MARK: What is known

    @Test func aKeyOverTheseColumnsGetsNoSecondLine() throws {
        let tables = [
            Self.table("customers", "tenant_id*", "id*"), Self.table("people", "tenant_id*", "no*"),
            Self.table("orders", "id*", "tenant_id", "customer_id"),
        ]
        #expect(try lines(tables).count == 1)
        // In another order, to another table, and of the one column that is
        // named after the table.
        for key in [
            Self.key("orders", ["customer_id", "tenant_id"], "customers", ["id", "tenant_id"]),
            Self.key("orders", ["tenant_id", "customer_id"], "people", ["tenant_id", "no"]),
            Self.key("orders", ["customer_id"], "people", ["no"]),
        ] {
            #expect(try lines(tables, keys: [key]).isEmpty, "\(key.pairs)")
            var model = DiagramModel(details: tables, constraints: [])
            model.guesses = [DiagramRelationship(undeclared: key, evidence: DiagramEvidence(matchesName: false, isConfirmed: true))]
            #expect(try LikelyRelationships.find(in: model).filter { $0.constraint.pairs.count > 1 }.isEmpty, "\(key.pairs)")
        }
        // What the column of the tenant refers to says nothing about both.
        #expect(try lines(tables, keys: [Self.key("orders", ["tenant_id"], "tenants", ["id"])]).count == 1)
    }

    /// A key can list its columns in another order than the table, and not
    /// every reading has the keys, so a hidden line would come back.
    @Test func theIDOfALineDoesNotDependOnTheOrderOfTheKey() throws {
        let child = Self.table("shipments", "id*", "order_id", "line_no")
        let ids = try ([[], [["line_no", "order_id"]], [["order_id", "line_no"]]] as [[[String]]]).map { unique in
            try lines([Self.table("order_lines", "order_id*", "line_no*", unique: unique), child]).map(\.id)
        }
        #expect(ids[0].count == 1 && ids[1] == ids[0] && ids[2] == ids[0])
    }

    /// Every table has the same key, by names that could be a reason. The limit
    /// is on the processor time of the thread, which other tests that run at
    /// once do not add to.
    @Test func manyTablesWithOneKeyAreReadFast() throws {
        let tables = (0..<2_000).map { Self.table("t\($0)x", "tenant_id*", "recid*", "note text") }
        let model = DiagramModel(details: tables, constraints: [])
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #expect(try LikelyRelationships.find(in: model).isEmpty)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        #expect(seconds < 2, "2,000 tables took \(seconds) s")
    }
}
