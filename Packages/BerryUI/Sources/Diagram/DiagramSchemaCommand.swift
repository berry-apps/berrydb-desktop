import AppKit
import BerryCore
import BerryDiagram
import BerryDriverKit
import Observation

/// A change of the tables that somebody asks for on a diagram. It is planned,
/// drawn and listed. Nothing is sent before the review.
enum DiagramSchemaCommand: Equatable {
    case newTable
    /// In the designer, with its indexes and all of its keys.
    case editTable(DiagramNodeID)
    case renameTable(DiagramNodeID)
    case removeTable(DiagramNodeID)
    case addColumn(DiagramNodeID)
    case editColumn(String, of: DiagramNodeID)
    case removeColumn(String, of: DiagramNodeID)
    /// A form for a foreign key, filled in as far as it is known.
    case addKey(from: DiagramNodeID, column: String?, to: DiagramNodeID?, referencedColumn: String?)
    /// By the id of its line.
    case editKey(String)
    case removeKey(String)
    /// A foreign key for a likely relationship.
    case declareKey(String)
    /// A table or a key is again as it is in the database.
    case takeBack(DiagramTarget)
}

/// Asks for what a change of the tables needs.
enum SchemaForm: Identifiable {
    case table(SchemaTableForm)
    case column(SchemaColumnForm)
    case key(SchemaKeyForm)

    var id: UUID {
        switch self {
        case .table(let form): form.id
        case .column(let form): form.id
        case .key(let form): form.id
        }
    }
}

/// The name of a table, which can be a new one.
@MainActor
@Observable
final class SchemaTableForm {
    nonisolated let id = UUID()
    let edits: SchemaEdits
    let isNew: Bool
    let schemas: [String]
    var design: TableDesign
    /// The tables that the server has listed.
    private let listed: Set<TableRef>
    @ObservationIgnored private let onMade: (UUID) -> Void

    init(
        _ design: TableDesign, in edits: SchemaEdits, isNew: Bool, schemas: [String] = [], listed: Set<TableRef> = [],
        onMade: @escaping (UUID) -> Void = { _ in }
    ) {
        self.design = design
        self.edits = edits
        self.isNew = isNew
        self.schemas = schemas
        self.listed = listed
        self.onMade = onMade
    }

    /// Why the name cannot be used. Nil when it can.
    var problem: String? {
        let name = design.name
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return designErrorMessage(.nameMissing) }
        let ref = TableRef(database: design.database, name: name)
        let isTaken = edits.drafts.contains { draft in
            draft.id != design.id && !edits.dropped.contains(draft.id) && draft.design.plainRef == ref
        }
        return isTaken || edits.isTaken(ref, for: design.id, among: listed) ? L("Another table has this name.") : nil
    }

    func save() {
        guard problem == nil else { return }
        let design = design
        if isNew { onMade(design.id) }
        edits.change { edited, original in
            if isNew { edited.tables.append(design) } else { edited = edited.renaming(table: design.id, to: design.name, from: original) }
        }
    }
}

@MainActor
@Observable
final class SchemaColumnForm {
    nonisolated let id = UUID()
    let edits: SchemaEdits
    let draft: TableDesignDraft
    let isNew: Bool
    var column: ColumnDesign

    init(_ column: ColumnDesign, of draft: TableDesignDraft, in edits: SchemaEdits, isNew: Bool) {
        self.column = column
        self.draft = draft
        self.edits = edits
        self.isNew = isNew
    }

    var problem: String? {
        guard !column.name.trimmingCharacters(in: .whitespaces).isEmpty else { return L("The column needs a name.") }
        let name = column.name.lowercased()
        if draft.design.columns.contains(where: { $0.id != column.id && $0.name.lowercased() == name }) {
            return designErrorMessage(.duplicateColumns)
        }
        return column.type.trimmingCharacters(in: .whitespaces).isEmpty ? L("The column needs a type.") : nil
    }

