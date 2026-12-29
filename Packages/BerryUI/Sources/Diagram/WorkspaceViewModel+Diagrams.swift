import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryGraph
import Foundation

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
    /// yet. The tab of a Mermaid diagram has a button of its own, which knows
    /// when the drawing is there.
    var printDiagram: (() -> Void)? {
        guard case .diagram(let state) = activeTab, state.canExport else { return nil }
        return { state.print() }
    }

    var selectedTable: SchemaObject? {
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
    var isConnectionLost: Bool { session == nil || tunnelWatch.map { $0.state != .connected } == true }

    func openDiagram(of table: SchemaObject) { openDiagram(.table(table)) }

    /// Opens a diagram, or shows the one that is open.
    /// - Parameter names: what a statement names besides its tables. Nil for
    ///   a diagram that is not of a statement.
    func openDiagram(_ subject: DiagramSubject, withoutNames names: [String]? = nil) {
        guard let session else { return }
        if let state = shownDiagram(WorkspaceTab.diagramID(of: subject)) {
            // The overview was read again, and the group has other tables.
            if let names {
                state.load(subject, without: names)
            } else if subject.isGroup, state.subject != subject {
                state.load(subject)
            }
            state.wantsFocus = true
            activeTabID = WorkspaceTab.diagram(state).id
            return
        }
        guard let loader = makeDiagramLoader(for: subject) else { return }
        let database: String = switch subject {
        case .table(let table): databaseName(of: table, in: session)
        case .schema(let schema, let name, let catalog), .group(_, let name, let schema, let catalog):
            // The name of a group is not that of a database.
            session.config.driver == .mysql ? schema ?? name : catalog ?? session.config.database ?? schema ?? session.displayName
        case .saved: ""
        }
        let state = DiagramTabState(
            loader: loader, database: database, driver: session.config.driver, relationships: relationships(onDiagramOf: subject.catalog)
        ) { [weak self] in
            self?.joinReader(for: session)
        }
        openTab(.diagram(state))
        state.load(subject, without: names ?? [])
    }

    // MARK: Of a statement

    var canShowTables: Bool { session.map { Self.hasDiagrams($0.config.driver) } ?? false }

    var showTablesAsDiagram: (() -> Void)? {
        guard case .editor(let document) = activeTab, canShowTables else { return nil }
        return { self.showTables(of: document) }
    }

    /// Opens a diagram of the tables that the statement at the caret reads or
    /// writes. The next statement of the same tab takes its place.
    func showTables(of document: EditorDocument) {
        guard let session, canShowTables else { return }
        let driver = session.config.driver
        let read: StatementTables
        do {
            read = StatementTables(
                in: try document.currentStatement(driver: driver), among: tableNames(of: session), driver: driver
            )
        } catch {
            quickActionError = error.localizedDescription
            return
        }
        guard let first = read.tables.first else {
            quickActionError = DiagramText.unknownNames(read.unknown, isOnly: true)
            return
        }
        let subject = DiagramSubject.group(
            read.tables.map { TableRef(database: $0.database, name: $0.name) }, name: document.title,
            schema: driver == .mysql ? first.database : nil, catalog: first.catalog
        )
        openDiagram(subject, withoutNames: read.unknown)
    }

    /// Reads the joins of the statements that were run on the connection
    /// before. Nil for one that logs none, also when older ones are there:
    /// who turned the log off does not expect it to be used.
    func joinReader(for session: Session) -> DiagramJoinReader? {
        guard let store, let profile = profiles.first(where: { $0.id == session.profileID }), profile.historyEnabled else { return nil }
        let (names, driver) = (tableNames(of: session), session.config.driver)
        return { [id = profile.id, database = shownDatabase] in
            let entries = (try? store.history(for: .profile(id), in: database, limit: DiagramText.checkedQueries)) ?? []
            // Each statement counts once, however often it was run.
            let statements = Set(entries.filter { $0.status == "success" }.map(\.sql))
            return DiagramJoin.places(in: Array(statements), among: names, driver: driver)
        }
    }

    func tableNames(of session: Session) -> TableNames {
        TableNames(objects, driver: session.config.driver, database: listedDatabase ?? session.config.database)
    }

    /// The database that holds a table. On MySQL and MariaDB it is what the
    /// catalog calls a schema; SQLite has a file in its place.
    func databaseName(of table: SchemaObject, in session: Session) -> String {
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

    /// The open diagram that `WorkspaceTab.diagramID` names, also one in a
    /// window of its own, whose tab has another ID.
    func shownDiagram(_ id: String) -> DiagramTabState? {
        for case .diagram(let state) in tabs where WorkspaceTab.diagramID(of: state.subject) == id { return state }
        return nil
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
        if diagramLoaders.isEmpty { releaseDiagramConnection() }
    }

    private func releaseDiagramConnection() {
        guard let session else { return }
        let connections = diagramConnections
        // Not `close(sessionID:)`, which opens none again for this session.
        diagramRelease = Task { await connections.abandon(sessionID: session.id) }
    }

    /// Ends the diagrams that go with the workspace's window. One in a window
    /// of its own goes on, like the session, and so does the connection that
    /// is closed with the last diagram.
    /// - Returns: the connections to close. Nil while a tab in a window of its
    ///   own goes on, since a diagram can be opened from there.
    func closeDiagramsOfWindow() -> MetadataConnections? {
        for case .diagram(let state) in tabs where !detachedTabIDs.contains(WorkspaceTab.diagram(state).id) {
            state.relationships?.rows.close()
        }
        let detached = tabs.compactMap { tab -> DiagramLoader? in
            if case .diagram(let state) = tab, detachedTabIDs.contains(tab.id) { state.loader } else { nil }
        }
        for loader in diagramLoaders where !detached.contains(where: { $0 === loader }) { loader.cancel() }
        diagramLoaders = detached
        guard !detachedTabIDs.isEmpty else { return diagramConnections }
        if detached.isEmpty { releaseDiagramConnection() }
        return nil
    }

    /// Ends every reading. The caller closes the connection.
    func closeDiagramLoaders() {
        for loader in diagramLoaders { loader.cancel() }
        diagramLoaders = []
        diagramRelease = nil
    }
}
