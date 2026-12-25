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

    /// A reading of a diagram, which has not started yet. Nil without a
    /// connection that has diagrams, and for a view, which has no foreign
    /// keys.
    func makeDiagramLoader(for subject: DiagramSubject) -> DiagramLoader? {
        guard let session, Self.hasDiagrams(session.config.driver) else { return nil }
        if case .table(let table) = subject, table.kind != .table { return nil }
        let loader = DiagramLoader(subject, session: session, reader: diagramReader, after: diagramRelease)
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
        case .diagram(let state) where selectedTable.map(DiagramSubject.table) ?? state.subject == state.subject: return nil
        default: object = selectedTable
        }
        return object?.kind == .table ? object : nil
    }

    /// Prints the diagram in front. Nil when there is none, or none to print
    /// yet.
    var printDiagram: (() -> Void)? {
        switch activeTab {
        case .diagram(let state) where state.canExport: { state.print() }
        case .mermaidDiagram(let state): {
            // Not observed: the menu cannot tell when the drawing arrives.
            guard let rendering = try? MermaidRenderer.shared.cachedResult(source: state.source, isDark: false)?.get() else { return }
            Task { await DiagramExporter().print(rendering.picture, named: state.title) }
        }
        default: nil
        }
    }

    private var selectedTable: SchemaObject? {
        guard selectedObjectIDs.count <= 1, let id = selectedObjectIDs.first ?? selectedObjectID else { return nil }
        return objects.first { $0.id == id }
    }

    /// The schema whose diagram the menu opens when there is no table: the
    /// only one that is listed. Nil on a diagram, which would give way to
    /// another when the shortcut is pressed twice.
    var diagramSchema: DiagramSubject? {
        if case .diagram = activeTab { return nil }
        let tables = objects.lazy.filter { $0.kind == .table }
        guard diagramTarget == nil, selectedObjectIDs.count <= 1, let first = tables.first, tables.allSatisfy({ $0.database == first.database }) else { return nil }
        return diagramSchema(of: first)
    }

    /// The schema of a table, or its database on an engine without schemas.
    /// Nil without a connection that has diagrams.
    func diagramSchema(of table: SchemaObject) -> DiagramSubject? {
        guard let session, Self.hasDiagrams(session.config.driver) else { return nil }
        return .schema(table.database, name: table.database ?? databaseName(of: table, in: session), catalog: table.catalog)
    }

    /// Whether nothing would tell the app of a change to the tables any more.
    var isConnectionLost: Bool { session == nil || tunnelEnd != nil }

    func openDiagram(of table: SchemaObject) { openDiagram(.table(table)) }

    /// Opens a diagram, or shows the one that is open.
    func openDiagram(_ subject: DiagramSubject) {
        guard let session else { return }
        let id = WorkspaceTab.diagramID(of: subject)
        if case .diagram(let state)? = tab(for: id) {
            // The overview was read again, and the group has other tables.
            if subject.isGroup, state.subject != subject { state.load(subject) }
            state.wantsFocus = true
            activeTabID = id
            return
        }
        guard let loader = makeDiagramLoader(for: subject) else { return }
        let database: String = switch subject {
        case .table(let table): databaseName(of: table, in: session)
        case .schema(let schema, let name, let catalog), .group(_, let name, let schema, let catalog):
            // The name of a group is not that of a database.
            session.config.driver == .mysql ? schema ?? name : catalog ?? session.config.database ?? schema ?? session.displayName
        }
        let state = DiagramTabState(loader: loader, database: database, driver: session.config.driver)
        openTab(.diagram(state))
        state.load()
    }

    /// The database that holds a table. On MySQL and MariaDB it is what the
    /// catalog calls a schema; SQLite has a file in its place.
    private func databaseName(of table: SchemaObject, in session: Session) -> String {
        if session.config.driver == .mysql, let database = table.database { return database }
        return table.catalog ?? session.config.database ?? session.displayName
    }

    /// The table of a card, also of one that the sidebar does not list, such
    /// as one in another database of a MySQL server.
    func table(_ id: DiagramNodeID, on diagram: DiagramTabState) -> SchemaObject? {
        Self.table(id, besides: diagram.subject, in: objects) ?? diagram.readTable(id)
    }

    /// The table of a card, in the database that the diagram was opened
    /// from. A card's ID does not say in which database it is.
    static func table(_ id: DiagramNodeID, besides root: DiagramSubject, in objects: [SchemaObject]) -> SchemaObject? {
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