    func save() {
        guard problem == nil else { return }
        let (column, table, isNew) = (column, draft.id, isNew)
        edits.change { edited, original in
            guard let place = edited.tables.firstIndex(where: { $0.id == table }) else { return }
            guard let position = edited.tables[place].columns.firstIndex(where: { $0.id == column.id }) else {
                // An edited one that is gone was removed meanwhile.
                if isNew { edited.tables[place].columns.append(column) }
                return
            }
            // The keys and indexes on it follow its name.
            edited = edited.renaming(column: column.id, of: table, to: column.name, from: original)
            edited.tables[place].columns[position] = column
        }
    }
}

/// A foreign key, with what its two tables say about it before it is planned.
@MainActor
@Observable
final class SchemaKeyForm {
    nonisolated let id = UUID()
    let edits: SchemaEdits
    let draft: TableDesignDraft
    let isNew: Bool
    /// What it can refer to, by the names that the tables will have.
    let tables: [TableRef]
    var key: ForeignKeyDesign
    /// The table it refers to. Nil until it was read.
    private(set) var parent: TableDesign?
    /// Whether it is still to be read. Nothing is checked before that.
    private(set) var isReading: Bool
    @ObservationIgnored private let read: @MainActor (TableRef) async -> TableDesign?

    init(
        _ key: ForeignKeyDesign, of draft: TableDesignDraft, in edits: SchemaEdits, isNew: Bool, tables: [TableRef],
        read: @escaping @MainActor (TableRef) async -> TableDesign?
    ) {
        self.key = key
        self.draft = draft
        self.edits = edits
        self.isNew = isNew
        self.tables = tables
        self.read = read
        isReading = !key.referencedTable.isEmpty
    }

    var target: TableRef? {
        get {
            key.referencedTable.isEmpty ? nil : TableRef(database: key.referencedSchema ?? draft.design.database, name: key.referencedTable)
        }
        set {
            guard newValue != target else { return }
            key.referencedTable = newValue?.name ?? ""
            key.referencedSchema = newValue.flatMap { draft.design.referencedSchema(for: $0, driver: edits.driver) }
            for place in key.pairs.indices { key.pairs[place].referencedColumn = "" }
            parent = nil
            isReading = newValue != nil
        }
    }

    /// Reads the columns and the unique keys of the other table.
    func loadParent() async {
        guard isReading, let wanted = target else { return }
        let design = await read(wanted)
        guard target == wanted else { return }
        isReading = false
        parent = design
        // Most keys refer to the primary key.
        let primary = design?.columns.filter(\.isPrimaryKey).map(\.name) ?? []
        if primary.count == 1, key.pairs.count == 1, key.referencedColumn.isEmpty { key.referencedColumn = primary[0] }
    }

    var problems: [ForeignKeyProblem] {
        guard let parent else { return key.referencedTable.isEmpty ? [.incomplete] : [] }
        // A key to the table itself is about the columns that are planned.
        let other = parent.id == draft.id ? draft.design : parent
        return key.problems(in: draft.design, referencing: other, driver: edits.driver)
    }

    /// A table that could not be read is left to the server.
    var canSave: Bool { !isReading && problems.isEmpty && key.pairs.allSatisfy { !$0.column.isEmpty && !$0.referencedColumn.isEmpty } }

    func save() {
        guard canSave else { return }
        let (key, table) = (key, draft.id)
        edits.change { edited, _ in
            guard let place = edited.tables.firstIndex(where: { $0.id == table }) else { return }
            if let position = edited.tables[place].foreignKeys.firstIndex(where: { $0.id == key.id }) {
                edited.tables[place].foreignKeys[position] = key
            } else {
                edited.tables[place].foreignKeys.append(key)
            }
        }
    }
}

