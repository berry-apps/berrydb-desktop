import BerryDiagram
import BerryDriverKit
import Foundation
import Testing

@testable import BerryUI

@Suite("What is said about a relation")
struct DiagramSentenceTests {
    private static func table(_ name: String, schema: String? = nil, optional: Set<String> = [], unique: [String] = []) -> TableDetail {
        TableDetail(
            ref: TableRef(database: schema, name: name),
            columns: ["id", "customer_id", "region"].map {
                ColumnInfo(name: $0, declaredType: "int", isNullable: optional.contains($0), defaultValue: nil, isPrimaryKey: $0 == "id")
            },
            indexes: [], foreignKeys: [], uniqueKeys: unique.isEmpty ? [] : [UniqueKey(name: nil, columns: unique)]
        )
    }

    private static func key(
        from child: String = "orders", to parent: TableRef = TableRef(name: "customers"), columns: [String] = ["customer_id"],
        onDelete: ForeignKeyAction? = nil, onDeleteColumns: [String]? = nil, isEnforced: Bool? = true, isValidated: Bool? = true,
        matchesPeriod: Bool = false
    ) -> ForeignKeyConstraint {
        ForeignKeyConstraint(
            source: TableRef(name: child), target: parent, ordinal: 0,
            pairs: columns.enumerated().map { .init(column: $1, referencedColumn: parent.name.isEmpty ? nil : ["id", "region"][$0]) },
            onDelete: onDelete, onDeleteColumns: onDeleteColumns, isEnforced: isEnforced, isValidated: isValidated, matchesPeriod: matchesPeriod
        )
    }

    private func note(_ key: ForeignKeyConstraint, orders: TableDetail = table("orders"), bundle: Bundle = berryModuleBundle) throws -> DiagramNote {
        let model = DiagramModel(details: [Self.table("customers"), orders], constraints: [key])
        return try #require(DiagramText.note(for: .keys(model.relationships.map(\.id)), in: model, bundle: bundle))
    }

    private static let many = "Any number of rows in orders can refer to one row in customers."
    private static let one = "Each row in orders refers to exactly one row in customers."

