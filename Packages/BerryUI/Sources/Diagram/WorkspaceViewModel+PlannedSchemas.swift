import BerryCore
import BerryDiagram
import BerryDriverKit

struct PlannedSchemaKey: Hashable {
    /// Nil for a connection that is not saved.
    let profile: UUID?
    let database: String?
}

/// Where the changes that are planned for tables live, and what becomes of
/// them when tabs close, a connection ends or statements ran.
extension WorkspaceViewModel {
    /// What is planned for a database of the open connection. `database` is a
    /// name as in `TableRef.catalog`.
    func plannedSchema(in database: String?) -> SchemaEdits {
        let key = PlannedSchemaKey(profile: activeProfileID, database: database)
        if let known = plannedSchemas[key] { return known }
        let edits = SchemaEdits(database: database, driver: session?.config.driver ?? .sqlite)
        if session != nil { plannedSchemas[key] = edits }
        return edits
    }

    /// What a diagram draws over the tables it read.
    func plan(for state: DiagramTabState) -> DiagramPlan? {
        let edits = plannedSchema(in: state.subject.catalog)
        guard let plan = edits.plan else { return nil }
        var shown = state.madeTables
        if case .schema(let schema, _, _) = state.subject {
            for draft in edits.drafts where draft.createsTable && draft.design.database == schema { shown.insert(draft.id) }
        }
        return plan.showing(shown)
    }

    private func diagrams(of database: String?) -> [DiagramTabState] {
        tabs.compactMap { tab in
            guard case .diagram(let state) = tab, state.subject.catalog == database else { return nil }
            return state
        }
    }

    /// The new tables of the diagrams, for the keys of a designer.
    var tablesPlannedOnDiagrams: [TableRef] {
        let open = tabs.compactMap { tab -> UUID? in
            if case .alterTable(let draft) = tab { draft.id } else { nil }
        }
        let own = plannedSchemas.filter { $0.key.profile == activeProfileID }.values
        return own.flatMap { edits in
            edits.drafts.filter { $0.createsTable && !$0.design.name.isEmpty && !open.contains($0.id) }.map { draft in
                TableRef(database: draft.design.database, name: draft.design.name, catalog: draft.design.catalog)
            }
        }
    }

    // MARK: Closing

    /// A designer closed. What a diagram holds stays there, and the rest goes
    /// with it.
    func forgetUnlessHeld(_ draft: TableDesignDraft) {
        guard !draft.isHeldByDiagram else { return }
        for edits in plannedSchemas.values where edits.draftWith(id: draft.id) === draft && !edits.dropped.contains(draft.id) {
            edits.forget([draft.id])
        }
    }

    /// A diagram closed. With the last one of its database nothing lists the
    /// planned changes any more: those of an open designer stay with that,
    /// and the others were given up.
    func releasePlannedSchema(in database: String?) {
        let key = PlannedSchemaKey(profile: activeProfileID, database: database)
        guard let edits = plannedSchemas[key], diagrams(of: database).isEmpty else { return }
        let designers = openDrafts
        var given: Set<UUID> = []
        for draft in edits.drafts {
            draft.isHeldByDiagram = false
            if !designers.contains(where: { $0 === draft }) || edits.dropped.contains(draft.id) { given.insert(draft.id) }
        }
        edits.forget(given)
    }

    private var openDrafts: [TableDesignDraft] {
        tabs.compactMap { tab in
            if case .alterTable(let draft) = tab { draft } else { nil }
        }
    }

    /// Every tab is about to go with its connection. What the diagrams hold
    /// stays for when the connection is open again.
    func keepPlannedSchemas() {
        for (key, edits) in plannedSchemas {
            guard key.profile != nil, key.profile == activeProfileID else {
                if key.profile == nil { plannedSchemas[key] = nil }
                continue
            }
            edits.forget(Set(edits.drafts.filter { !$0.isHeldByDiagram && !edits.dropped.contains($0.id) }.map(\.id)))
            guard edits.hasEdits else {
                plannedSchemas[key] = nil
                continue
            }
            let open = diagrams(of: key.database)
            // A second attempt to connect finds no diagram any more.
            if !open.isEmpty { edits.diagrams = open.map { ($0.subject, $0.madeTables) } }
        }
    }

    /// After a connection was lost and is open again: the changes that are
    /// still planned need a diagram that lists them.
    func reopenPlannedDiagrams() {
        for (key, edits) in plannedSchemas where key.profile != nil && key.profile == activeProfileID && edits.hasEdits {
            for diagram in edits.diagrams {
                if case .saved(let id, _, _, _) = diagram.subject { openSavedDiagram(id) } else { openDiagram(diagram.subject) }
                if case .diagram(let state)? = tab(for: WorkspaceTab.diagramID(of: diagram.subject)) { state.madeTables = diagram.made }
            }
            edits.diagrams = []
        }
    }