extension WorkspaceViewModel {
    /// Why the tables of a diagram cannot be changed. Nil when they can.
    func schemaRefusal(on state: DiagramTabState) -> String? {
        if isReadOnlySession { return ReadOnlyText.reason }
        if isConnectionLost { return L("The connection was lost. What is planned stays, and the tables can be changed once it is open again.") }
        if !canCreateTables { return L("This database has no statements for changing a table.") }
        if state.otherDatabase != nil { return L("The connection is in another database than this diagram.") }
        return state.hasGroups ? L("The cards stand for groups. Open one to change its tables.") : nil
    }

    /// Plans what was asked for, or opens the form for it.
    @discardableResult
    func plan(_ command: DiagramSchemaCommand, on state: DiagramTabState) -> Task<Void, Never>? {
        guard schemaRefusal(on: state) == nil else { return nil }
        let edits = plannedSchema(in: state.subject.catalog)
        return edits.start { [weak self] in await self?.carryOut(command, on: state, in: edits) }
    }

    private func carryOut(_ command: DiagramSchemaCommand, on state: DiagramTabState, in edits: SchemaEdits) async {
        edits.failure = nil
        switch command {
        case .newTable:
            let form = SchemaTableForm(
                newTable(on: state), in: edits, isNew: true, schemas: availableSchemas, listed: listedTables(objects)
            ) { [weak state] in state?.madeTables.insert($0) }
            state.schemaForm = .table(form)
        case .editTable(let node):
            guard let draft = await takeUp(node, on: state, in: edits) else { return }
            open(from: WorkspaceTab.diagram(state).id) { showDesigner(draft) }
        case .renameTable(let node):
            guard let draft = await takeUp(node, on: state, in: edits) else { return }
            state.schemaForm = .table(SchemaTableForm(draft.design, in: edits, isNew: false, listed: listedTables(objects)))
        case .removeTable(let node):
            guard let draft = await takeUp(node, on: state, in: edits), await takeReferring(to: draft, in: edits) else { return }
            remove(draft, in: edits)
        case .addColumn(let node):
            guard let draft = await takeUp(node, on: state, in: edits) else { return }
            state.schemaForm = .column(SchemaColumnForm(ColumnDesign(), of: draft, in: edits, isNew: true))
        case .editColumn(let name, let node):
            guard let draft = await takeUp(node, on: state, in: edits), let column = designColumn(name, of: draft) else { return }
            state.schemaForm = .column(SchemaColumnForm(column, of: draft, in: edits, isNew: false))
        case .removeColumn(let name, let node):
            guard let draft = await takeUp(node, on: state, in: edits), let column = designColumn(name, of: draft),
                  await takeReferring(to: draft, column: draft.original.columns.first { $0.id == column.id }?.name, in: edits) else { return }
            edits.change { $0 = $0.removing(column: column.id, of: draft.id, from: $1) }
        case .addKey(let node, let column, let parent, let referencedColumn):
            var key = ForeignKeyDesign(column: column ?? "", referencedColumn: referencedColumn ?? "")
            guard let draft = await takeUp(node, on: state, in: edits) else { return }
            if let parent, let ref = plannedName(of: parent, on: state, in: edits) { refer(&key, to: ref, from: draft, in: edits) }
            openKeyForm(key, of: draft, isNew: true, on: state, in: edits)
        case .editKey(let line):
            guard let (draft, id) = await plannedKey(of: line, on: state, in: edits),
                  let key = draft.design.foreignKeys.first(where: { $0.id == id }) else { return }
            openKeyForm(key, of: draft, isNew: false, on: state, in: edits)
        case .removeKey(let line):
            guard let (draft, id) = await plannedKey(of: line, on: state, in: edits) else { return }
            edits.change { edited, _ in
                guard let place = edited.tables.firstIndex(where: { $0.id == draft.id }) else { return }
                edited.tables[place].foreignKeys.removeAll { $0.id == id }
            }
        case .declareKey(let line):
            guard let guess = state.drawing?.model.guesses.first(where: { $0.id == line }),
                  let draft = await takeUp(guess.child, on: state, in: edits) else { return }
            var key = ForeignKeyDesign()
            key.pairs = guess.constraint.pairs.map { .init(column: $0.column, referencedColumn: $0.referencedColumn ?? "") }
            if let ref = plannedName(of: guess.parent, on: state, in: edits) { refer(&key, to: ref, from: draft, in: edits) }
            openKeyForm(key, of: draft, isNew: true, on: state, in: edits)
        case .takeBack(.table(let node)):
            guard let id = edits.plan?.table(on: node), let planned = edits.tables.first(where: { $0.id == id }) else { return }
            takeBack(planned, in: edits)
        case .takeBack(.keys(let lines)):
            guard let plan = edits.plan, let line = state.drawing?.model.relationships.first(where: { lines.contains($0.id) }),
                  let (table, key) = plan.key(of: line), let planned = edits.tables.first(where: { $0.id == table }) else { return }
            // A key can go only because its table does.
            guard let edit = planned.edits.first(where: { $0.subject == .foreignKey(key) }) else { return takeBack(planned, in: edits) }
            edits.change { $0 = $0.taking(back: edit, of: table, from: $1) }
        case .takeBack: break
        }
    }

