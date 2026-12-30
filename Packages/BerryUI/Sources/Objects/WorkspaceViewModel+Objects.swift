import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// What can be done from an object tab. A table is one at the other end of a
/// foreign key; without one it is the object itself.
enum ObjectAction {
    case openData(TableRef?)
    case openDiagram(TableRef?)
    case showDetails(TableRef)
    case editTable
    /// Of a column, or of the object itself when that is nil.
    case editComment(column: String?)
    case openDefinitionInQueryTab
    /// Those about the object.
    case showFindings
    case showRoutine(RoutineID)
    /// The screen of all functions, procedures and triggers, for the object
    /// when that is a table or view.
    case showRoutines
    /// Reads them into the store.
    case readRoutines
    /// Which schemas are read at all.
    case chooseSchemas
    /// The schema history of a routine. Nil for the one of the page.
    case showHistory(RoutineID?)
}

extension WorkspaceViewModel {
    /// Opens the tab of an object at a section, or shows the one that is
    /// open. Both read what the server says now.
    /// - Parameter column: comes into sight in the overview and is marked there.
    /// - Parameter routine: which of several triggers of its name is meant,
    ///   where that is known.
    func showObject(_ object: SchemaObject, at section: ObjectTabState.Section, column: String? = nil, routine: RoutineID? = nil) {
        guard session != nil, catalog != nil else { return }
        let id = WorkspaceTab.objectID(of: object)
        if case .object(let shown)? = tab(for: id) {
            shown.seek(column: column)
            shown.choose(routine)
            shown.show(section)
            activeTabID = id
            return
        }
        guard let state = newObjectState(of: object, at: section) else { return }
        state.seek(column: column)
        state.choose(routine)
        let opened = WorkspaceTab.object(state)
        openTab(opened)
        logWorkspaceAction("tab_opened", description: "Opened tab \"\(opened.title)\"")
        state.show(section)
    }

    /// What a tab of the object holds, before anything is read. Nil without a
    /// connection.
    func newObjectState(of object: SchemaObject, at section: ObjectTabState.Section) -> ObjectTabState? {
        guard let session, let reader = objectReader() else { return nil }
        let count: @MainActor (ObjectTabState) -> ReadingModel? = { [weak self] in self?.newRowCount(for: $0) }
        return ObjectTabState(
            object, at: section, driver: session.config.driver, database: databaseName(of: object, in: session), reader: reader,
            names: annotationEditor(for: object), isTransactionOpen: isTransactionOpen,
            isProduction: { [weak self] in self?.isSchemaReadOff ?? false },
            newRowCount: Self.canRead(session.config.driver) ? count : nil
        )
    }

    /// Reads on a connection of its own. Nil without a connection.
    func objectReader() -> ObjectReader? {
        guard let session, let catalog else { return nil }
        var reader = ObjectReader(
            session: session, catalog: catalog, connections: objectConnections, names: { [weak self] in self?.objects ?? [] },
            isTransactionOpen: isTransactionOpen
        )
        reader.history = { [weak self] in await self?.history(of: $0) }
        reader.counted = { [weak self] in await self?.countedRows(of: $0) }
        reader.routinesUsing = { [weak self] in await self?.listedRoutines(using: $0) }
        reader.recorded = { [weak self] in await self?.recordedRoutine($0) }
        return reader
    }

    /// The controller is replaced on every connect and disconnect.
    private var isTransactionOpen: @MainActor @Sendable () -> Bool {
        { [weak self] in self?.transaction.isActive ?? false }
    }

    /// Says what the new list means for each open object tab. One that is
    /// gone from it is not asked for: its name would only be an error.
    /// - Parameter before: the last list, when that was of the same database.
    func tellObjectTabs(listedBefore before: Set<SchemaObject>) {
        let listed = Set(objects)
        for case .object(let state) in tabs {
            let isListed = listed.contains(state.object), wasListed = before.contains(state.object)
            state.schemaWasListed(isListed ? .listed : wasListed ? .gone : .unknown)
        }
    }

    /// The connections close with the last tab that reads on them.
    func releaseObjectConnections(after closed: String? = nil) {
        let isUsed = tabs.contains {
            guard case .object = $0 else { return false }
            return $0.id != closed && (!isClosed || detachedTabIDs.contains($0.id))
        }
        guard !isUsed, let session else { return }
        let connections = objectConnections
        Task { await connections.release(session) }
    }

