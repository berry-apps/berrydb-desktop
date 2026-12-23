import BerryCore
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

    /// Ends every reading. The caller closes the connection.
    func closeDiagramLoaders() {
        for loader in diagramLoaders { loader.cancel() }
        diagramLoaders = []
        diagramRelease = nil
    }
}
