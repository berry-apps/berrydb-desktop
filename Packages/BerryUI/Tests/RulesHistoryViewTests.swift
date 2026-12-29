import BerryDriverKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

private let day = Date(timeIntervalSince1970: 1_797_000_000)

private func entry(
    _ name: String, _ kind: GraphReader.ChangeEntry.Kind = .rulesChanged, objectKind: String = "table",
    diff: SchemaDefinitionDiff? = nil, relation: String? = nil, from old: TableRules = TableRules(), to new: TableRules = TableRules()
) -> GraphReader.ChangeEntry {
    var entry = GraphReader.ChangeEntry(
        at: day, kind: kind, database: "shop", name: name, objectKind: objectKind, diff: diff, relation: relation
    )
    if kind == .rulesChanged { entry.rules = TableRuleChange.all(from: old, to: new) }
    return entry
}

private func key(_ onDelete: ForeignKeyAction, to table: String = "orders") -> TableRules.ForeignKey {
    TableRules.ForeignKey(ForeignKeyConstraint(
        source: TableRef(database: "shop", name: "line"), target: TableRef(database: "shop", name: table), name: "line_order", ordinal: 0,
        pairs: [.init(column: "shop_id", referencedColumn: "shop_id"), .init(column: "order_id", referencedColumn: "id")],
        onDelete: onDelete, onUpdate: .noAction, isEnforced: true, isValidated: true
    ))
}

private func column(_ name: String, collation: String) -> TableRules.Column {
    var column = TableRules.Column(name: name)
    column.collation = collation
    return column
}

/// What the schema history says about rules that changed.
@Suite("Schema history of rules")
struct RulesHistoryViewTests {
    typealias Row = SchemaChangeRow

    private func rows(_ entries: [GraphReader.ChangeEntry]) -> [Row] {
        var groups = SchemaChangeGroups()
        groups.append(entries)
        return groups.groups.count == 1 ? groups.groups[0].rows : []
    }

    @Test func aDeleteRuleIsOneRowWithBothValues() {
        let found = rows([entry("line", from: TableRules(foreignKeys: [key(.noAction)]), to: TableRules(foreignKeys: [key(.cascade)]))])
        #expect(found == [Row(
            kind: .changed, subject: .foreignKey("(shop_id, order_id) → shop.orders (shop_id, id)"),
            attributes: [.init(name: .rule("on_delete"), before: .text("NO ACTION"), after: .text("CASCADE"))]
        )])
        #expect(found.map(SchemaChangeText.caption(of:)) == [L("Foreign key changed")])
    }

    @Test func aKeyOfTwoColumnsTakesThePlaceOfItsColumns() {
        let columns = ["shop_id -> shop.orders.shop_id", "order_id -> shop.orders.id", "note_id -> shop.note.id"].map {
            entry("line", .relationAdded, relation: "shop.line." + $0)
        }
        let found = rows(columns + [entry("line", to: TableRules(foreignKeys: [key(.cascade)]))])
        #expect(found.map(\.subject) == [
            .foreignKey("note_id → shop.note.id"), .foreignKey("(shop_id, order_id) → shop.orders (shop_id, id)"),
        ])
    }

    /// The server lists the pairs of the old key as removed and those of the
    /// new one as added.
    @Test func aKeyThatGetsAnotherTargetIsOneRow() {
        func pairs(_ kind: GraphReader.ChangeEntry.Kind, _ table: String) -> [GraphReader.ChangeEntry] {
            [("shop_id", "shop_id"), ("order_id", "id")].map {
                entry("line", kind, relation: "shop.line.\($0.0) -> shop.\(table).\($0.1)")
            }
        }
        let other = entry("line", .relationAdded, relation: "shop.line.order_id -> shop.note.id")
        let before = TableRules(foreignKeys: [key(.noAction)])
        let after = TableRules(foreignKeys: [key(.noAction, to: "bills")])
        var entries = pairs(.relationRemoved, "orders")
        entries += pairs(.relationAdded, "bills")
        entries += [other, entry("line", from: before, to: after)]
        let found = rows(entries)
        #expect(found.map(\.kind) == [.added, .changed])
        #expect(found.map(\.subject) == [
            .foreignKey("order_id → shop.note.id"), .foreignKey("(shop_id, order_id) → shop.bills (shop_id, id)"),
        ])
    }

    @Test func theRulesOfAColumnJoinItsRow() {
        let old = SchemaDefinition(columns: [
            .init(name: "code", type: "text", nullable: true, defaultValue: nil, primaryKey: false),
            .init(name: "gone", type: "text", nullable: true, defaultValue: nil, primaryKey: false),
        ], indexes: [])
        let new = SchemaDefinition(columns: [
            .init(name: "code", type: "varchar(8)", nullable: true, defaultValue: nil, primaryKey: false),
        ], indexes: [])
        let found = rows([
            entry("item", .changed, diff: SchemaDefinition.diff(from: old, to: new)),
            entry(
                "item", from: TableRules(columns: [column("code", collation: "C"), column("gone", collation: "C")]),
                to: TableRules(columns: [column("code", collation: "nocase")])
            ),
        ])
        #expect(found.map(\.subject) == [.column("code"), .column("gone")])
        #expect(found.first?.attributes.map(\.name) == [.type, .rule("collation")])
        #expect(found.last?.attributes == [])
    }

    @Test func aDefinitionThatIsNotGivenIsNotAnEmptyOne() {
        let found = rows([entry(
            "open_orders", objectKind: "view", from: TableRules(viewText: "SELECT 1"), to: TableRules(unknown: ["view_text"])
        )])
        // Losing the right to see it is no change, so there is no row at all.
        #expect(found.isEmpty)
        #expect(SchemaChangeText.value(.unreadable) == L("not readable"))
    }

    /// A server that does not say whether it checked the rows leaves the fact
    /// out, as it does with a default that is not there.
    @Test func whatTheServerDoesNotSayIsNotNone() {
        for name in ["validated", "enforced"] {
            let fact = SchemaChangeRow.Attribute(name: .rule(name), before: .none, after: .flag(false))
            #expect(SchemaChangeText.before(fact) == L("not known") && SchemaChangeText.after(fact) == L("no"))
        }
        #expect(SchemaChangeText.before(.init(name: .defaultValue, before: .none, after: .text("1"))) == L("none"))
    }

    @Test func aChangeOfRulesIsSaidInTheSummaryOfItsMark() {
        let mark = SchemaChangeRecord(
            id: 1, profileID: UUID(), at: day, added: 1, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0, rulesChanged: 2
        )
        #expect(SchemaChangeText.summary(of: mark).contains(L("Tables and views with changed rules: \(2)")))
    }

    @Test func onlyTheWordsThatDifferAreMarked() {
        let comparison = TextComparison("SELECT id FROM orders\nWHERE paid", "SELECT id, total FROM orders WHERE paid")
        #expect(comparison.before.filter(\.isDifferent).isEmpty)
        #expect(comparison.after.filter(\.isDifferent).map(\.text) == [", total "])
        #expect(comparison.after.map(\.text).joined() == "SELECT id, total FROM orders WHERE paid")
        let long = (0..<TextComparison.maximumWords).map { "column\($0)," }
        let lines = TextComparison(long.joined(separator: "\n"), (long + ["last"]).joined(separator: "\n"))
        #expect(lines.after.filter(\.isDifferent).map(\.text) == ["last\n"])
        // The line ends of Windows end a line as well.
        let windows = TextComparison(long.joined(separator: "\r\n"), (long + ["last"]).joined(separator: "\r\n"))
        #expect(windows.after.filter(\.isDifferent).map(\.text) == ["last\n"])
    }
}