    /// Ends the reading of the tabs that go with the workspace's window.
    /// - Returns: the connections to close. Nil while a tab in a window of
    ///   its own goes on, since one with details can be opened from there.
    func closeObjectsOfWindow() -> ObjectConnections? {
        for case .object(let state) in tabs where !detachedTabIDs.contains(WorkspaceTab.object(state).id) { state.close() }
        guard !detachedTabIDs.isEmpty else { return objectConnections }
        releaseObjectConnections()
        return nil
    }

    /// The object whose details the menu shows: that of the active tab, and
    /// without one the single object selected in the sidebar.
    var objectTarget: SchemaObject? {
        guard session != nil else { return nil }
        switch activeTab {
        case .table(let state): return state.object
        case .object(let state): return state.object
        default: return selectedTable
        }
    }

    /// Opens the definition of the object at hand. Nil without one.
    var showDDL: (() -> Void)? {
        guard let target = objectTarget else { return nil }
        return { [weak self] in self?.showObject(target, at: .definition) }
    }

    /// Opens its overview.
    var quickInfo: (() -> Void)? {
        guard let target = objectTarget else { return nil }
        return { [weak self] in self?.showObject(target, at: .overview) }
    }

    func perform(_ action: ObjectAction, on state: ObjectTabState) {
        let object = state.object
        switch action {
        case .openData(let table):
            select(self.object(at: table, beside: object))
        case .openDiagram(let table):
            openDiagram(of: self.object(at: table, beside: object))
        case .showDetails(let table):
            showObject(self.object(at: table, beside: object), at: .overview)
        case .editTable:
            Task {
                do {
                    let design = try await readTableDesign(of: object)
                    open(from: WorkspaceTab.object(state).id) { openAlterTable(design) }
                } catch {
                    state.say(Self.noDesign(of: object, error), isFailure: true)
                }
            }
        case .editComment(let column):
            editComment(ofColumn: column, on: state)
        case .openDefinitionInQueryTab:
            guard let text = state.definition.value else { return }
            newEditorTab(text: text, title: object.name)
        case .showFindings:
            showFindings(about: object)
        case .showRoutine, .showRoutines, .readRoutines, .chooseSchemas:
            performOnRoutines(action, beside: object)
        case .showHistory(let routine?):
            showHistory(of: routine)
        case .showHistory(nil):
            Task { await showRoutineHistory(of: object) }
        }
    }

    /// What a list of functions, procedures and triggers asks for, on the page
    /// of `object` or beside it on another screen.
    func performOnRoutines(_ action: ObjectAction, beside object: SchemaObject) {
        switch action {
        case .showRoutine(let routine):
            openRoutine(routine, beside: object)
        case .showRoutines:
            showRoutines(at: object.kind.isRelational ? object.ref : nil)
        case .readRoutines:
            // They are read after the tables, so not without these.
            if schemaStatus.hasCopy { readRoutines(.asked) } else { Task { await harvestGraphNow() } }
        case .chooseSchemas:
            schemaPanel.perform(.chooseSchemas)
        default: break
        }
    }

    /// Opens the designer from the sidebar, or says why it cannot be.
    func editTable(_ object: SchemaObject) async {
        do {
            openAlterTable(try await readTableDesign(of: object))
        } catch {
            quickActionError = Self.noDesign(of: object, error)
        }
    }

    private static func noDesign(of object: SchemaObject, _ error: any Error) -> String {
        L("The columns of “\(object.name)” could not be read: \(QueryFailure(error).message)")
    }

    /// The table of a foreign key, also one in a schema that the sidebar does
    /// not list. A key does not say in which catalog its tables are.
    private func object(at table: TableRef?, beside object: SchemaObject) -> SchemaObject {
        guard let table else { return object }
        let wanted = TableRef(database: table.database, name: table.name, catalog: object.catalog)
        let listed = objects.first { $0.kind.isRelational && $0.ref == wanted }
        return listed ?? SchemaObject(kind: .table, name: table.name, database: table.database, catalog: object.catalog)
    }
}
