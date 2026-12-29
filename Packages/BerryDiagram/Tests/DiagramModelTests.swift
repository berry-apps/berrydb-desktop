import BerryDriverKit
import Foundation
import Testing

@testable import BerryDiagram

@Suite("Diagram model")
struct DiagramModelTests {
    @Test func tablesWithDifferentNamesHaveDifferentIDs() {
        let tables = [
            TableRef(database: "a.b", name: "c"), TableRef(database: "a", name: "b.c"), TableRef(name: "a.b.c"),
            TableRef(database: "public", name: "users"), TableRef(database: "sales", name: "users"),
            TableRef(database: "public", name: "Users"),
            // One word in two normalization forms, and a name that spells the
            // code the first of them is written as.
            TableRef(name: "caf\u{E9}"), TableRef(name: "cafe\u{301}"), TableRef(name: "caf\\u{e9}"),
            TableRef(database: "a\u{1F}b", name: "c"), TableRef(database: "a", name: "b\u{1F}c"),
        ]
        let ids = tables.map { DiagramNodeID($0) }
        #expect(Set(ids).count == tables.count)
        #expect(ids.allSatisfy { $0.rawValue.utf8.allSatisfy { $0 < 0x80 } })
    }

    @Test func theCatalogIsNotPartOfTheID() {
        #expect(
            DiagramNodeID(TableRef(database: "dbo", name: "t", catalog: "main"))
                == DiagramNodeID(TableRef(database: "dbo", name: "t"))
        )
    }

    @Test func anIDIsStoredAsItsPlainValue() throws {
        let id = DiagramNodeID(rawValue: "t")
        #expect(String(decoding: try JSONEncoder().encode([id]), as: UTF8.self) == #"["t"]"#)
    }

    @Test func aKeyThatTwoReadsReturnedIsOneRelationship() {
        let sample = DiagramSample.sampleDatabase
        let twice = DiagramModel(details: sample.details, constraints: sample.constraints + sample.constraints.reversed())
        #expect(twice == sample.model)
        #expect(sample.model.relationships.count == 16)
        #expect(Set(sample.model.relationships.map(\.id)).count == 16)
    }

    @Test func aKeyNeedsItsOwnTableButNotItsParentOnTheDiagram() throws {
        let sample = DiagramSample.sampleDatabase
        let model = DiagramModel(
            details: sample.details.filter { $0.ref.name == "orders" }, constraints: sample.constraints
        )
        #expect(model.relationships.map(\.constraint.source.name) == ["orders", "orders", "orders"])
        let foreignKeys = try #require(model.tables.first).columns.filter(\.isForeignKey).map(\.name)
        #expect(foreignKeys == ["customer_id", "shipping_address_id", "billing_address_id"])
    }

    /// Of a key over two columns the server listed one. The line, the way
    /// between the tables and a guess would each claim a key of one column.
    @Test func aKeyWithHiddenColumnsIsNotDrawn() throws {
        func table(_ name: String, _ columns: String...) -> TableDetail {
            TableDetail(
                ref: TableRef(name: name),
                columns: columns.map {
                    ColumnInfo(name: $0, declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: $0 == "id")
                },
                indexes: [], foreignKeys: []
            )
        }
        func key(isWhole: Bool) -> ForeignKeyConstraint {
            ForeignKeyConstraint(
                source: TableRef(name: "orders"), target: TableRef(name: "customers"), name: "k", ordinal: 0,
                pairs: [.init(column: "customer_id", referencedColumn: "id")], isWhole: isWhole, isEnforced: true, isValidated: nil
            )
        }
        let details = [table("customers", "id"), table("orders", "customer_id")]
        var model = DiagramModel(details: details, constraints: [key(isWhole: false)])
        #expect(model.relationships.isEmpty && model.tablesWithHiddenKeys == [DiagramNodeID(TableRef(name: "orders"))])
        #expect(model.tables.allSatisfy { !$0.columns.contains { $0.isForeignKey } })
        #expect(try LikelyRelationships.find(in: model).isEmpty)
        #expect(try LikelyRelationships.find(in: DiagramModel(details: details, constraints: [])).count == 1)
        let ends = (TableRef(name: "orders"), TableRef(name: "customers"))
        #expect(try DiagramPaths(from: ends.0, to: ends.1, in: [key(isWhole: false)]).paths.isEmpty)
        #expect(try DiagramPaths(from: ends.0, to: ends.1, in: [key(isWhole: true)]).paths.count == 1)
        model.remove(DiagramNodeID(ends.0))
        #expect(model.tablesWithHiddenKeys.isEmpty)
    }

    @Test func theSampleDatabaseHasEveryKindOfRelationship() throws {
        let relationships = DiagramSample.sampleDatabase.model.relationships
        func cardinality(_ child: String, _ column: String) throws -> DiagramCardinality {
            try #require(relationships.first {
                $0.constraint.source.name == child && $0.constraint.pairs.first?.column == column
            }).cardinality
        }
        #expect(try cardinality("orders", "customer_id") == .init(parent: .exactlyOne, child: .zeroOrMany))
        #expect(try cardinality("orders", "billing_address_id") == .init(parent: .zeroOrOne, child: .zeroOrMany))
        #expect(try cardinality("payments", "order_id") == .init(parent: .exactlyOne, child: .zeroOrOne))
        #expect(try cardinality("product_suppliers", "product_id") == .init(parent: .exactlyOne, child: .zeroOrMany))
    }
}

