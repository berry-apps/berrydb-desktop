import BerryCore
import BerryDiagram
import BerryDriverKit
import Foundation

/// Where a connection goes, for telling that its settings were changed.
struct PlannedServer: Equatable {
    let driver: DriverID
    let file: String?
    let host: String?
    let port: Int?
    /// Nil where the plan has it already: on MySQL and MariaDB the names of
    /// its tables carry it, and on SQL Server its key does.
    let database: String?
    /// Every server that the SSH tunnel passes, in this order.
    let tunnel: [String]

    /// `known` is the database of the plan's key.
    init(_ config: ConnectionConfig, known: String?) {
        (driver, host, port) = (config.driver, config.host, config.port)
        // The bookmark that is kept from the first connection on can spell
        // the path of the same file in another way, as /private/var for /var.
        file = config.filePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        let named = config.database.flatMap { $0.isEmpty ? nil : $0 }
        // PostgreSQL takes the name of the user where none is given
        // (https://www.postgresql.org/docs/current/libpq-connect.html#LIBPQ-CONNECT-DBNAME).
        database = known != nil || config.driver == .mysql ? nil : named ?? config.username
        var passed: [String] = []
        if let ssh = config.ssh {
            passed = ssh.jumpHosts.map { "\($0.host):\($0.port)" }
            passed.append("\(ssh.host):\(ssh.port)")
        }
        tunnel = passed
    }
}

struct PlannedSchemaKey: Hashable {
    /// Nil for a connection that is not saved.
    let profile: UUID?
    let database: String?
}

/// Where the changes that are planned for tables live, and what becomes of
/// them when tabs close, a connection ends or statements ran.
extension WorkspaceViewModel {
    /// The database that objects, diagrams and plans are kept apart by, for a
    /// name as in `TableRef.catalog`. Nil where the name of an object carries
    /// its database already, as on MySQL: objects have no catalog there, and a
    /// design that is about to run has one.
    func databaseKey(_ database: String?) -> String? {
        let connection = session?.connection as? any DatabaseSwitching
        return connection?.objectNamesCarryDatabase == true ? nil : database
    }

    /// What is planned for a database of the open connection. `database` is a
    /// name as in `TableRef.catalog`.
    func plannedSchema(in database: String?) -> SchemaEdits {
        let database = databaseKey(database)
        let key = PlannedSchemaKey(profile: activeProfileID, database: database)
        if let known = plannedSchemas[key] { return known }
        let server = session.map { PlannedServer($0.config, known: database) }
        let edits = SchemaEdits(database: database, driver: session?.config.driver ?? .sqlite, server: server)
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
        let database = databaseKey(database)
        return tabs.compactMap { tab in
            guard case .diagram(let state) = tab, databaseKey(state.subject.catalog) == database else { return nil }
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
        let key = PlannedSchemaKey(profile: activeProfileID, database: databaseKey(database))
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
            edits.stopReading()
            guard key.profile != nil, key.profile == activeProfileID else {
                if key.profile == nil { plannedSchemas[key] = nil }
                continue
            }
            edits.forget(Set(edits.drafts.filter { !$0.isHeldByDiagram && !edits.dropped.contains($0.id) }.map(\.id)))
            guard edits.hasEdits else {
                plannedSchemas[key] = nil
                continue
            }
            // Whoever connects again looks at what goes once more.
            edits.clearTicks()
            let open = diagrams(of: key.database)
            // A second attempt to connect finds no diagram any more.
            if !open.isEmpty { edits.diagrams = open.map { ($0.subject, $0.madeTables) } }
        }
    }

    /// After a connection was lost and is open again: the changes that are
    /// still planned need a diagram that lists them.
    func reopenPlannedDiagrams() {
        for (key, known) in plannedSchemas where key.profile != nil && key.profile == activeProfileID && known.hasEdits {
            followServer(known, for: key)
            for diagram in known.diagrams {
                if case .saved(let id, _, _, _) = diagram.subject { openSavedDiagram(id) } else { openDiagram(diagram.subject) }
                shownDiagram(WorkspaceTab.diagramID(of: diagram.subject))?.madeTables = diagram.made
            }
            known.diagrams = []
        }
    }