@MainActor
@Suite("Schema history of rules pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct RulesHistoryPictures {
    @Test func rulesAndViews() async throws {
        let mark = SchemaChangeRecord(
            id: 2, profileID: UUID(), at: day, added: 0, changed: 1, removed: 0, relationsAdded: 0, relationsRemoved: 0, rulesChanged: 3
        )
        let first = SchemaChangeRecord(
            id: 1, profileID: UUID(), at: day.addingTimeInterval(-864_000), added: 9, changed: 0, removed: 0, relationsAdded: 2,
            relationsRemoved: 0
        )
        let query = "SELECT o.id, o.customer_id, o.total\nFROM shop.orders AS o\nWHERE o.status = 'open'\nORDER BY o.created_at"
        let entries = [
            entry("line", from: TableRules(foreignKeys: [key(.noAction)]), to: TableRules(foreignKeys: [key(.cascade)])),
            entry("orders", from: TableRules(
                columns: [column("number", collation: "C")], constraints: [
                    .init(name: "total_positive", kind: .check, definition: "total > 0"),
                    .init(name: "orders_number", kind: .unique, columns: ["number"]),
                ]
            ), to: TableRules(
                columns: [column("number", collation: "en_US")], constraints: [
                    .init(name: "total_positive", kind: .check, definition: "total >= 0"),
                    .init(name: "known_status", kind: .check, definition: "status IN ('open', 'paid', 'sent')"),
                ]
            )),
            entry("open_orders", objectKind: "view", from: TableRules(viewText: query), to: TableRules(
                viewText: query.replacingOccurrences(of: "o.total", with: "o.total, o.currency").replacingOccurrences(of: "'open'", with: "'paid'")
            )),
        ]
        for (name, size) in [("rules-history", CGSize(width: 1_000, height: 760)), ("rules-history-narrow", CGSize(width: 620, height: 760))] {
            try await ViewSnapshot.write(name, size: size, settle: .milliseconds(400), TimeMachineView(
                schema: .showing(checked: day, objects: 3, rulesFrom: day.addingTimeInterval(-86_400)),
                marks: { _ in [mark, first] }, entries: { _, _, _ in (entries, nil) }, reveal: { _ in {} }, onClose: {}
            ))
        }
    }
}
