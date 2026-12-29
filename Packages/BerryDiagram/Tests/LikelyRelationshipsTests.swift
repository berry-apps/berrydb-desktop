import BerryDriverKit
import Foundation
import Testing

@testable import BerryDiagram

@Suite("Likely relationships")
struct LikelyRelationshipsTests {
    /// A table in short: `id* int` is the only column of the primary key and
    /// `code! text` one with a unique key.
    private static func table(_ name: String, _ columns: String..., schema: String? = nil) -> TableDetail {
        let infos = columns.map { text in
            let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
            return ColumnInfo(
                name: parts[0].filter { $0 != "*" && $0 != "!" }, declaredType: parts.count > 1 ? parts[1] : "integer", isNullable: false,
                defaultValue: nil, isPrimaryKey: parts[0].hasSuffix("*")
            )
        }
        let keys = zip(infos, columns).filter { $0.1.contains("!") }.map { UniqueKey(name: nil, columns: [$0.0.name]) }
        return TableDetail(ref: TableRef(database: schema, name: name), columns: infos, indexes: [], foreignKeys: [], uniqueKeys: keys)
    }

    private func find(_ tables: [TableDetail], keys: [ForeignKeyConstraint] = [], joins: [Set<DiagramJoin>: [Int]] = [:]) throws -> [String] {
        try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: keys), joins: joins).map { key in
            let pairs = key.constraint.pairs
            return "\(key.constraint.source.name).\(pairs.map(\.column).joined(separator: "+")) → "
                + "\(key.constraint.target.name).\(pairs.map { $0.referencedColumn ?? "?" }.joined(separator: "+"))"
        }.sorted()
    }

    private static func side(_ table: String, _ column: String) -> DiagramJoin.Side { .init(table: TableRef(name: table), column: column) }

    // MARK: Names

    @Test func aNameWithTheTableAndItsKeyIsLikely() throws {
        #expect(try find([
            Self.table("customers", "id*"), Self.table("addresses", "id*", "customer_id"),
            Self.table("orders", "id*", "customer_id", "billing_address_id", "customerId bigint"),
        ]) == [
            "addresses.customer_id → customers.id", "orders.billing_address_id → addresses.id", "orders.customerId → customers.id",
            "orders.customer_id → customers.id",
        ])
    }

    @Test(arguments: [
        ("categories", "category_id"), ("Movies", "movieID"), ("boxes", "box_id"), ("statuses", "status_id"), ("people", "person_id"),
        ("order_items", "order_item_id"), ("OrderItems", "OrderItemId"), ("customer", "customer_id"), ("customers", "customerid"),
        ("children", "child_id"),
    ])
    func manyStylesOfNamesAreRead(table: String, column: String) throws {
        #expect(try find([Self.table(table, "id*"), Self.table("x", "id*", column)]) == ["x.\(column) → \(table).id"])
    }

    @Test func theLongestNameDecides() throws {
        let tables = [Self.table("items", "id*"), Self.table("order_items", "id*"), Self.table("returns", "id*", "order_item_id")]
        #expect(try find(tables) == ["returns.order_item_id → order_items.id"])
    }

    @Test func aPrefixOfAllTablesIsNoPartOfTheName() throws {
        let tables = [Self.table("app_customers", "id*"), Self.table("app_orders", "id*", "customer_id"), Self.table("app_logs", "id*")]
        #expect(try find(tables) == ["app_orders.customer_id → app_customers.id"])
    }

    @Test func aGenericNameIsNoReason() throws {
        #expect(try find([
            Self.table("customers", "id*", "name! text", "status"), Self.table("products", "id*", "name text", "code! text", "status"),
            Self.table("orders", "id*", "code text", "status", "position"),
        ]).isEmpty)
    }

    @Test func aKeyWithANameOfItsOwnIsAReason() throws {
        #expect(try find([Self.table("books", "isbn* text"), Self.table("loans", "id*", "isbn text")]) == ["loans.isbn → books.isbn"])
        #expect(try find([Self.table("customers", "customer_id*"), Self.table("profiles", "customer_id*")])
            == ["profiles.customer_id → customers.customer_id"])
        #expect(try find([Self.table("customers", "customer_id*"), Self.table("profiles", "customer_id*"), Self.table("orders", "customer_id")])
            == ["orders.customer_id → customers.customer_id", "profiles.customer_id → customers.customer_id"])
        // Which of the two is the first cannot be known.
        #expect(try find([Self.table("books", "isbn* text"), Self.table("covers", "isbn* text")]).isEmpty)
        #expect(try find([Self.table("countries", "id*", "code! char(2)"), Self.table("cities", "id*", "country_code varchar(2)")])
            == ["cities.country_code → countries.code"])
    }

    /// No column of such a key identifies a row by itself, so only all of them
    /// are a target. Each can refer to another table.
    @Test func aKeyOverSeveralColumnsIsATargetAsAWholeAndItsColumnsCanRefer() throws {
        #expect(try find([
            Self.table("orders", "id*"), Self.table("order_lines", "order_id*", "line_no*"),
            Self.table("returns", "id*", "order_line_line_no", "order_id"),
        ]) == [
            "order_lines.order_id → orders.id", "returns.order_id → orders.id",
            "returns.order_id+order_line_line_no → order_lines.order_id+line_no",
        ])
    }

    @Test func thoseOfSeveralColumnsCanBeLeftOut() throws {
        let model = DiagramModel(details: [
            Self.table("orders", "id*"), Self.table("order_lines", "order_id*", "line_no*"), Self.table("returns", "id*", "order_id", "line_no"),
        ], constraints: [])
        let (all, single) = (try LikelyRelationships.find(in: model), try LikelyRelationships.find(in: model, ofOneColumn: true))
        #expect(all.count == 3 && single.count == 2 && single == all.filter { $0.constraint.pairs.count == 1 })
    }

    @Test func aTableCanReferToItself() throws {
        #expect(try find([Self.table("categories", "id*", "parent_category_id")]) == ["categories.parent_category_id → categories.id"])
        #expect(try find([Self.table("customers", "customer_id*", "name text")]).isEmpty)
    }

    @Test func twoTablesOfOneNameAreToldApartByTheSchemaOrNotAtAll() throws {
        let tables = [Self.table("users", "id*", schema: "a"), Self.table("users", "id*", schema: "b")]
        let found = try LikelyRelationships.find(in: DiagramModel(details: tables + [Self.table("posts", "user_id", schema: "b")], constraints: []))
        #expect(found.map(\.parent) == [DiagramNodeID(TableRef(database: "b", name: "users"))])
        #expect(try find(tables + [Self.table("posts", "user_id", schema: "c")]).isEmpty)
    }

    // MARK: Types

    @Test func typesThatCannotBeComparedAreNeverJoined() throws {
        for (key, column) in [("uuid", "text"), ("integer", "varchar(20)"), ("jsonb", "jsonb"), ("bigint", "bigint[]"), ("mood", "feeling")] {
            let tables = [Self.table("customers", "id* \(key)"), Self.table("orders", "id*", "customer_id \(column)")]
            #expect(try find(tables).isEmpty, "\(key) and \(column)")
            #expect(try find(tables, joins: [[DiagramJoin(Self.side("orders", "customer_id"), Self.side("customers", "id"))]: [0, 1, 2]]).isEmpty)
        }
        for (key, column) in [("bigint unsigned", "int(11)"), ("character varying(36)", "TEXT"), ("mood", "Mood"), ("uniqueidentifier", "uniqueidentifier")] {
            #expect(try find([Self.table("customers", "id* \(key)"), Self.table("orders", "id*", "customer_id \(column)")]).count == 1, "\(key) and \(column)")
        }
    }

    // MARK: Declared keys

    @Test func aDeclaredKeyGetsNoSecondLine() throws {
        let tables = [Self.table("customers", "id*"), Self.table("orders", "id*", "customer_id"), Self.table("archive", "id*", "customer_id")]
        func key(_ child: String, _ column: String, _ parent: String) -> ForeignKeyConstraint {
            ForeignKeyConstraint(
                source: TableRef(name: child), target: TableRef(name: parent), ordinal: 0, pairs: [.init(column: column, referencedColumn: "id")],
                isEnforced: true, isValidated: true
            )
        }
        #expect(try find(tables, keys: [key("orders", "customer_id", "customers")]) == ["archive.customer_id → customers.id"])
        // Also when the key leads to another table, or to one not shown.
        #expect(try find(tables, keys: [key("orders", "customer_id", "people"), key("archive", "customer_id", "customers")]).isEmpty)
    }

    // MARK: History

    @Test func aJoinOfTheHistoryIsAReason() throws {
        let tables = [Self.table("customers", "id*"), Self.table("orders", "id*", "buyer", "status"), Self.table("carts", "id*", "status")]
        let model = DiagramModel(details: tables, constraints: [])
        let found = try LikelyRelationships.find(in: model, joins: [
            [DiagramJoin(Self.side("customers", "id"), Self.side("orders", "buyer"))]: Array(0..<14),
            // Neither is a key.
            [DiagramJoin(Self.side("orders", "status"), Self.side("carts", "status"))]: [14],
            // Both are, and nothing says which refers to the other.
            [DiagramJoin(Self.side("orders", "id"), Self.side("carts", "id"))]: [15],
            [DiagramJoin(Self.side("nowhere", "id"), Self.side("carts", "status"))]: [16],
        ])
        #expect(found.map(\.constraint.source.name) == ["orders"])
        #expect(found.first?.evidence == DiagramEvidence(matchesName: false, queryCount: 14))
    }

    @Test func bothReasonsMakeOneLine() throws {
        let tables = [Self.table("customers", "id*"), Self.table("orders", "id*", "customer_id")]
        let joins: [Set<DiagramJoin>: [Int]] = [[DiagramJoin(Self.side("customers", "id"), Self.side("orders", "customer_id"))]: [0, 1]]
        let found = try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: []), joins: joins)
        #expect(found.map(\.evidence) == [DiagramEvidence(matchesName: true, queryCount: 2)])
        // The same line whatever led to it, or one that was hidden comes back.
        #expect(try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: [])).map(\.id) == found.map(\.id))
    }

    // MARK: Views

    @Test func aJoinOfAViewIsAReason() throws {
        let tables = [Self.table("customers", "id*"), Self.table("orders", "id*", "buyer", "customer_id", "status")]
        let found = try LikelyRelationships.find(
            in: DiagramModel(details: tables, constraints: []),
            joins: [[DiagramJoin(Self.side("customers", "id"), Self.side("orders", "buyer"))]: [0, 1, 2]],
            views: [
                [DiagramJoin(Self.side("customers", "id"), Self.side("orders", "buyer"))]: ["late_orders", "open_orders"],
                [DiagramJoin(Self.side("customers", "id"), Self.side("orders", "customer_id"))]: ["open_orders"],
                // Neither is a key.
                [DiagramJoin(Self.side("orders", "status"), Self.side("orders", "buyer"))]: ["odd"],
            ]
        )
        #expect(found.map(\.constraint.pairs[0].column) == ["buyer", "customer_id"])
        #expect(found.map(\.evidence) == [
            DiagramEvidence(matchesName: false, queryCount: 3, views: ["late_orders", "open_orders"]),
            DiagramEvidence(matchesName: true, views: ["open_orders"]),
        ])
    }

    // MARK: What a person confirmed

    @Test func aConfirmedTargetHidesOtherGuessesOfItsColumn() throws {
        let tables = [Self.table("customers", "id*"), Self.table("people", "id*"), Self.table("orders", "id*", "customer_id", "person_id")]
        var model = DiagramModel(details: tables, constraints: [])
        let key = ForeignKeyConstraint(
            source: TableRef(name: "orders"), target: TableRef(name: "people"), ordinal: 0,
            pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: nil, isValidated: nil
        )
        model.guesses = [DiagramRelationship(undeclared: key, evidence: DiagramEvidence(matchesName: false, isConfirmed: true))]
        let found = try LikelyRelationships.find(in: model)
        #expect(found.map(\.constraint.pairs[0].column) == ["person_id"])
        #expect(found.filter { $0.isConfirmed }.isEmpty)
        // One that is only likely hides nothing.
        model.guesses[0].evidence?.isConfirmed = false
        #expect(try LikelyRelationships.find(in: model).map(\.constraint.pairs[0].column) == ["customer_id", "person_id"])
    }

    /// Kept diagrams have these ids for the lines that are hidden, so another
    /// form of them would show the lines again.
    @Test func aConfirmedLineHasTheIDOfTheLikelyOne() throws {
        let tables = [Self.table("customers", "id*", schema: "shop"), Self.table("orders", "id*", "customer_id", schema: "shop")]
        let likely = try #require(try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: [])).first)
        #expect(likely.id == ["likely", "shop", "orders", "customer_id", "shop", "customers", "id"].joined(separator: "\u{1F}"))
        let confirmed = DiagramRelationship(
            undeclared: likely.constraint, evidence: DiagramEvidence(matchesName: false, isConfirmed: true)
        )
        #expect(confirmed.id == likely.id && confirmed.child == likely.child && confirmed.parent == likely.parent)
        #expect(confirmed.cardinality == likely.cardinality)
    }

    // MARK: Many tables

    /// Names that several keys share, in every way that decides between them.
    @Test func aMixedSchemaIsReadInOneOrder() throws {
        let tables = [
            Self.table("customers", "recid*", schema: "a"), Self.table("customers", "recid*", schema: "b"),
            // The key of every table has this name, so it leads nowhere.
            Self.table("orders", "recid*", "customer_recid", "parent_order_recid", "RECID", schema: "a"),
            Self.table("orders", "RecId*", "customer_recid", schema: "b"),
            Self.table("users", "user_id*", schema: "a"), Self.table("profiles", "user_id*", schema: "b"),
            Self.table("books", "isbn* text", "code! text", schema: "a"),
            Self.table("posts", "recid*", "userId", "user_id", "isbn text", "book_code text", schema: "a"),
            Self.table("notes", "recid*", "customer_recid", "user_id", "writer", schema: "c"),
        ]
        let writer = DiagramJoin(
            .init(table: TableRef(database: "c", name: "notes"), column: "writer"), .init(table: TableRef(database: "a", name: "users"), column: "user_id")
        )
        let found = try LikelyRelationships.find(in: DiagramModel(details: tables, constraints: []), joins: [[writer]: [0, 1, 2]]).map { key in
            let (from, to, pair) = (key.constraint.source, key.constraint.target, key.constraint.pairs[0])
            return "\(from.database ?? "").\(from.name).\(pair.column) → \(to.database ?? "").\(to.name).\(pair.referencedColumn ?? "?")"
        }
        #expect(found == [
            "a.orders.customer_recid → a.customers.recid", "a.orders.parent_order_recid → a.orders.recid",
            "a.posts.book_code → a.books.code", "a.posts.isbn → a.books.isbn",
            "a.posts.userId → a.users.user_id", "a.posts.user_id → a.users.user_id",
            "b.orders.customer_recid → b.customers.recid", "b.profiles.user_id → a.users.user_id",
            "c.notes.user_id → a.users.user_id", "c.notes.writer → a.users.user_id",
        ])
    }

    /// A search that looks at every key again for each table takes 6.6 s of
    /// this in a release build and 31 s in a debug one; this one takes 0.02
    /// and 0.1 s. The limit is on the processor time of the thread, which other
    /// tests that run at once do not add to.
    @Test func manyTablesWithOneNameForTheirKeyAreReadFast() throws {
        let model = DiagramModel(details: (0..<2_000).map { Self.table("t\($0)x", "recid*", "note text") }, constraints: [])
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        #expect(try LikelyRelationships.find(in: model).isEmpty)
        let seconds = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        #expect(seconds < 2, "2,000 tables took \(seconds) s")
    }

    @Test func aSchemaOf500TablesIsRead() throws {
        let sample = DiagramSample.generated(tables: 500, keys: 800, seed: 3)
        let found = try LikelyRelationships.find(in: DiagramModel(details: sample.details, constraints: []))
        #expect(found.count <= sample.constraints.count)
    }
}