    func forgetPlannedSchemas(of profile: UUID?) {
        plannedSchemas = plannedSchemas.filter { $0.key.profile != profile }
    }

    // MARK: Unsaved work

    /// What `step` would lose of the plans, when `closed` are the tabs that
    /// close with it.
    func plannedChanges(before step: UnsavedWork.Step, closing closed: [WorkspaceTab]) -> [UnsavedWork.Item] {
        let ids = Set(closed.map(\.id))
        return plannedSchemas.compactMap { key, edits -> UnsavedWork.Item? in
            let count: Int
            switch step {
            case .reconnecting, .rereading, .replacingResults: return nil
            // They stay for the connection they are of, which was lost.
            case .connecting where session == nil: return nil
            case .closingTabs: count = countLost(key, edits, closing: ids)
            case .closingWindow where !detachedTabIDs.isEmpty: count = countLost(key, edits, closing: ids)
            default: count = edits.heldEditCount(besides: [])
            }
            return count == 0 ? nil : .plannedChanges(count: count, in: key.database ?? session?.displayName ?? "")
        }
    }

    /// Closing tabs loses the plan of a database with its last diagram, except
    /// for the tables whose designers stay open.
    private func countLost(_ key: PlannedSchemaKey, _ edits: SchemaEdits, closing ids: Set<String>) -> Int {
        guard key.profile == activeProfileID else { return 0 }
        let open = diagrams(of: key.database).map { WorkspaceTab.diagram($0).id }
        guard !open.isEmpty, open.allSatisfy(ids.contains) else { return 0 }
        let staying = tabs.compactMap { tab -> TableDesignDraft? in
            if case .alterTable(let draft) = tab, !ids.contains(tab.id) { draft } else { nil }
        }
        return edits.heldEditCount(besides: staying)
    }

    /// Whoever was asked gave the changes up.
    func discardPlannedChanges(before step: UnsavedWork.Step) {
        switch step {
        case .closingTabs, .closingWindow, .reconnecting, .rereading, .replacingResults: break
        case .connecting where session == nil: break
        case .disconnecting, .connecting, .deletingConnection, .resettingSample, .quitting, .resetting: plannedSchemas = [:]
        }
    }

    // MARK: After statements ran

    /// Tells the diagrams which tables have another name now, and which new
    /// ones are there. Before the tabs follow the names: a diagram of one
    /// table is found by the old one.
    func followOnDiagrams(_ changes: [SchemaChange], of alteration: TableAlteration) {
        var renamed: [DiagramNodeID: TableRef] = [:]
        var made: Set<TableRef> = []
        for change in changes {
            switch change {
            case .renameTable(let table, let name): renamed[DiagramNodeID(table)] = TableRef(database: table.database, name: name)
            case .createTable(let table, _): made.insert(TableRef(database: table.database, name: table.name))
            default: break
            }
        }
        let known = Set(alteration.original.tables.map(\.id))
        let new = alteration.edited.tables.filter { !known.contains($0.id) && made.contains($0.plainRef) }
        guard !renamed.isEmpty || !new.isEmpty else { return }
        for state in diagrams(of: alteration.database) {
            var tables = renamed
            for table in new {
                let node = DiagramPlan.node(ofNew: table.id)
                if state.drawing?.frame(of: node) != nil { tables[node] = table.plainRef }
            }
            guard !tables.isEmpty else { continue }
            state.follow(tables, as: state.subject.following(tables))
            state.load()
        }
    }

