import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

/// What the schema history says about the entries of one recorded change.
@Suite("Schema change groups")
struct SchemaChangeGroupsTests {
    typealias Row = SchemaChangeRow
    typealias Column = SchemaDefinition.Column
    typealias Index = SchemaDefinition.Index

    private let at = Date(timeIntervalSince1970: 1_000)

    private func entry(
        _ kind: GraphReader.ChangeEntry.Kind, _ name: String, database: String? = nil, objectKind: String = "table",
        diff: SchemaDefinitionDiff? = nil, relation: String? = nil
    ) -> GraphReader.ChangeEntry {
        GraphReader.ChangeEntry(
            at: at, kind: kind, database: database, name: name, objectKind: objectKind, diff: diff, relation: relation
        )
    }

    private func groups(_ entries: [GraphReader.ChangeEntry]...) -> [SchemaChangeGroup] {
        var groups = SchemaChangeGroups()
        for page in entries { groups.append(page) }
        return groups.groups
    }

    private func column(
        _ name: String, _ type: String = "integer", nullable: Bool = true, defaultValue: String? = nil, primaryKey: Bool = false
    ) -> Column {
        Column(name: name, type: type, nullable: nullable, defaultValue: defaultValue, primaryKey: primaryKey)
    }

    private func changed(_ name: String, from: SchemaDefinition, to: SchemaDefinition) -> GraphReader.ChangeEntry {
        entry(.changed, name, diff: SchemaDefinition.diff(from: from, to: to))
    }