    /// The settings of a connection can be changed while it is closed. The
    /// plan goes on for another server with nothing confirmed, and is given up
    /// for another kind of database, which has other types and statements.
    private func followServer(_ edits: SchemaEdits, for key: PlannedSchemaKey) {
        guard let session else { return }
        let server = PlannedServer(session.config, known: key.database)
        guard edits.server != server else { return }
        guard edits.driver == session.config.driver else {
            let empty = SchemaEdits(database: key.database, driver: session.config.driver, server: server)
            empty.failure = L("The connection is to another kind of database now, so the changes that were planned on this diagram were given up.")
            plannedSchemas[key] = empty
            return
        }
        edits.server = server
        edits.clearTicks()
        edits.failure = L("The connection is to another server, database or file than the one these changes were planned for. Check them before the review.")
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
            // Its diagrams went with the main window, and that asked.
            case _ where isClosed: count = countLost(key, edits, closing: ids)
            // The connection stays open for the tabs in their own windows.
            case .closingWindow where !detachedTabIDs.isEmpty && key.profile == activeProfileID:
                count = countLost(key, edits, closing: ids)
            default: count = edits.heldEditCount(besides: [])
            }
            return count == 0 ? nil : .plannedChanges(count: count, in: place(of: key))
        }
    }

    /// What a person knows the database of a plan by. That of a connection
    /// that is not open has the connection's name.
    private func place(of key: PlannedSchemaKey) -> String {
        let connection = profiles.first { $0.id == key.profile }?.name
        guard key.profile == activeProfileID else { return connection ?? key.database ?? "" }
        return key.database ?? session?.displayName ?? connection ?? ""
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

    /// Takes what ran out of the plans, by the ids of tables and columns, and
    /// then reads the tables that are left. `isComplete` when all of it ran.
    /// Without `isOpen` the connection of the run is closed: the tabs are
    /// those of another one by then, and the next review reads the tables.
    /// Returns what a person has to know of it beyond the error.
    @discardableResult
    func followInPlans(
        _ edits: SchemaEdits, _ run: SchemaRun, _ changes: [SchemaChange], of alteration: TableAlteration,
        isOpen: Bool, isComplete: Bool, isPlanned: Bool
    ) async -> PlanAfterRun {
        let database = databaseKey(alteration.database)
        let hadPlan = edits.hasEdits
        if isComplete {
            let applied = Dictionary(alteration.edited.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let done = edits.drafts.filter { draft in
                guard let design = applied[draft.id] else { return false }
                // Edited in another window while the review was open.
                return draft.planned.isSame(as: design) || draft.design.isSame(as: design)
            }
            if isPlanned { for draft in done { closeDesigner(of: draft) } }
            // A designer that ran by itself did not remove its table.
            edits.forget(Set(done.map(\.id)).subtracting(isPlanned ? [] : edits.dropped))
        } else {
            edits.clearTicks()
        }
        // All of this before the first wait: a review that is opened in
        // between must not find anything that ran. The designer of a removed
        // table closes: that of the table with its name now has the same id.
        for draft in edits.drafts where run.removed.contains(draft.id) { closeDesigner(of: draft) }
        edits.forget(run.removed)
        edits.follow(changes, of: alteration)
        var after = PlanAfterRun()
        // In the order of the renames, in which each new name was free: two
        // designers with one id would stand for each other in the panes.
        let renamed = changes.compactMap { change -> TableRef? in
            if case .renameTable(let table, _) = change { table } else { nil }
        }
        func turn(of draft: TableDesignDraft) -> Int { renamed.firstIndex(of: draft.original.plainRef) ?? renamed.count }
        for draft in edits.drafts.sorted(by: { turn(of: $0) < turn(of: $1) }) {
            if run.touched.contains(draft.id), let now = run.tables.first(where: { $0.id == draft.id }) {
                if draft.createsTable {
                    moveDesigner(of: draft, to: edits.adoptMade(now, for: draft))
                } else {
                    advance(draft, to: now, in: edits)
                }
            }
            // A new table is no loss when it is there after all: the reading
            // or the next review finds it.
            guard run.unknown.contains(draft.id), let known = edits.draftWith(id: draft.id), !known.createsTable else { continue }
            after.givenUp.append(known.original.name)
            edits.giveUp(known)
        }
        edits.conflicts = []
        let shown = isOpen ? diagrams(of: database) : []
        if isPlanned || hadPlan { for state in shown { state.load() } }
        showPlan(on: shown)
        if edits.hasEdits || !run.unknown.isEmpty || edits.drafts.contains(where: \.isWorkedOut) {
            edits.isUnread = true
            if isOpen {
                edits.isChecking = true
                after.givenUp += await readAgain(edits, besides: run.unknown)
                edits.isChecking = false
                showPlan(on: diagrams(of: database))
            }
        }
        after.isUnread = edits.isUnread
        after.isInDesigner = !isPlanned && alteration.edited.tables.contains { edits.draftWith(id: $0.id) != nil }
        edits.failure = after.warning
        return after
    }

    /// The plan that removes the table of a designer. Nil when none does.
    func removal(of draft: TableDesignDraft) -> SchemaEdits? {
        let edits = plannedSchemas[PlannedSchemaKey(profile: activeProfileID, database: databaseKey(draft.original.catalog))]
        return edits?.dropped.contains(draft.id) == true ? edits : nil
    }

    /// Takes back that the table is removed, with the keys that were to go for
    /// it.
    func keepTable(of draft: TableDesignDraft, in edits: SchemaEdits) {
        if let table = edits.tables.first(where: { $0.id == draft.id }) { takeBack(table, in: edits) }
    }

    /// At once: what was applied would stand on a diagram twice otherwise,
    /// as it was planned and as it was read.
    private func showPlan(on diagrams: [DiagramTabState]) {
        for state in diagrams { state.show(plan(for: state)) }
    }

    /// Goes on from the tables as they are on the server now. `unknown` are
    /// read too, though nothing is planned for them. Returns the names of the
    /// tables whose plan was given up, since the reading is not what the
    /// statements should have led to. `isUnread` stays set where a reading
    /// failed.
    func readAgain(_ edits: SchemaEdits, besides unknown: Set<UUID> = []) async -> [String] {
        let reader = catalog
        guard let listed = try? await reader?.objects(forceRefresh: true) else { return [] }
        var (isWhole, givenUp) = (true, [String]())
        for draft in edits.drafts {
            // Another connection says nothing about these tables.
            guard catalog === reader else { return givenUp }
            // One without edits is read too when it was only worked out: the
            // server spells its types in another way, and an open designer
            // would be refused with every further edit.
            let isPlanned = draft.hasEdits || draft.isWorkedOut || edits.dropped.contains(draft.id)
            guard unknown.contains(draft.id) || !draft.createsTable && isPlanned else { continue }
            let ref = draft.createsTable ? draft.design.plainRef : draft.original.plainRef
            let current: TableDesign?
            do {
                current = try await currentDesign(of: ref, in: edits, listed: listed)
            } catch {
                isWhole = false
                continue
            }
            guard catalog === reader else { return givenUp }
            // Given up, applied or closed while it was read.
            guard edits.draftWith(id: draft.id) === draft else { continue }
            guard let current else {
                // A new one was not made. Of one that has edits the next
                // review says that it is gone.
                if !draft.createsTable, edits.dropped.contains(draft.id) || !draft.hasEdits { edits.forget([draft.id]) }
                continue
            }
            if draft.createsTable {
                moveDesigner(of: draft, to: edits.adopt(current, for: draft))
            } else if unknown.contains(draft.id) {
                draft.restart(from: current)
            } else if draft.isWorkedOut {
                if draft.original.columns.map(\.name).sorted() == current.columns.map(\.name).sorted() {
                    rebase(draft, onto: current, in: edits)
                } else {
                    if draft.hasEdits { givenUp.append(draft.original.name) }
                    edits.giveUp(draft, from: current)
                }
            } else if hasOnlyOtherKeys(current, than: draft.original, driver: edits.driver) {
                rebase(draft, onto: current, in: edits)
            }
            // One that others changed is left to the next review, which shows
            // the difference.
        }
        if isWhole { edits.isUnread = false }
        return givenUp
    }

    /// Whether a table that no statement was about has at most other foreign
    /// keys now. Those change with the tables they refer to; any other
    /// difference was made by somebody else.
    private func hasOnlyOtherKeys(_ current: TableDesign, than read: TableDesign, driver: DriverID) -> Bool {
        guard let differences = read.differences(in: current, driver: driver) else { return true }
        // Empty for something that a design does not show.
        return !differences.isEmpty && differences.allSatisfy { edit in
            if case .foreignKey = edit.subject { true } else { false }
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
            let ref = TableRef(database: table.database, name: table.name, catalog: edits.database)
            // As for the designer: what the server refuses to tell must not
            // cost the open transaction.
            var design = try await catalog.keepingTransaction { try await catalog.tableDesign(ref) }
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

    func rebase(_ draft: TableDesignDraft, onto current: TableDesign, in edits: SchemaEdits) {
        keepingDesigner(of: draft) { edits.rebase(draft, onto: current) }
    }

    private func advance(_ draft: TableDesignDraft, to now: TableDesign, in edits: SchemaEdits) {
        var now = now
        now.catalog = draft.original.catalog
        keepingDesigner(of: draft) { edits.advance(draft, to: now) }
    }

    /// The id of a designer's tab in a pane has the name of its table, which
    /// `body` can change.
    private func keepingDesigner(of draft: TableDesignDraft, _ body: () -> Void) {
        guard hasDesigner(of: draft) else { return body() }
        let former = WorkspaceTab.alterTable(draft).id
        body()
        let id = WorkspaceTab.alterTable(draft).id
        if id != former { renameTab(former, to: id) }
    }

    func closeDesigner(of draft: TableDesignDraft) {
        if hasDesigner(of: draft) { closeWherever(WorkspaceTab.alterTable(draft).id) }
    }

    /// By the draft itself: a table of another connection can have the name,
    /// and with it the id of the tab.
    func hasDesigner(of draft: TableDesignDraft) -> Bool { openDrafts.contains { $0 === draft } }

    /// Closes the grid and the details of a table that `change` removes,
    /// unless edits are staged in the grid, and those that still have the name
    /// which another table gets. That grid goes with its edits: they name rows
    /// by their keys, and would be applied to the rows of the other table.
    /// Returns the name of that table when edits went.
    func closeTabs(endedBy change: SchemaChange, in database: String?) -> String? {
        let table: TableRef
        switch change {
        case .dropTable(let ref, _), .createTable(let ref, _): table = ref
        case .renameTable(let ref, let name): table = TableRef(database: ref.database, name: name)
        default: return nil
        }
        let object = SchemaObject(kind: .table, name: table.name, database: table.database, catalog: database)
        closeWherever(WorkspaceTab.objectID(of: object))
        let hasEdits = stagedGrid(of: table, in: database) != nil
        if case .dropTable = change, hasEdits { return nil }
        closeWherever(WorkspaceTab.tableID(of: object))
        return hasEdits ? table.name : nil
    }

    /// The open grid of a table, when edits are staged in it.
    func stagedGrid(of table: TableRef, in database: String?) -> TableTabState? {
        let object = SchemaObject(kind: .table, name: table.name, database: table.database, catalog: database)
        guard case .table(let grid)? = tab(for: WorkspaceTab.tableID(of: object)), grid.pendingCount > 0 else { return nil }
        return grid
    }

    /// Says that edits went which were staged while the statements ran, too
    /// late to hold them back. The diagram says it for its own plan; a
    /// designer that is done has closed.
    func tellClosedGrids(_ names: [String], in edits: SchemaEdits?) {
        guard !names.isEmpty else { return }
        let list = names.joined(separator: ", ")
        let note = L("Another table has this name now, so the open tab with its unsaved changes was closed: \(list).")
        guard let edits else {
            quickActionError = note
            return
        }
        edits.failure = [edits.failure, note].compactMap { $0 }.joined(separator: " ")
    }

    /// Closes a tab in the panes or in a window of its own.
    func closeWherever(_ id: String) {
        guard tab(for: id) != nil else { return }
        if detachedTabIDs.contains(id) { closeDetachedTab(id) } else { closeTab(id: id) }
    }
}

/// What became of the plan of a database after a run.
struct PlanAfterRun {
    /// The tables for which nothing is planned any more, since nobody can
    /// tell what ran.
    var givenUp: [String] = []
    /// The tables that are left could not be read.
    var isUnread = false
    /// The rest is in the designer that started the run, and not in the list
    /// of a diagram.
    var isInDesigner = false

    /// What the diagram says once the review is closed.
    var warning: String? {
        var parts: [String] = []
        if !givenUp.isEmpty {
            let names = givenUp.sorted().joined(separator: ", ")
            parts.append(L("It is not known whether all changes of these tables ran, so nothing is planned for them any more: \(names). Look at them before you change them again."))
        }
        if isUnread { parts.append(L("The tables could not be read again after the run. The next review does that first.")) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// What the review says below the error, when its statements cannot run
    /// again. `isPartial` when some of them ran for certain.
    func note(isPartial: Bool) -> String {
        let start = isPartial
            ? L("Part of these statements is in the database, so they can't run again.")
            : L("It is not known whether these statements ran, so they can't run again.")
        let rest = isInDesigner
            ? L("The changes that are left are in the designer. What is deleted or converted has to be confirmed there again.")
            : L("The changes that are left stay planned on the diagram. What is deleted or converted has to be confirmed there again.")
        return [start, rest, warning].compactMap { $0 }.joined(separator: " ")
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