    /// Takes what was applied out of the plans, and works the rest out anew
    /// from what the server has by now.
    func followInPlans(_ changes: [SchemaChange], of alteration: TableAlteration, isComplete: Bool, isPlanned: Bool) async {
        let database = alteration.database
        guard let edits = plannedSchemas[PlannedSchemaKey(profile: activeProfileID, database: database)] else { return }
        let hadPlan = edits.hasEdits
        if isComplete {
            let applied = Dictionary(alteration.edited.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let done = edits.drafts.filter { draft in
                if alteration.edited.dropped.contains(draft.id) { return true }
                guard let design = applied[draft.id] else { return false }
                // Edited in another window while the review was open.
                return draft.planned.isSame(as: design) || draft.design.isSame(as: design)
            }
            if isPlanned { for draft in done { closeDesigner(of: draft) } }
            edits.forget(Set(done.map(\.id)))
        }
        for case .dropTable(let table, _) in changes { closeGrid(of: table, in: database) }
        edits.follow(changes)
        edits.conflicts = []
        let shown = diagrams(of: database)
        if isPlanned || hadPlan { for state in shown { state.load() } }
        showPlan(on: shown)
        if edits.hasEdits { await readAgain(edits, after: changes) }
        if edits.hasEdits { showPlan(on: diagrams(of: database)) }
    }

    /// At once: what was applied would stand on a diagram twice otherwise,
    /// as it was planned and as it was read.
    private func showPlan(on diagrams: [DiagramTabState]) {
        for state in diagrams { state.show(plan(for: state)) }
    }

    private func readAgain(_ edits: SchemaEdits, after changes: [SchemaChange]) async {
        // Without an answer the rest stays as it is. The next review reads it.
        guard let listed = try? await catalog?.objects(forceRefresh: true) else { return }
        var names: [TableRef: String] = [:]
        var made: Set<TableRef> = []
        for change in changes {
            if case .renameTable(let table, let name) = change { names[table] = name }
            if case .createTable(let table, _) = change { made.insert(TableRef(database: table.database, name: table.name)) }
        }
        for draft in edits.drafts where draft.createsTable || draft.hasEdits || edits.dropped.contains(draft.id) {
            if draft.createsTable, !made.contains(draft.design.plainRef) { continue }
            let before = draft.createsTable ? draft.design.plainRef : draft.original.plainRef
            let ref = TableRef(database: before.database, name: names[before] ?? before.name)
            let current: TableDesign?
            do { current = try await currentDesign(of: ref, in: edits, listed: listed) } catch { continue }
            guard let current else {
                if edits.dropped.contains(draft.id) { edits.forget([draft.id]) }
                continue
            }
            if draft.createsTable {
                closeDesigner(of: draft)
                edits.adopt(current, for: draft)
            } else {
                rebase(draft, onto: current, in: edits)
            }
        }
    }

    /// The table as it is on the server. Nil when it is not there. `listed`
    /// is what the server has just listed; a table of another database than
    /// the listed one is not among it.
    func currentDesign(of table: TableRef, in edits: SchemaEdits, listed: [SchemaObject]) async throws -> TableDesign? {
        guard let catalog else { throw DriverError.notConnected }
        let isListed = listed.contains { $0.kind == .table && $0.name == table.name && $0.database == table.database }
        // Reading a table that is not there is an error on PostgreSQL, after
        // which an open transaction can only be rolled back
        // (https://www.postgresql.org/docs/current/tutorial-transactions.html).
        if !isListed, edits.driver == .postgres, transaction.isActive { return nil }
        do {
            var design = try await catalog.tableDesign(TableRef(database: table.database, name: table.name, catalog: edits.database))
            design.catalog = edits.database
            // The other engines answer with no column.
            return design.columns.isEmpty ? nil : design
        } catch let error as DriverError {
            // undefined_table and invalid_schema_name
            // (https://www.postgresql.org/docs/current/errcodes-appendix.html).
            if case .queryFailed(_, _, let fields) = error, let code = fields?.code, ["42P01", "3F000"].contains(code) { return nil }
            throw error
        }
    }

    /// The id of a designer's tab has the name of its table.
    func rebase(_ draft: TableDesignDraft, onto current: TableDesign, in edits: SchemaEdits) {
        let former = WorkspaceTab.alterTable(draft).id
        let next = WorkspaceTab.alterID(of: current)
        if next != former, detachedTabIDs.contains(former) {
            draft.isHeldByDiagram = true
            closeDetachedTab(former)
        }
        edits.rebase(draft, onto: current)
        guard next != former else { return }
        for group in groups.indices {
            groups[group].tabIDs = groups[group].tabIDs.map { $0 == former ? next : $0 }
            if groups[group].activeTabID == former { groups[group].activeTabID = next }
        }
    }

    func closeDesigner(of draft: TableDesignDraft) {
        let id = WorkspaceTab.alterTable(draft).id
        guard tabs.contains(where: { $0.id == id }) else { return }
        if detachedTabIDs.contains(id) { closeDetachedTab(id) } else { closeTab(id: id) }
    }

    private func closeGrid(of table: TableRef, in database: String?) {
        let id = WorkspaceTab.tableID(of: SchemaObject(kind: .table, name: table.name, database: table.database, catalog: database))
        guard case .table(let state)? = tab(for: id), state.pendingCount == 0 else { return }
        if detachedTabIDs.contains(id) { closeDetachedTab(id) } else { closeTab(id: id) }
    }
}

private extension TableDesign {
    /// The database is filled in only when the statements are worked out.
    func isSame(as other: TableDesign) -> Bool {
        var other = other
        other.catalog = catalog
        return self == other
    }
}

private extension DiagramSubject {
    /// The same diagram, with the names that its tables have now.
    func following(_ tables: [DiagramNodeID: TableRef]) -> DiagramSubject {
        func now(_ refs: [TableRef]) -> [TableRef] { refs.map { tables[DiagramNodeID($0)] ?? $0 } }
        return switch self {
        // Its tab follows the name.
        case .table, .schema: self
        case .group(let refs, let name, let schema, let catalog): .group(now(refs), name: name, schema: schema, catalog: catalog)
        case .saved(let id, let refs, let name, let catalog): .saved(id, now(refs), name: name, catalog: catalog)
        }
    }
}
