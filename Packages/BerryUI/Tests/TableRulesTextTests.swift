import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

@Suite("Rules of a table in the Graph Explorer")
struct TableRulesTextTests {
    static let sample: TableRules = {
        var total = TableRules.Constraint(name: "orders_total_check", kind: .check, definition: "CHECK ((total >= (0)::numeric))")
        total.isEnforced = true
        total.isValidated = false
        var hidden = TableRules.Constraint(name: "secret_rule", kind: .check)
        hidden.unknown = ["definition"]
        var note = TableRules.Column(name: "note")
        note.collation = "pg_catalog.\"C\""
        note.comment = "What the customer wrote"
        var gross = TableRules.Column(name: "gross")
        gross.expression = "(total * 1.1)"
        gross.generation = .stored
        var id = TableRules.Column(name: "id")
        id.identity = "GENERATED ALWAYS AS IDENTITY"
        var open = TableRules.Index(name: "orders_open", method: "btree", isUnique: true, parts: [
            .init("lower(note)", isExpression: true), .init("created_at", options: "DESC"),
        ])
        open.included = ["total"]
        open.filter = "(closed_at IS NULL)"
        open.properties = ["NULLS NOT DISTINCT"]
        var old = TableRules.Index(name: "orders_old", method: "gin", isUnique: false, parts: [.init("tags")])
        old.isValid = false
        let key = ForeignKeyConstraint(
            source: TableRef(database: "shop", name: "orders"), target: TableRef(database: "shop", name: "customers"),
            name: "orders_customer_fkey", ordinal: 0,
            pairs: [.init(column: "region", referencedColumn: "region"), .init(column: "customer_id", referencedColumn: "id")],
            onDelete: .cascade, onUpdate: .noAction, isEnforced: true, isValidated: true
        )
        return TableRules(
            columns: [id, note, gross],
            constraints: [.init(name: "orders_pkey", kind: .primaryKey, columns: ["id"]), total, hidden],
            indexes: [open, old], foreignKeys: [.init(key)]
        )
    }()

    private func lines(_ title: String, _ text: TableRulesText) -> [String] {
        text.sections.first { $0.title == L(String.LocalizationValue(title)) }?.lines.map { "\($0.title)|\($0.text)|\($0.notes.joined(separator: ";"))" } ?? []
    }

    @Test func everyFactHasItsLine() {
        let text = TableRulesText(Self.sample)
        #expect(lines("Constraints", text) == [
            "orders_pkey|PRIMARY KEY (id)|",
            "orders_total_check|CHECK ((total >= (0)::numeric))|\(L("Existing rows not checked"))",
            "secret_rule|CHECK|\(String(format: L("The server did not give: %@"), L("Definition")))",
        ])
        #expect(lines("Foreign keys", text) == [
            "orders_customer_fkey|(region, customer_id) → shop.customers (region, id) ON DELETE CASCADE ON UPDATE NO ACTION|",
        ])
        #expect(lines("Indexes", text) == [
            "orders_open|UNIQUE btree (lower(note), created_at DESC) INCLUDE (total) WHERE (closed_at IS NULL) NULLS NOT DISTINCT|",
            "orders_old|gin (tags)|\(L("Not used by the server"))",
        ])
        #expect(lines("Column details", text) == [
            "id|GENERATED ALWAYS AS IDENTITY|", "note|COLLATE pg_catalog.\"C\" · COMMENT What the customer wrote|",
            "gross|AS (total * 1.1) STORED|",
        ])
    }

    @Test func aKeyWhoseTableIsNotGivenIsNoticed() {
        let key = ForeignKeyConstraint(
            source: TableRef(name: "orders"), target: ForeignKeyConstraint.unknownTarget, name: "k", ordinal: 0,
            pairs: [.init(column: "customer_id", referencedColumn: nil)], isEnforced: true, isValidated: true
        )
        #expect(TableRulesText(TableRules(foreignKeys: [.init(key)])).hidesTarget)
        #expect(!TableRulesText(Self.sample).hidesTarget)
    }

    @Test func aConditionWithoutItsWordGetsIt() {
        func check(_ definition: String) -> [String] {
            lines("Constraints", TableRulesText(TableRules(constraints: [.init(name: "c", kind: .check, definition: definition)])))
        }
        #expect(check("(`a` > 0)") == ["c|CHECK (`a` > 0)|"])
        #expect(check("`a` > 0") == ["c|CHECK (`a` > 0)|"])
    }

    @Test func aViewShowsItsQueryOrThatItIsNotGiven() {
        #expect(lines("View query", TableRulesText(TableRules(viewText: " SELECT 1;\n"))) == ["|SELECT 1;|"])
        let hidden = TableRulesText(TableRules(unknown: ["view_text"]))
        #expect(hidden.sections.isEmpty && hidden.notes == [String(format: L("The server did not give: %@"), L("View query"))])
    }
}

@MainActor
@Suite("Pictures of the Graph Explorer", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct GraphRulesPictures {
    private static let graph: SchemaGraph = {
        var graph = SchemaGraph()
        for name in ["customers", "orders", "order_summary"] {
            graph.addNode(GraphNode(id: name, kind: name == "order_summary" ? .view : .table, name: name))
        }
        // The key that the rules of `orders` list.
        graph.addEdge(GraphEdge(src: "orders", dst: "customers", kind: .references, pairs: [
            ColumnPair(column: "region", referencedColumn: "region"), ColumnPair(column: "customer_id", referencedColumn: "id"),
        ]))
        return graph
    }()

    private func explorer(_ rules: TableRules?) -> some View {
        GraphExplorerView(
            schema: .checked, selected: "orders",
            objects: { GraphObject.all(in: Self.graph) }, overview: { TableGraphOverview(of: $0, in: Self.graph) },
            simulateImpact: { _ in nil }, rules: { _ in rules }, onReveal: { _ in }, onClose: {}
        )
    }

    @Test func pictures() async throws {
        let settle = Duration.milliseconds(500)
        try await ViewSnapshot.write("explorer-rules", size: CGSize(width: 760, height: 1_050), settle: settle, explorer(TableRulesTextTests.sample))
        try await ViewSnapshot.write("explorer-narrow", size: CGSize(width: 480, height: 1_250), settle: settle, explorer(TableRulesTextTests.sample))
        try await ViewSnapshot.write("explorer-pending", size: CGSize(width: 760, height: 700), settle: settle, explorer(nil))
    }
}