    /// All that is planned for one table.
    func takeBack(_ table: PlannedTable, in edits: SchemaEdits) {
        edits.change { edited, original in
            if table.isRemoved || table.draft.createsTable {
                for edit in table.edits where edit.subject == .table { edited = edited.taking(back: edit, of: table.id, from: original) }
            } else {
                for edit in table.edits { edited = edited.taking(back: edit, of: table.id, from: original) }
            }
        }
        if table.draft.createsTable, edits.draftWith(id: table.id) == nil { closeDesigner(of: table.draft) }
    }

    private func newTable(on state: DiagramTabState) -> TableDesign {
        let schema: String? = switch state.subject {
        case .schema(let schema, _, _): schema
        case .table(let table): table.database
        case .group(let tables, _, let schema, _): schema ?? tables.first?.database
        case .saved(_, let tables, _, _): tables.first?.database
        }
        return TableDesign(
            database: schema ?? availableSchemas.first,
            columns: [ColumnDesign(name: "id", type: "INTEGER", isNullable: false, isPrimaryKey: true)], catalog: state.subject.catalog
        )
    }

    // MARK: Reading the tables

    /// The draft of a card's table. It is read unless something is planned
    /// for it, so that no change is worked out from an old reading.
    private func takeUp(_ node: DiagramNodeID, on state: DiagramTabState, in edits: SchemaEdits) async -> TableDesignDraft? {
        if let id = DiagramPlan.newTable(node) { return edits.draftWith(id: id) }
        guard let object = table(node, on: state) else { return nil }
        return await takeUp(object.ref, in: edits)
    }

    private func takeUp(_ table: TableRef, in edits: SchemaEdits) async -> TableDesignDraft? {
        let plain = TableRef(database: table.database, name: table.name)
        if let known = edits.draftOf(plain), known.hasEdits || edits.dropped.contains(known.id) { return known }
        let object = SchemaObject(kind: .table, name: table.name, database: table.database, catalog: edits.database)
        let read = await tableDesign(of: object)
        guard !Task.isCancelled else { return nil }
        guard let design = read, !design.columns.isEmpty else {
            edits.failure = L("The table “\(table.name)” could not be read, so nothing was planned for it.")
            return nil
        }
        // Somebody can have changed it while it was read.
        return edits.take(design)
    }

