import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// A schema with two tables of one name, a key on two columns, two keys
/// between the same tables, and views of which one could not be read.
private enum Fixture {
    static let graph: SchemaGraph = {
        var graph = SchemaGraph()
        func add(_ kind: NodeKind, _ database: String, _ name: String) {
            graph.addNode(GraphNode(id: id(kind, database, name), kind: kind, name: name, database: database))
        }
        for name in ["orders", "lines", "customers"] { add(.table, "sales", name) }
        add(.table, "archive", "orders")
        for name in ["recent", "top_customers", "hidden"] { add(.view, "sales", name) }
        func key(_ pairs: [(String, String)], to target: String = "orders") {
            graph.addEdge(GraphEdge(
                src: id(.table, "sales", "lines"), dst: id(.table, "sales", target), kind: .references,
                pairs: pairs.map { ColumnPair(column: $0.0, referencedColumn: $0.1) }
            ))
        }
        key([("tenant_id", "tenant_id"), ("order_id", "id")])
        key([("replaces_order_id", "id")])
        key([("customer_id", "id")], to: "customers")
        func reads(_ view: String, _ source: String) {
            graph.addEdge(GraphEdge(src: id(.view, "sales", view), dst: source, kind: .derivesFrom))
        }
        reads("recent", id(.table, "sales", "orders"))
        reads("top_customers", id(.view, "sales", "recent"))
        graph.viewsWithUnknownSources = [id(.view, "sales", "hidden")]
        return graph
    }()

    static func id(_ kind: NodeKind, _ database: String, _ name: String) -> String { "\(kind.rawValue):\(database).\(name)" }
}

@Suite("Dependencies of one table")
struct TableGraphOverviewTests {
    @Test func tablesOfOneNameAreToldApart() {
        let all = GraphObject.all(in: Fixture.graph)
        #expect(all.map(\.title) == ["customers", "hidden", "lines", "archive.orders", "sales.orders", "recent", "top_customers"])
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(TableGraphOverview(of: Fixture.id(.table, "archive", "orders"), in: Fixture.graph)?.dependents.isEmpty == true)
    }

    @Test func aTableIsListedOnceWithEachOfItsKeys() throws {
        let lines = try #require(TableGraphOverview(of: Fixture.id(.table, "sales", "lines"), in: Fixture.graph))
        #expect(lines.dependsOn.map(\.object.title) == ["customers", "sales.orders"])
        #expect(lines.dependsOn.last?.keys.map { $0.map(\.column) } == [["tenant_id", "order_id"], ["replaces_order_id"]])
        let orders = try #require(TableGraphOverview(of: Fixture.id(.table, "sales", "orders"), in: Fixture.graph))
        #expect(orders.dependents.map(\.object.title) == ["lines", "recent"])
        #expect(orders.dependents.map(\.keys.count) == [2, 0])
        #expect(orders.blastRadius.map(\.title) == ["lines", "recent", "top_customers"])
        #expect(orders.viewsNotKnown == 1)
    }

    /// The mark stands beside those that are listed, on the card and on the
    /// page of the table.
    @Test func whatIsListedAndNotReadInFullIsMarkedInItsRow() throws {
        let orders = SchemaObject(kind: .table, name: "orders", database: "shop")
        let use = ListedRoutines.catalog(ListedRoutines.shop, views: ListedRoutines.views).using(orders.ref)
        let shown = GraphRoutines(.read(use), of: orders, on: .postgres)
        let rows = try #require(shown.listed.value).rows
        #expect(rows.filter { !$0.isReadInFull }.map(\.routine) == [ListedRoutines.id("close_month")])
        #expect(rows.count > 1)
        #expect(use.canBeMissing == [ListedRoutines.id("sealed")])
        #expect(GraphRoutines(.schemaNotRead, of: orders, on: .postgres).listed.value == nil)
    }

    @Test func aViewThatCouldNotBeReadSaysSo() throws {
        let hidden = try #require(TableGraphOverview(of: Fixture.id(.view, "sales", "hidden"), in: Fixture.graph))
        #expect(!hidden.sourcesKnown && hidden.viewsNotKnown == 0 && hidden.dependsOn.isEmpty)
        #expect(TableGraphOverview(of: "table:sales.gone", in: Fixture.graph) == nil)
    }
}

@MainActor
@Suite("Graph Explorer pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct GraphExplorerPictures {
    @Test func everyState() async throws {
        for (name, id, size) in [
            ("graph-keys", Fixture.id(.table, "sales", "lines"), CGSize(width: 900, height: 700)),
            ("graph-views", Fixture.id(.table, "sales", "orders"), CGSize(width: 900, height: 700)),
            ("graph-narrow", Fixture.id(.table, "sales", "orders"), CGSize(width: 520, height: 700)),
            ("graph-not-known", Fixture.id(.view, "sales", "hidden"), CGSize(width: 900, height: 560)),
        ] {
            try await ViewSnapshot.write(name, size: size, settle: .milliseconds(400), GraphExplorerView(
                schema: .checked, selected: id, objects: { GraphObject.all(in: Fixture.graph) },
                overview: { TableGraphOverview(of: $0, in: Fixture.graph) }, simulateImpact: { _ in nil },
                revealable: { shown in name == "graph-narrow" ? [] : Set(shown.map(\.id)) }, onReveal: { _ in }, onClose: {}
            ))
        }
    }

    /// The group between the tables that depend on it and the blast radius,
    /// with the words of each case.
    @Test func functionsProceduresAndTriggers() async throws {
        let orders = SchemaObject(kind: .table, name: "orders", database: "shop")
        let use = ListedRoutines.catalog(ListedRoutines.shop, views: ListedRoutines.views).using(orders.ref)
        let none = ListedRoutines.catalog([], listGaps: [.outsideScope(["archive"])]).using(orders.ref)
        let cases: [(name: String, stored: StoredRoutines<RoutineCatalog.TableUse>, width: CGFloat)] = [
            ("graph-routines", .read(use), 900), ("graph-routines-narrow", .read(use), 520),
            ("graph-routines-none", .read(none), 900), ("graph-routines-not-read", .schemaNotRead, 900),
        ]
        for (name, stored, width) in cases {
            let source = GraphRoutinesSource(key: nil, load: { _ in GraphRoutines(stored, of: orders, on: .postgres) }, onAction: { _, _ in })
            try await ViewSnapshot.write(name, size: CGSize(width: width, height: 900), settle: .milliseconds(400), GraphExplorerView(
                schema: .checked, selected: Fixture.id(.table, "sales", "orders"), objects: { GraphObject.all(in: Fixture.graph) },
                overview: { TableGraphOverview(of: $0, in: Fixture.graph) }, simulateImpact: { _ in nil }, routines: source,
                onReveal: { _ in }, onClose: {}
            ))
        }
    }
}
