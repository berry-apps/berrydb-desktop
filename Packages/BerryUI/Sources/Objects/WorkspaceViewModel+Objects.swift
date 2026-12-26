import BerryCore
import BerryDriverKit
import Foundation

/// What can be done from an object tab. A table is one at the other end of a
/// foreign key; without one it is the object itself.
enum ObjectAction {
    case openData(TableRef?)
    case openDiagram(TableRef?)
    case showDetails(TableRef)
    case editTable
    case openDefinitionInQueryTab
}

extension WorkspaceViewModel {
    /// Opens the tab of an object at a section, or shows the one that is
    /// open. Both read what the server says now.
    func showObject(_ object: SchemaObject, at section: ObjectTabState.Section) {
        guard let session, let catalog else { return }
        let id = WorkspaceTab.objectID(of: object)
        if case .object(let shown)? = tab(for: id) {
            shown.show(section)
            show(tabID: id)
            return
        }
        let state = ObjectTabState(
            object, at: section, driver: session.config.driver, database: databaseName(of: object, in: session),
            reader: ObjectReader(catalog: catalog)
        )
        let opened = WorkspaceTab.object(state)
        openTab(opened)
        logWorkspaceAction("tab_opened", description: "Opened tab \"\(opened.title)\"")
        state.show(section)
    }

    /// Brings a tab to the front, also one in a window of its own.
    func show(tabID: String) {
        if detachedTabIDs.contains(tabID) { showDetachedTab?(tabID) } else { activeTabID = tabID }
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

    /// Opens its overview, which only tables and views have.
    var quickInfo: (() -> Void)? {
        guard let target = objectTarget, target.kind.isRelational else { return nil }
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
                if let design = await tableDesign(of: object) { openAlterTable(design) }
            }
        case .openDefinitionInQueryTab:
            guard let text = state.definition.value else { return }
            newEditorTab(text: text, title: object.name)
        }
    }

    /// The table of a foreign key, also one in a schema that the sidebar does
    /// not list. A key does not say in which catalog its tables are, and on
    /// SQLite it can spell the name in other letters than the table does.
    private func object(at table: TableRef?, beside object: SchemaObject) -> SchemaObject {
        guard let table else { return object }
        let wanted = TableRef(database: table.database, name: table.name, catalog: object.catalog)
        let known = objects.filter { $0.kind.isRelational }
        if let listed = known.first(where: { $0.ref == wanted }) { return listed }
        let driver = session?.config.driver
        if driver == .sqlite || driver == .libsql,
           let listed = known.first(where: { $0.name.caseInsensitiveCompare(table.name) == .orderedSame }) { return listed }
        return SchemaObject(kind: .table, name: table.name, database: table.database, catalog: object.catalog)
    }
}
