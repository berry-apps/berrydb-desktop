import BerryCore
import BerryDiagram
import BerryDriverKit

extension WorkspaceViewModel {
    /// Whether the engine has foreign keys that the app can read as a whole.
    static func hasDiagrams(_ driver: DriverID) -> Bool {
        switch driver {
        case .postgres, .mysql, .sqlserver, .sqlite, .libsql: true
        default: false
        }
    }

    /// A reading of the diagram of `table`, which has not started yet. Nil
    /// without a connection that has diagrams, and for a view, which has no
    /// foreign keys.
    func makeDiagramLoader(for table: SchemaObject) -> DiagramLoader? {
        guard let session, Self.hasDiagrams(session.config.driver), table.kind == .table else { return nil }
        let loader = DiagramLoader(table: table, session: session, reader: diagramReader, after: diagramRelease)
        diagramLoaders.append(loader)
        return loader
    }

    /// The table whose diagram the menu opens: that of the active table tab,
    /// and without one the single table selected in the sidebar.
    var diagramTarget: SchemaObject? {
        guard let session, Self.hasDiagrams(session.config.driver) else { return nil }
        let object: SchemaObject?
        switch activeTab {
        case .table(let state): object = state.object
        // Opening it again would change nothing.
        case .diagram(let state) where !selects(another: state.table): return nil
        default: object = selectedTable
        }
        return object?.kind == .table ? object : nil
    }

    private var selectedTable: SchemaObject? {
        guard selectedObjectIDs.count <= 1, let id = selectedObjectIDs.first ?? selectedObjectID else { return nil }
        return objects.first { $0.id == id }
    }

    private func selects(another table: SchemaObject) -> Bool {
        guard let selectedTable else { return false }
        return selectedTable != table
    }

    /// Whether nothing would tell the app of a change to the tables any more.
    var isConnectionLost: Bool { session == nil || tunnelEnd != nil }

    /// Opens the diagram of a table, or shows the one that is open.
    func openDiagram(of table: SchemaObject) {
        guard let session else { return }
        let id = WorkspaceTab.diagramID(of: table)
        if case .diagram(let state)? = tab(for: id) {
            state.wantsFocus = true
            activeTabID = id
            return
        }
        guard let loader = makeDiagramLoader(for: table) else { return }
        let state = DiagramTabState(loader: loader, database: databaseName(of: table, in: session), driver: session.config.driver)
        openTab(.diagram(state))
        state.load()
    }

    /// The database that holds a table. On MySQL and MariaDB it is what the
    /// catalog calls a schema; SQLite has a file in its place.
    private func databaseName(of table: SchemaObject, in session: Session) -> String {
        if session.config.driver == .mysql, let database = table.database { return database }
        return table.catalog ?? session.config.database ?? session.displayName
    }

    /// Opens the rows of a table on a diagram, also of one that the sidebar
    /// does not list, such as one in another database of a MySQL server.
    func openData(of id: DiagramNodeID, from diagram: DiagramTabState) {
        guard let table = Self.table(id, besides: diagram.table, in: objects) ?? diagram.readTable(id) else { return }
        select(table)
    }

    /// The table of a card, in the database of the table the diagram was
    /// opened from. A card's ID does not say in which database it is.
    static func table(_ id: DiagramNodeID, besides root: SchemaObject, in objects: [SchemaObject]) -> SchemaObject? {
        objects.first {
            $0.kind.isRelational && $0.catalog == root.catalog && DiagramNodeID(DiagramModelBuilder.ref(of: $0)) == id
        }
    }

    func closeDiagram(_ state: DiagramTabState) {
        state.cancel()
        closeDiagramLoader(state.loader)
    }

    /// Ends the reading of a diagram that is closed. The connection closes
    /// with the last diagram, so the server does not keep one for nothing.
    func closeDiagramLoader(_ loader: DiagramLoader) {
        loader.cancel()
        diagramLoaders.removeAll { $0 === loader }
        guard diagramLoaders.isEmpty, let session else { return }
        let connections = diagramConnections
        // Not `close(sessionID:)`, which opens none again for this session.
        diagramRelease = Task { await connections.abandon(sessionID: session.id) }
    }

    /// Ends the diagrams that go with the workspace's window. One in a window
    /// of its own goes on, like the session, and so does the connection that
    /// is closed with the last diagram.
    /// - Returns: the connections to close, nil while a diagram goes on.
    func closeDiagramsOfWindow() -> MetadataConnections? {
        let detached = tabs.compactMap { tab -> DiagramLoader? in
            if case .diagram(let state) = tab, detachedTabIDs.contains(tab.id) { state.loader } else { nil }
        }
        for loader in diagramLoaders where !detached.contains(where: { $0 === loader }) { loader.cancel() }
        diagramLoaders = detached
        return detached.isEmpty ? diagramConnections : nil
    }

    /// Ends every reading. The caller closes the connection.
    func closeDiagramLoaders() {
        for loader in diagramLoaders { loader.cancel() }
        diagramLoaders = []
        diagramRelease = nil
    }
}