    @Test func aChangedColumnListsOnlyTheAttributesThatDiffer() {
        let before = SchemaDefinition(columns: [
            column("id", primaryKey: true), column("code", "varchar(64)", nullable: false),
            column("state", "text", defaultValue: "'new'"), column("ref", "integer"),
        ], indexes: [])
        let after = SchemaDefinition(columns: [
            column("id", primaryKey: true), column("code", "varchar(32)", nullable: false),
            column("state", "text", nullable: false), column("ref", "integer", primaryKey: true),
        ], indexes: [])

        let rows = groups([changed("customer", from: before, to: after)]).first?.rows

        #expect(rows == [
            Row(kind: .changed, subject: .column("code"), attributes: [
                .init(name: .type, before: .text("varchar(64)"), after: .text("varchar(32)")),
            ]),
            Row(kind: .changed, subject: .column("state"), attributes: [
                .init(name: .nullable, before: .flag(true), after: .flag(false)),
                .init(name: .defaultValue, before: .text("'new'"), after: .none),
            ]),
            Row(kind: .changed, subject: .column("ref"), attributes: [
                .init(name: .primaryKey, before: .flag(false), after: .flag(true)),
            ]),
        ])
    }

    @Test func anIndexWithOtherColumnsOrUniquenessIsOneChangedIndex() {
        let columns = [column("a"), column("b")]
        let before = SchemaDefinition(columns: columns, indexes: [Index(name: "t_a", unique: false, columns: ["a", "b"])])
        let after = SchemaDefinition(columns: columns, indexes: [Index(name: "t_a", unique: true, columns: ["a"])])

        let rows = groups([changed("t", from: before, to: after)]).first?.rows

        #expect(rows == [
            Row(kind: .changed, subject: .index("t_a"), attributes: [
                .init(name: .columns, before: .text("a, b"), after: .text("a")),
                .init(name: .unique, before: .flag(false), after: .flag(true)),
            ]),
        ])
    }

    @Test func addedAndRemovedPartsAndANewColumnOrderAreRows() {
        let before = SchemaDefinition(
            columns: [column("a"), column("b"), column("old")], indexes: [Index(name: "gone", unique: false, columns: ["a"])]
        )
        let after = SchemaDefinition(
            columns: [column("b"), column("a"), column("new")], indexes: [Index(name: "fresh", unique: false, columns: ["b"])]
        )

        let rows = groups([changed("t", from: before, to: after)]).first?.rows

        #expect(rows == [
            Row(kind: .added, subject: .column("new")), Row(kind: .removed, subject: .column("old")),
            Row(kind: .changed, subject: .columnOrder),
            Row(kind: .added, subject: .index("fresh")), Row(kind: .removed, subject: .index("gone")),
        ])
    }

    /// The keys of a change follow all of its objects, so they can arrive on
    /// a later page than the table they belong to.
    @Test func foreignKeysJoinTheGroupOfTheirTable() {
        let made = groups(
            [entry(.added, "orders", database: "shop"), entry(.added, "payments", database: "shop")],
            [
                entry(.relationAdded, "orders", database: "shop", relation: "shop.orders.customer_id -> shop.customers.id"),
                entry(.relationRemoved, "refunds", database: "shop", relation: "shop.refunds.order_id -> shop.orders.id"),
            ]
        )

        #expect(made.map(\.id.name) == ["orders", "payments", "refunds"])
        #expect(made[0].change == .added)
        #expect(made[0].rows == [Row(kind: .added, subject: .foreignKey("customer_id → shop.customers.id"))])
        #expect(made[2].change == nil)
        #expect(made[2].rows == [Row(kind: .removed, subject: .foreignKey("order_id → shop.orders.id"))])
    }

    @Test func tablesOfOneNameInTwoSchemasAndAViewAreSeparate() {
        let made = groups([
            entry(.added, "users", database: "app"), entry(.removed, "users", database: "audit"),
            entry(.added, "users", database: "app", objectKind: "view"),
        ])

        #expect(made.map(\.id.qualifiedName) == ["app.users", "audit.users", "app.users"])
        #expect(made.map(SchemaChangeText.caption(of:)) == [L("Table added"), L("Table removed"), L("View added")])
        let listed = [
            SchemaObject(kind: .table, name: "users", database: "audit"), SchemaObject(kind: .view, name: "users", database: "app"),
            SchemaObject(kind: .table, name: "users", database: "app"),
        ]
        #expect(made.map { group in listed.firstIndex { SchemaObjectKey($0) == group.id } } == [2, 0, 1])
    }

    /// Retention can delete the version before a change, and a definition can
    /// change outside its columns and indexes. Both still say that the object
    /// changed.
    @Test func aChangeWithoutADifferenceToShowStillSaysSo() {
        let same = SchemaDefinition(columns: [column("a")], indexes: [])
        let made = groups([entry(.changed, "kept"), changed("equal", from: same, to: same)])

        #expect(made.map(\.change) == [.changed, .changed])
        #expect(made[0].rows == [Row(kind: .changed, subject: .earlierDefinitionGone)])
        #expect(made[1].rows == [Row(kind: .changed, subject: .unspecified)])
        #expect(SchemaChangeText.caption(of: made[0].rows[0]).contains("no longer kept"))
    }

    @Test func everyRowSaysInWordsWhatHappenedAndReadsBothValues() {
        let row = Row(kind: .changed, subject: .column("code"), attributes: [
            .init(name: .type, before: .text("varchar(64)"), after: .text("varchar(32)")),
            .init(name: .nullable, before: .flag(true), after: .flag(false)),
            .init(name: .defaultValue, before: .none, after: .text("0")),
        ])

        #expect(SchemaChangeText.spoken(row)
            == "Column changed: code. Type: was varchar(64), now varchar(32). Nullable: was yes, now no. Default: was none, now 0")
        #expect(SchemaChangeText.spoken(Row(kind: .removed, subject: .index("t_a"))) == "Index removed: t_a")
        let kinds: [SchemaChangeKind] = [.added, .changed, .removed]
        #expect(Set(kinds.map(SchemaChangeText.symbol)).count == 3)
        let captions = kinds.flatMap { kind in
            [Row.Subject.column("c"), .index("c")].map { SchemaChangeText.caption(of: Row(kind: kind, subject: $0)) }
        }
        #expect(Set(captions).count == 6)
    }

    @Test func anObjectThatDidNotChangeItselfHasTheIconOfItsKind() {
        func icon(_ kind: String, _ change: SchemaChangeKind?) -> String {
            SchemaChangeText.icon(of: SchemaChangeGroup(id: SchemaObjectKey(database: nil, name: "orders", kind: kind), change: change))
        }
        #expect(icon("table", nil) == "tablecells")
        #expect(icon("view", nil) == "rectangle.on.rectangle")
        #expect(icon("view", .changed) == SchemaChangeText.symbol(.changed))
    }

    @Test func aChangeOfForeignKeysAloneIsCounted() {
        let keys = SchemaChangeRecord(profileID: UUID(), at: at, added: 0, changed: 0, removed: 0, relationsAdded: 2, relationsRemoved: 1)
        let plain = SchemaChangeRecord(profileID: UUID(), at: at, added: 1, changed: 2, removed: 3, relationsAdded: 0, relationsRemoved: 0)

        #expect(SchemaChangeText.summary(of: keys) == "Foreign keys added: 2 · Foreign keys removed: 1")
        #expect(SchemaChangeText.summary(of: plain) == "1 added · 2 changed · 3 removed")
        let one = SchemaChangeRecord(profileID: UUID(), at: at, added: 0, changed: 1, removed: 0, relationsAdded: 0, relationsRemoved: 0)
        #expect(SchemaChangeText.summary(of: one) == "1 changed")
        let rules = SchemaChangeRecord(
            profileID: UUID(), at: at, added: 0, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0, rulesChanged: 3
        )
        #expect(SchemaChangeText.summary(of: rules) == "Tables and views with changed rules: 3")
        let open = SchemaChangeRecord(profileID: UUID(), at: at, added: 0, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0)
        #expect(SchemaChangeText.summary(of: open) == "Changes not counted")
    }

    @Test func aChangeOfRoutinesAloneIsCounted() {
        func mark(added: Int = 0, routinesAdded: Int = 0) -> SchemaChangeRecord {
            SchemaChangeRecord(
                profileID: UUID(), at: at, added: added, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0,
                routinesAdded: routinesAdded, routinesChanged: 1, routinesRemoved: 1
            )
        }
        #expect(SchemaChangeText.summary(of: mark(routinesAdded: 2)) == "Changes to functions, procedures and triggers: 4")
        #expect(SchemaChangeText.summary(of: mark(added: 1)) == "1 added · Changes to functions, procedures and triggers: 2")
        // The first check records the tables that it finds, and no routines.
        #expect(!mark().addsOnly && mark(added: 1).addsOnly)
    }

    /// In English a missing entry reads the same as a present one, so every
    /// key is looked up in both files.
    @Test(arguments: ["en", "vi"])
    func everyTextHasAnEntry(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Table added", "Table changed", "Table removed", "Table", "View added", "View changed", "View removed",
            "Column added", "Column changed", "Column removed", "Index added", "Index changed", "Index removed",
            "Foreign key added", "Foreign key removed", "Column order changed",
            "The definition before this change is no longer kept, so the difference cannot be shown.",
            "The definition changed. The difference is not in its columns or indexes.",
            "Type", "Nullable", "Default", "Primary key", "Columns", "Unique", "yes", "no", "none",
            "%@: was %@, now %@", "Foreign keys added: %lld", "Foreign keys removed: %lld",
            "Reading the recorded changes…", "The recorded changes could not be read", "Try Again", "No recorded changes yet",
            "First recorded check: %lld objects", "Changes to functions, procedures and triggers: %lld", "Nothing earlier to compare against.",
            "The schema is recorded when the connection opens and each time it is refreshed. Every change found then is listed here.",
            "Sample", "Recorded schema changes",
            "Sample data: this change came with the sample database, to show what Schema History records. Its details age out like those of any change; Reset Sample… records them again.",
            "Reading the changes…", "Reading more changes…", "The changes could not be read: %@",
            "The details of this change are no longer kept.", "Select a change", "Pick a date to see what changed.",
            "Not in the object list of this connection.",
            "Another window is connected to this sample as “%@”. Disconnect it there, then reset the sample.", "Show in the sidebar", "Reveal %@",
            "Show All Changes",
            "Show only the changes of %@", "No recorded changes of %@", "The history of this connection starts on %@.",
            "Details of old changes are not kept, so some can be missing here.",
            "%@ is not recorded",
            "The history of this connection does not hold it. “Schemas to Index…” in the context menu of the connection sets which schemas are recorded.",
            "Show Changes in Schema History",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "\(language).lproj has no entry for \(key)")
        }
    }
}