    /// Takes up every table whose keys refer to this one, also those that are
    /// not on the diagram: the keys go before the table or the column can.
    private func takeReferring(to draft: TableDesignDraft, column: String? = nil, in edits: SchemaEdits) async -> Bool {
        guard !draft.createsTable, let catalog else { return draft.createsTable }
        let own = draft.original.plainRef
        do {
            let keys = try await catalog.keys(touching: TableRef(database: own.database, name: own.name, catalog: edits.database))
            let sources = Set(keys.filter { $0.isTo(own, column: column) && $0.source != own }.map(\.source))
            // One connection answers one after another.
            for (count, source) in sources.enumerated() {
                guard !Task.isCancelled else { return false }
                edits.reading?.total = sources.count
                edits.reading?.done = count
                guard await takeUp(source, in: edits) != nil else { return false }
            }
            return !Task.isCancelled
        } catch {
            guard !Task.isCancelled else { return false }
            edits.failure = L("The foreign keys that refer to “\(own.name)” could not be read: \(error.localizedDescription)")
            return false
        }
    }

    private func remove(_ draft: TableDesignDraft, in edits: SchemaEdits) {
        edits.change { $0 = $0.removing(table: draft.id, of: $1) }
        // It would show a table that is to go as one that stays.
        draft.isHeldByDiagram = true
        closeDesigner(of: draft)
    }

    /// A column by the name that its row has.
    private func designColumn(_ name: String, of draft: TableDesignDraft) -> ColumnDesign? {
        draft.design.columns.first { $0.name == name } ?? draft.original.columns.first { $0.name == name }
    }

    /// The key that a line stands for, with the draft of its table.
    private func plannedKey(of line: String, on state: DiagramTabState, in edits: SchemaEdits) async -> (TableDesignDraft, UUID)? {
        guard let drawn = state.drawing?.model.relationships.first(where: { $0.id == line }),
              let draft = await takeUp(drawn.child, on: state, in: edits) else { return nil }
        if let known = edits.plan?.key(of: drawn), known.table == draft.id { return (draft, known.key) }
        let key = draft.original.foreignKeys.first { $0.isSame(as: drawn.constraint, in: draft.original) }
        if key == nil { edits.failure = L("The foreign key is not in the database any more. Reload the diagram.") }
        return key.map { (draft, $0.id) }
    }

    /// What the table of a card is called after the changes.
    private func plannedName(of node: DiagramNodeID, on state: DiagramTabState, in edits: SchemaEdits) -> TableRef? {
        if let id = edits.plan?.table(on: node), let draft = edits.draftWith(id: id) { return draft.design.plainRef }
        return table(node, on: state).map { TableRef(database: $0.database, name: $0.name) }
    }

    private func refer(_ key: inout ForeignKeyDesign, to table: TableRef, from draft: TableDesignDraft, in edits: SchemaEdits) {
        key.referencedTable = table.name
        key.referencedSchema = draft.design.referencedSchema(for: table, driver: edits.driver)
    }

    private func openKeyForm(
        _ key: ForeignKeyDesign, of draft: TableDesignDraft, isNew: Bool, on state: DiagramTabState, in edits: SchemaEdits
    ) {
        let drafts = edits.drafts.filter { $0.createsTable || $0.hasEdits }
        let former = Set(drafts.filter { !$0.createsTable }.map(\.original.plainRef))
            .union(edits.drafts.filter { edits.dropped.contains($0.id) }.map(\.original.plainRef))
        let kept = draft.design.referenceChoices(among: referenceableTables).map { TableRef(database: $0.database, name: $0.name) }
        let planned = drafts.filter { !edits.dropped.contains($0.id) && !$0.design.name.isEmpty }.map(\.design.plainRef)
        let offered: Set<TableRef> = Set(kept).subtracting(former).union(planned)
        let names = offered.sorted { ($0.database ?? "", $0.name) < ($1.database ?? "", $1.name) }
        let form = SchemaKeyForm(key, of: draft, in: edits, isNew: isNew, tables: names) { [weak self, weak edits] table in
            guard let self, let edits else { return nil }
            let known = edits.drafts.first { !edits.dropped.contains($0.id) && $0.design.plainRef == table }
            if let known, known.createsTable || known.hasEdits { return known.design }
            return await tableDesign(of: SchemaObject(kind: .table, name: table.name, database: table.database, catalog: edits.database))
        }
        state.schemaForm = .key(form)
    }

