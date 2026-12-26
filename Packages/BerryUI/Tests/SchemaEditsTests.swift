import BerryDiagram
import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What is planned for the tables of a database, and what undo, a later
/// reading and the diagram make of it.
@MainActor
@Suite("Planned schema edits")
struct SchemaEditsTests {
    private func emptyPlan(_ driver: DriverID = .postgres) -> SchemaEdits { SchemaEdits(database: nil, driver: driver) }

    private func table(_ name: String, _ columns: [String] = ["id", "name"], referring parent: String? = nil) -> TableDesign {
        var design = TableDesign(
            name: name, columns: columns.map { ColumnDesign(name: $0, type: "int", isNullable: $0 != "id", isPrimaryKey: $0 == "id") }
        )
        if let parent {
            design.foreignKeys = [ForeignKeyDesign(column: columns[1], referencedTable: parent, referencedColumn: "id")]
            design.foreignKeys[0].constraintName = "\(name)_key"
        }
        return design
    }

    private func addColumn(_ name: String, to draft: TableDesignDraft, in edits: SchemaEdits) {
        edits.change { edited, _ in
            guard let place = edited.tables.firstIndex(where: { $0.id == draft.id }) else { return }
            edited.tables[place].columns.append(ColumnDesign(name: name, type: "int"))
        }
    }

    // MARK: One draft

    @Test func aTableHasOneDraft() {
        let edits = emptyPlan()
        let first = edits.take(table("t"))
        addColumn("added", to: first, in: edits)
        // Read again, with other ids for the same columns.
        let second = edits.take(table("t"))
        #expect(first === second)
        #expect(second.design.columns.map(\.name) == ["id", "name", "added"])
        #expect(edits.drafts.count == 1)
    }