@Suite("Diagram cards")
struct CardShapeTests {
    private func graph(_ tables: [SampleTable], _ content: CardContent = CardContent()) -> LayoutGraph {
        let sample = DiagramSample("cards", tables)
        return LayoutGraph(sample.model, content: content, measuring: FixedWidthText())
    }

    private let orders = SampleTable("orders", ["id*", "status", "code!", "customer_id"], keys: [
        .init(columns: ["customer_id"], parent: "customers", parentColumns: ["number"]),
    ])
    private let customers = SampleTable("customers", ["id*", "name", "number!"])

    /// The customers' number is in no key of that table, and a line ends at it.
    @Test func theKeysOfACardIncludeAColumnReferredTo() throws {
        let graph = graph([orders, customers])
        #expect(graph.ids.map(\.rawValue) == ["\u{1F}customers", "\u{1F}orders"])
        #expect(graph.cards.map(\.columns) == [[0, 2], [0, 3]])
        #expect(graph.cards.map(\.hiddenColumnCount) == [1, 2])
        // Header, two rows and the line that counts the other columns.
        #expect(graph.cards.map(\.height) == [32 + 3 * 22, 32 + 3 * 22])
        let edge = try #require(graph.edges.first)
        #expect((edge.parentPort, edge.childPort) == (32 + 22 + 11, 32 + 22 + 11))
    }

    @Test func aLineEndsAtTheHeaderWhereItsRowIsNotListed() throws {
        let graph = graph([orders, customers], CardContent(detail: .names))
        #expect(graph.cards.map(\.height) == [32, 32])
        let edge = try #require(graph.edges.first)
        #expect((edge.parentPort, edge.childPort) == (16, 16))
    }

    @Test func theRootListsItsOtherColumnsToo() {
        let content = CardContent(root: DiagramNodeID(TableRef(name: "orders")))
        #expect(graph([orders, customers], content).cards.map(\.columns) == [[0, 2], [0, 1, 2, 3]])
    }

    @Test func aLongTableListsItsFirstColumnsAndItsKeysUntilItIsExpanded() throws {
        let columns = (0..<200).map { "c\($0)" }
        let table = SampleTable("long", ["id*"] + columns + ["customer_id"], keys: [
            .init(columns: ["customer_id"], parent: "customers", parentColumns: ["id"]),
        ])
        let limited = graph([table, customers], CardContent(detail: .all)).cards[1]
        #expect(limited.columns == Array(0..<40) + [201])
        #expect(limited.hiddenColumnCount == 161)

        let expanded = CardContent(expanded: [DiagramNodeID(TableRef(name: "long"))])
        #expect(graph([table, customers], expanded).cards[1].columns.count == 202)
    }

    @Test func theWidthFollowsTheTextWithinItsLimits() {
        let short = SampleTable("a", ["id*"])
        let medium = SampleTable("b", ["id*", "a_column_with_a_name?"])
        let long = SampleTable("c", ["id*", String(repeating: "x", count: 300)])
        let cards = graph([short, medium, long], CardContent(detail: .all)).cards
        // 18 for the symbol, 20 and 5 characters of 7, a gap of 12 and two
        // margins of 12 are 229, and the next multiple of 8 is 232.
        #expect(cards.map(\.width) == [160, 232, 320])
    }

    @Test func headersAreTallerWithTwoSchemas() {
        let tables = ["public", "sales"].map {
            DiagramTable(id: DiagramNodeID(TableRef(database: $0, name: "t")), ref: TableRef(database: $0, name: "t"), state: .loading)
        }
        let graph = LayoutGraph(DiagramModel(tables: tables, relationships: []), measuring: FixedWidthText())
        // One line says that the columns are being read.
        #expect(graph.cards.map(\.height) == [40 + 22, 40 + 22])
    }
}