    // MARK: Review

    /// Reads every table of the plan again, and then shows the statements, or
    /// what somebody else changed since.
    func reviewPlannedSchema(on state: DiagramTabState) async {
        let edits = plannedSchema(in: state.subject.catalog)
        guard schemaRefusal(on: state) == nil, !edits.isChecking, edits.reading == nil, edits.allowsReview(of: edits.tables) else { return }
        edits.isChecking = true
        defer { edits.isChecking = false }
        edits.failure = nil
        if edits.isUnread {
            let givenUp = await readAgain(edits)
            if edits.isUnread || !givenUp.isEmpty {
                edits.failure = PlanAfterRun(givenUp: givenUp, isUnread: edits.isUnread).warning
                return
            }
        }
        // What was confirmed before the reading has to be confirmed again.
        guard edits.allowsReview(of: edits.tables) else { return }
        do {
            edits.conflicts = try await conflicts(in: edits)
        } catch {
            edits.failure = L("The tables could not be read again, so there is no review yet: \(error.localizedDescription)")
            return
        }
        guard edits.conflicts.isEmpty else {
            NSAccessibility.announce(L("Tables of the plan were changed in the database meanwhile."))
            return
        }
        // Somebody can have gone on in a designer meanwhile.
        guard edits.allowsReview(of: edits.tables) else { return }
        if let message = await takenNameReason(in: edits) {
            edits.failure = message
            return
        }
        if let message = unsavedGridReason(in: edits.alteration, isPlanned: true) {
            edits.failure = message
            return
        }
        state.schemaReview = review(edits.alteration, isPlanned: true) { [weak state] in state?.schemaReview = nil }
        if state.schemaReview == nil { edits.failure = L("No connection") }
    }

    private func listedTables(_ objects: [SchemaObject]) -> Set<TableRef> {
        Set(objects.filter { $0.kind == .table }.map { TableRef(database: $0.database, name: $0.name) })
    }

    /// A table gets the name of one that nothing is planned for. The server
    /// would refuse it, on MySQL and MariaDB with a part applied by then.
    private func takenNameReason(in edits: SchemaEdits) async -> String? {
        // It was read for the comparison just now.
        let listed = listedTables((try? await catalog?.objects()) ?? objects)
        for draft in edits.drafts where !draft.createsTable && !edits.dropped.contains(draft.id) {
            let (former, name) = (draft.original.plainRef, draft.design.plainRef)
            guard name != former, edits.isTaken(name, for: draft.id, among: listed) else { continue }
            return L("“\(former.name)” cannot be renamed to “\(name.name)”: another table has this name.")
        }
        return nil
    }

    /// Edits of rows are written for the name and the columns of before. The
    /// run would close a grid with some when another table takes its name,
    /// whoever starts it. A plan also waits for those of the tables it removes
    /// or renames, which would stay in a grid of a table that is gone.
    func unsavedGridReason(in alteration: TableAlteration, isPlanned: Bool) -> String? {
        let database = databaseKey(alteration.database)
        let (before, after) = (alteration.original.tables, alteration.edited.tables)
        if isPlanned {
            for table in before where stagedGrid(of: table.plainRef, in: database) != nil {
                let name = table.name
                if alteration.edited.dropped.contains(table.id) {
                    return L("The open tab of table \"\(name)\" has unsaved changes. Save or discard them before the table is removed.")
                }
                if let next = after.first(where: { $0.id == table.id }), next.name != name { return unsavedGridMessage(name) }
            }
        }
        for table in after where !before.contains(where: { $0.id == table.id && $0.name == table.name }) {
            guard stagedGrid(of: table.plainRef, in: database) != nil else { continue }
            let name = table.name
            if before.contains(where: { $0.plainRef == table.plainRef }) { return unsavedGridMessage(name) }
            return L("The open tab of table \"\(name)\" has unsaved changes for a table that had this name before. Discard them before another table gets the name.")
        }
        return nil
    }