    @Test func theRowsOfBothTables() throws {
        let required = try note(Self.key())
        #expect(required == DiagramNote(title: "orders.customer_id → customers.id", sentences: [Self.one, Self.many]))
        let optional = try note(Self.key(), orders: Self.table("orders", optional: ["customer_id"], unique: ["customer_id"]))
        #expect(optional.sentences == [
            "A row in orders can refer to one row in customers, or to none.", "At most one row in orders can refer to a row in customers.",
        ])
        #expect(try note(Self.key(columns: ["customer_id", "region"])).title == "orders (customer_id, region) → customers (id, region)")
        #expect(try note(Self.key(matchesPeriod: true)).sentences == [
            "Rows in customers must cover the whole period of each row in orders.", Self.many,
        ])
    }

    /// The signs beside a card, a row and a line, for whoever does not see
    /// them.
    @Test func whatIsPlannedIsSpoken() throws {
        var said: Set<String> = []
        for language in ["en", "vi"] {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            var model = DiagramModel(details: [Self.table("customers"), Self.table("orders")], constraints: [Self.key()])
            for mark in [DiagramMark.added, .changed, .removed] {
                let words = try #require(DiagramText.planned(mark, bundle))
                said.insert(words)
                model.tables[1].mark = mark
                model.tables[1].columns[1].mark = mark
                model.relationships[0].mark = mark
                #expect(DiagramText.description(of: model.tables[1], in: model, bundle: bundle).hasSuffix(words))
                #expect(DiagramText.description(of: model.tables[1].columns[1], bundle: bundle).hasSuffix(words))
                #expect(DiagramText.description(of: model.relationships[0], in: model, bundle: bundle).hasSuffix(words))
                let note = try #require(DiagramText.note(for: .keys([model.relationships[0].id]), in: model, bundle: bundle))
                #expect(note.sentences.contains(words + "."))
            }
            #expect(!DiagramText.description(of: model.tables[0], in: model, bundle: bundle).contains(DiagramText.planned(.added, bundle) ?? "?"))
        }
        #expect(said.count == 6)
    }

    /// The question before every row that is deleted.
    @Test func whatHappensWhenARowIsDeleted() throws {
        func deletion(_ action: ForeignKeyAction, _ columns: [String]? = nil, isEnforced: Bool? = true) throws -> String? {
            try note(Self.key(columns: ["customer_id", "region"], onDelete: action, onDeleteColumns: columns, isEnforced: isEnforced)).sentences.last
        }
        #expect(try deletion(.cascade) == "Deleting a row in customers also deletes the rows in orders that refer to it.")
        #expect(try deletion(.setNull) == "Deleting a row in customers sets customer_id, region to NULL in the rows in orders that refer to it.")
        #expect(try deletion(.setNull, ["region"]) == "Deleting a row in customers sets region to NULL in the rows in orders that refer to it.")
        #expect(try deletion(.setDefault, ["region"])
            == "Deleting a row in customers sets region to its default value in the rows in orders that refer to it.")
        for action in [ForeignKeyAction.noAction, .restrict] {
            #expect(try deletion(action) == "A row in customers cannot be deleted while rows in orders refer to it.")
        }
        // Whether SQLite does any of it depends on the connection.
        #expect(try deletion(.cascade, isEnforced: nil)
            == "The key says ON DELETE CASCADE. It applies only on connections that turn foreign keys on.")
        #expect(try deletion(.noAction, isEnforced: nil) == "The key is checked only on connections that turn foreign keys on.")
    }

    @Test func aKeyThatTheRowsMayNotKeep() throws {
        #expect(try note(Self.key(onDelete: .cascade, isEnforced: false)).sentences == ["The database does not enforce this key."])
        #expect(try note(Self.key(isValidated: false)).sentences == [
            Self.one, Self.many, "The database has not checked every existing row against this key.",
        ])
    }

    /// Then the line has the end that claims less, which is not a fact.
    @Test func whatWasNotReadIsNotClaimed() throws {
        var model = DiagramModel(details: [Self.table("customers"), Self.table("orders")], constraints: [Self.key()])
        func sentences() -> [String] { DiagramText.sentences(on: model.relationships[0], in: model) }
        let unknown = "It is not known whether several rows in orders can refer to the same row in customers."
        model.tables[1].uniqueKeys = nil
        #expect(sentences() == [Self.one, unknown])
        #expect(DiagramText.description(of: model.relationships[0], in: model) == "orders.customer_id references customers.id, required")

        let source = DiagramTable(id: model.tables[1].id, ref: model.tables[1].ref, state: .noAccess)
        model = DiagramModel(
            details: [Self.table("customers"), TableDetail(ref: source.ref, columns: [], indexes: [], foreignKeys: [])], constraints: [Self.key()]
        )
        model.tables[1] = source
        #expect(sentences() == [unknown])
        #expect(DiagramText.description(of: model.relationships[0], in: model) == "orders.customer_id references customers.id")
    }

    @Test func aTableThatIsNotOnTheDiagram() throws {
        let elsewhere = try note(Self.key(to: TableRef(name: "accounts")))
        #expect(elsewhere.title == "orders.customer_id → accounts.id")
        #expect(elsewhere.sentences.first == "accounts is not on this diagram.")
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        let model = DiagramModel(details: [Self.table("orders")], constraints: [Self.key(to: TableRef(name: "accounts"))])
        func first(_ bundle: Bundle) -> String? {
            DiagramText.note(for: .keys(model.relationships.map(\.id)), in: model, hasPlus: true, bundle: bundle)?.sentences.first
        }
        #expect(first(berryModuleBundle) == "accounts is not on this diagram. Click the plus to add it.")
        #expect(first(vi) == "accounts không có trên sơ đồ này. Nhấn dấu cộng để thêm.")
        // Beside a plus, only what helps to decide whether to add the table.
        #expect(DiagramText.note(for: .keys(model.relationships.map(\.id)), in: model, hasPlus: true)?.sentences.count == 2)
        #expect(elsewhere.sentences.count > 2)
        let unknown = try note(Self.key(to: ForeignKeyConstraint.unknownTarget))
        #expect(unknown == DiagramNote(title: "orders.customer_id → a table this account cannot see"))
    }

    @Test func manyKeysAreListed() throws {
        let children = (1...12).map { "child_\($0)" }
        let model = DiagramModel(
            details: [Self.table("customers")] + children.map { Self.table($0) },
            constraints: children.map { Self.key(from: $0, onDelete: .cascade) }
        )
        let note = try #require(DiagramText.note(for: .keys(model.relationships.map(\.id)), in: model))
        #expect(note.title == "12 foreign keys")
        #expect(note.sentences.count == 9)
        #expect(note.sentences.first == "child_1.customer_id → customers.id  ON DELETE CASCADE")
        #expect(note.sentences.last == "And 4 more")
    }

    /// Only from far away, where names that would overlap are left out.
    @Test func aCardSaysItsNameWhereItMayNotBeDrawn() throws {
        let model = DiagramModel(details: [Self.table("orders", schema: "sales"), Self.table("orders", schema: "archive")], constraints: [])
        let target = DiagramTarget.table(model.tables[0].id)
        #expect(DiagramText.note(for: target, in: model, zoom: 0.3) == DiagramNote(title: "sales.orders"))
        #expect(DiagramText.note(for: target, in: model, zoom: 0.4) == nil)
    }

    @Test func theSentencesAreThereInVietnamese() throws {
        let vi = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj").flatMap(Bundle.init(path:)))
        let note = try note(Self.key(onDelete: .setNull), bundle: vi)
        #expect(note.sentences == [
            "Mỗi dòng trong orders trỏ tới đúng một dòng trong customers.",
            "Nhiều dòng trong orders có thể cùng trỏ tới một dòng trong customers.",
            "Xóa một dòng trong customers sẽ đặt customer_id thành NULL ở các dòng trong orders trỏ tới dòng đó.",
        ])
    }
}