    @Test func aTableWithoutEditsGoesOnWithTheLaterReading() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        #expect(edits.take(table("t", ["id", "name", "later"])) === draft)
        #expect(draft.design.columns.map(\.name) == ["id", "name", "later"])
        #expect(!edits.hasEdits && edits.plan == nil && edits.tables.isEmpty)
    }

    // MARK: Undo

    @Test func everyChangeCanBeUndoneAndDoneAgain() {
        let edits = emptyPlan()
        let (customers, orders) = (edits.take(table("customers")), edits.take(table("orders", ["id", "customer_id"], referring: "customers")))
        let new = table("made")
        addColumn("added", to: customers, in: edits)
        edits.change { $0 = $0.renaming(table: orders.id, to: "sales", from: $1) }
        edits.change { edited, _ in edited.tables.append(new) }
        edits.change { $0 = $0.removing(table: customers.id, of: $1) }
        #expect(edits.done.count == 4)
        #expect(orders.design.foreignKeys.isEmpty)
        let last = edits.edited

        for _ in 0..<4 { edits.undo() }
        #expect(!edits.hasEdits && edits.done.isEmpty)
        #expect(edits.edited == edits.original)
        for _ in 0..<4 { edits.redo() }
        #expect(edits.edited == last)
        #expect(edits.undone.isEmpty)
    }

    @Test func whatIsTypedInADesignerIsAStepOfItsOwn() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        addColumn("one", to: draft, in: edits)
        draft.design.name = "typed"
        addColumn("two", to: draft, in: edits)
        edits.undo()
        #expect(draft.design.name == "typed" && draft.design.columns.count == 3)
        edits.undo()
        #expect(draft.design.name == "t" && draft.design.columns.count == 3)
        edits.undo()
        #expect(!edits.hasEdits)
    }

    @Test func aChangeThatChangesNothingIsNoStep() {
        let edits = emptyPlan()
        _ = edits.take(table("t"))
        edits.change { _, _ in }
        #expect(edits.done.isEmpty)
    }

    /// The steps of the diagram and those of the plan are undone in the order
    /// in which they were made.
    @Test func theLastStepIsUndoneFirst() {
        let first = DiagramSteps.next()
        let edits = emptyPlan()
        addColumn("added", to: edits.take(table("t")), in: edits)
        #expect(edits.done.last.map { $0.stamp > first } == true)
        #expect(edits.done.last.map { DiagramSteps.next() > $0.stamp } == true)
    }

    // MARK: Review

    @Test func whatIsDeletedHasToBeConfirmedByName() {
        let edits = emptyPlan()
        let (kept, gone) = (edits.take(table("kept")), edits.take(table("gone")))
        edits.change { $0 = $0.removing(table: gone.id, of: $1) }
        edits.change { $0 = $0.removing(column: kept.original.columns[1].id, of: kept.id, from: $1) }
        #expect(edits.tables.map(\.name) == ["kept", "gone"])
        #expect(!edits.allowsReview(of: edits.tables))
        edits.acknowledge(gone.id, true)
        #expect(!edits.allowsReview(of: edits.tables))
        kept.acknowledgedDrops = ["name"]
        #expect(edits.allowsReview(of: edits.tables))

        // A tick is for what was planned when it was set.
        edits.undo()
        edits.redo()
        #expect(!edits.allowsReview(of: edits.tables))
    }

    @Test func nothingIsReviewedWhileAnEditCannotBeMade() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        edits.change { edited, _ in edited.tables[0].foreignKeys = [ForeignKeyDesign(column: "name")] }
        #expect(edits.tables.first?.blocked.isEmpty == false)
        #expect(!edits.allowsReview(of: edits.tables))
        #expect(SchemaChangesBar.reason(in: edits.tables, of: edits) != nil)
        if let blocked = edits.tables.first?.blocked.first {
            edits.change { $0 = $0.taking(back: blocked, of: draft.id, from: $1) }
        }
        #expect(!edits.hasEdits)
    }

    @Test func theStatementsAreOfTheTablesWithEditsOnly() {
        let edits = emptyPlan()
        let (draft, other) = (edits.take(table("t")), edits.take(table("other")))
        edits.change { $0 = $0.renaming(table: draft.id, to: "u", from: $1) }
        #expect(edits.alteration.original.tables.map(\.id) == [draft.id])
        #expect(edits.alteration.plan.changes == [.renameTable(TableRef(name: "t"), to: "u")])
        #expect(!edits.alteration.edited.tables.contains { $0.id == other.id })
    }

    // MARK: A table that changed meanwhile

    @Test func editsGoOnFromALaterReading() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        addColumn("mine", to: draft, in: edits)
        edits.rebase(draft, onto: table("t", ["id", "name", "theirs"]))
        #expect(draft.original.columns.map(\.name) == ["id", "name", "theirs"])
        #expect(draft.design.columns.map(\.name) == ["id", "name", "theirs", "mine"])
        edits.undo()
        #expect(draft.design == draft.original)
        #expect(!edits.hasEdits)
    }

    /// What was confirmed was another state of the table.
    @Test func aLaterReadingHasToBeConfirmedAgain() {
        let edits = emptyPlan()
        let (gone, kept) = (edits.take(table("gone")), edits.take(table("kept")))
        edits.change { $0 = $0.removing(table: gone.id, of: $1) }
        edits.change { $0 = $0.removing(column: kept.original.columns[1].id, of: kept.id, from: $1) }
        edits.acknowledge(gone.id, true)
        kept.acknowledgedDrops = ["name"]
        #expect(edits.allowsReview(of: edits.tables))
        edits.rebase(gone, onto: table("gone", ["id", "name", "theirs"]))
        #expect(edits.acknowledged.isEmpty && edits.dropped == [gone.id])
        edits.acknowledge(gone.id, true)
        edits.rebase(kept, onto: table("kept", ["id", "name", "theirs"]))
        #expect(kept.acknowledgedDrops.isEmpty && !edits.allowsReview(of: edits.tables))
    }

    /// The server's version of the table counts, and undo brings the plan back.
    @Test func aPlanThatIsGivenUpLeavesTheLaterReading() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        addColumn("mine", to: draft, in: edits)
        edits.restart(draft, from: table("t", ["id", "name", "theirs"]))
        #expect(!edits.hasEdits)
        #expect(draft.design.columns.map(\.name) == ["id", "name", "theirs"])
        edits.undo()
        #expect(draft.design.columns.map(\.name) == ["id", "name", "theirs", "mine"])
    }

    /// The parent was renamed by statements that ran, in a designer or as the
    /// first part of a plan.
    @Test func plannedKeysFollowARenameThatRan() {
        let edits = emptyPlan()
        let orders = edits.take(table("orders", ["id", "customer_id"]))
        let invoices = edits.take(table("invoices", ["id", "customer_id"], referring: "customers"))
        edits.change { edited, _ in
            edited.tables[0].foreignKeys = [ForeignKeyDesign(column: "customer_id", referencedTable: "customers", referencedColumn: "id")]
        }
        addColumn("note", to: invoices, in: edits)
        edits.follow([
            .renameTable(TableRef(name: "customers"), to: "clients"), .renameColumn(TableRef(name: "clients"), from: "id", to: "number"),
        ], of: TableAlteration(original: SchemaDesign(tables: []), edited: SchemaDesign(tables: []), driver: .postgres))
        #expect(orders.design.foreignKeys.map(\.referencedTable) == ["clients"])
        #expect(orders.design.foreignKeys.first?.referencedColumn == "number")
        // One that was read is read again with the names it has by now.
        #expect(invoices.design.foreignKeys == invoices.original.foreignKeys)
        edits.undo()
        edits.undo()
        #expect(!edits.hasEdits)
        edits.redo()
        #expect(orders.design.foreignKeys.map(\.referencedTable) == ["clients"])
    }

    @Test func aTableThatWasMadeMeanwhileIsEditedFromThen() {
        let edits = emptyPlan()
        let new = table("made", ["id", "name"])
        edits.change { edited, _ in edited.tables.append(new) }
        guard let draft = edits.draftWith(id: new.id) else { Issue.record("no draft"); return }
        let adopted = edits.adopt(table("made", ["id"]), for: draft)
        #expect(!adopted.createsTable && adopted.id == new.id)
        #expect(edits.tables.flatMap(\.edits).map(\.name) == ["name"])
    }

    @Test func givingAnEditUpLeavesTheOthers() {
        let edits = emptyPlan()
        let (one, two) = (edits.take(table("one")), edits.take(table("two")))
        addColumn("a", to: one, in: edits)
        addColumn("b", to: two, in: edits)
        edits.forget([one.id])
        #expect(edits.tables.map(\.name) == ["two"])
        edits.undo()
        #expect(!edits.hasEdits)
        // The step of the other table is gone with it.
        #expect(edits.done.isEmpty)
    }

    // MARK: On the diagram

    @Test func theDiagramShowsThePlan() throws {
        let edits = emptyPlan()
        let customers = edits.take(table("customers"))
        let orders = edits.take(table("orders", ["id", "customer_id"], referring: "customers"))
        let model = DiagramModel(
            details: ["customers", "orders"].map { name in
                TableDetail(
                    ref: TableRef(name: name),
                    columns: (name == "orders" ? ["id", "customer_id"] : ["id", "name"]).map {
                        ColumnInfo(name: $0, declaredType: "int", isNullable: $0 != "id", defaultValue: nil, isPrimaryKey: $0 == "id")
                    },
                    indexes: [], foreignKeys: []
                )
            },
            constraints: [ForeignKeyConstraint(
                source: TableRef(name: "orders"), target: TableRef(name: "customers"), name: "orders_key", ordinal: 0,
                pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: true, isValidated: true
            )]
        )
        let new = table("made", ["id", "order_id"], referring: "orders")
        addColumn("added", to: orders, in: edits)
        edits.change { edited, _ in edited.tables.append(new) }
        var plan = try #require(edits.plan)
        var shown = plan.applied(to: model)
        let card = DiagramPlan.node(ofNew: new.id)
        #expect(shown.tables.first { $0.id == orders.original.node }?.mark == .changed)
        #expect(shown.tables.first { $0.id == orders.original.node }?.columns.last?.mark == .added)
        #expect(shown.tables.first { $0.id == customers.original.node }?.mark == nil)
        #expect(shown.tables.first { $0.id == card }?.mark == .added)
        let line = try #require(shown.relationships.first { $0.child == card })
        #expect(line.mark == .added && line.parent == orders.original.node)
        #expect(plan.key(of: line).map { [$0.table, $0.key] } == [new.id, new.foreignKeys[0].id])

        edits.change { $0 = $0.removing(table: customers.id, of: $1) }
        plan = try #require(edits.plan)
        shown = plan.applied(to: model)
        #expect(shown.tables.first { $0.id == customers.original.node }?.mark == .removed)
        #expect(shown.relationships.first { $0.child == orders.original.node }?.mark == .removed)
        #expect(plan.table(on: customers.original.node) == customers.id)
    }

    // MARK: Forms

    @Test func aFormSaysWhyANameCannotBeUsed() {
        let edits = emptyPlan()
        _ = edits.take(table("taken"))
        let form = SchemaTableForm(TableDesign(columns: [ColumnDesign(name: "id")]), in: edits, isNew: true)
        #expect(form.problem != nil)
        form.save()
        #expect(!edits.hasEdits)
        form.design.name = "taken"
        #expect(form.problem != nil)
        form.design.name = "free"
        #expect(form.problem == nil)
        form.save()
        #expect(edits.tables.map(\.name) == ["free"])
    }

    @Test func aColumnIsAddedAndRenamedFromItsForm() {
        let edits = emptyPlan()
        let draft = edits.take(table("t"))
        let new = SchemaColumnForm(ColumnDesign(name: "Name"), of: draft, in: edits, isNew: true)
        #expect(new.problem != nil)
        new.column.name = "note"
        new.save()
        #expect(draft.design.columns.map(\.name) == ["id", "name", "note"])
        let form = SchemaColumnForm(draft.design.columns[1], of: draft, in: edits, isNew: false)
        form.column.name = "title"
        form.save()
        #expect(edits.alteration.plan.changes.contains(.renameColumn(TableRef(name: "t"), from: "name", to: "title")))
    }

    @Test func aKeyIsCheckedBeforeItIsPlanned() async {
        let edits = emptyPlan()
        let draft = edits.take(table("orders", ["id", "customer_id"]))
        let parent = table("customers")
        let form = SchemaKeyForm(
            ForeignKeyDesign(column: "customer_id"), of: draft, in: edits, isNew: true, tables: [parent.plainRef]
        ) { $0 == parent.plainRef ? parent : nil }
        #expect(!form.canSave)
        form.target = parent.plainRef
        // Nothing can be said before the table was read.
        #expect(form.isReading && !form.canSave)
        await form.loadParent()
        #expect(form.key.referencedColumn == "id")
        #expect(form.canSave)
        form.key.referencedColumn = "name"
        #expect(form.problems == [.targetNotUnique(["name"])])
        form.save()
        #expect(!edits.hasEdits)
        form.key.referencedColumn = "id"
        form.save()
        #expect(draft.design.foreignKeys.map(\.referencedTable) == ["customers"])
    }

    // MARK: Texts

    @Test func everyTextIsThereInBothLanguages() throws {
        let bundles = try ["en", "vi"].map { language in
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            return try #require(Bundle(path: path))
        }
        let subjects: [BlockedEdit.Subject] = [.table, .column(UUID()), .index(UUID()), .foreignKey(UUID()), .primaryKey, .check(UUID())]
        for subject in subjects {
            for kind in DesignEdit.Kind.allCases {
                let edit = DesignEdit(subject: subject, kind: kind, name: "x", formerName: "y")
                #expect(plannedEditText(edit, bundle: bundles[0]) != plannedEditText(edit, bundle: bundles[1]))
            }
        }
        let problems: [ForeignKeyProblem] = [
            .incomplete, .columnMissing("a"), .referencedColumnMissing("a"), .targetNotUnique(["a", "b"]), .emptiesRequiredColumn("a"),
            .typesDiffer(column: "a", type: "int", referencedColumn: "b", referencedType: "text"),
        ]
        for problem in problems {
            #expect(foreignKeyProblemText(problem, bundle: bundles[0]) != foreignKeyProblemText(problem, bundle: bundles[1]))
        }
        for kind in [SchemaConflict.Kind.changed([]), .missing, .exists, .referredTo(by: ["a", "b"])] {
            let conflict = SchemaConflict(id: UUID(), name: "t", kind: kind, current: nil)
            #expect(schemaConflictText(conflict, bundle: bundles[0]) != schemaConflictText(conflict, bundle: bundles[1]))
        }
    }
}