    private func conflicts(in edits: SchemaEdits) async throws -> [SchemaConflict] {
        guard let catalog else { throw DriverError.notConnected }
        let listed = try await catalog.objects(forceRefresh: true)
        var found: [SchemaConflict] = []
        let planned = Set(edits.tables.map(\.id))
        for draft in edits.drafts where planned.contains(draft.id) {
            let ref = draft.createsTable ? draft.design.plainRef : draft.original.plainRef
            if draft.createsTable {
                // The list tells most names apart without a reading of each.
                guard listed.contains(where: { $0.kind == .table && $0.name == ref.name && $0.database == ref.database }) else { continue }
                let current = try await currentDesign(of: ref, in: edits)
                if let current { found.append(SchemaConflict(id: draft.id, name: ref.name, kind: .exists, current: current)) }
                continue
            }
            guard let current = try await currentDesign(of: ref, in: edits) else {
                found.append(SchemaConflict(id: draft.id, name: ref.name, kind: .missing, current: nil))
                continue
            }
            if let differences = draft.original.differences(in: current, driver: edits.driver) {
                found.append(SchemaConflict(id: draft.id, name: ref.name, kind: .changed(differences), current: current))
                continue
            }
            guard edits.dropped.contains(draft.id) else { continue }
            let keys = try await catalog.keys(touching: TableRef(database: ref.database, name: ref.name, catalog: edits.database))
            let sources = Set(keys.filter { $0.isTo(ref, column: nil) && $0.source != ref }.map(\.source))
            // Those that are part of the plan are compared by themselves.
            let others = sources.filter { source in
                guard let draft = edits.draftOf(source) else { return true }
                return !planned.contains(draft.id)
            }
            if !others.isEmpty {
                let names = others.map(\.name).sorted()
                found.append(SchemaConflict(id: draft.id, name: ref.name, kind: .referredTo(by: names), current: current))
            }
        }
        return found
    }

    /// Goes on with the table as it is now: with what is planned for it, or
    /// without.
    func settle(_ conflict: SchemaConflict, keepingPlan: Bool, in edits: SchemaEdits) async {
        guard let draft = edits.draftWith(id: conflict.id) else {
            edits.conflicts.removeAll { $0.id == conflict.id }
            return
        }
        switch (conflict.kind, conflict.current) {
        case (.changed, let current?):
            if keepingPlan { rebase(draft, onto: current, in: edits) } else { edits.restart(draft, from: current) }
        case (.exists, let current?):
            closeDesigner(of: draft)
            if keepingPlan { edits.adopt(current, for: draft) } else { edits.change { $0 = $0.removing(table: draft.id, of: $1) } }
        case (.referredTo, _):
            if keepingPlan {
                edits.isChecking = true
                defer { edits.isChecking = false }
                guard await takeReferring(to: draft, in: edits) else { return }
                edits.change { $0 = $0.removing(table: draft.id, of: $1) }
            } else if let table = edits.tables.first(where: { $0.id == draft.id }) {
                takeBack(table, in: edits)
            }
        case (.missing, _), (_, nil):
            closeDesigner(of: draft)
            edits.forget([draft.id])
        }
        edits.conflicts.removeAll { $0.id == conflict.id }
    }
}

private extension ForeignKeyConstraint {
    func isTo(_ table: TableRef, column: String?) -> Bool {
        guard target.name == table.name, target.database == table.database else { return false }
        // One with hidden columns can refer to any.
        guard let column, isWhole else { return true }
        return pairs.contains { $0.referencedColumn == nil || $0.referencedColumn == column }
    }
}
