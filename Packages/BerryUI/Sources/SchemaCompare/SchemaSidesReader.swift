import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import BerryTunnel
import Foundation

/// Reads the sides of a schema comparison that are a server, each on a
/// connection opened for it and closed after it. Statements of the user, an
/// open transaction and a harvest are on others and do not wait for this one.
/// It sends catalog queries only.
struct SchemaSidesReader: Sendable {
    struct Side: Sendable {
        let config: ConnectionConfig
        let profileID: UUID?
        let isProduction: Bool
        /// Nil for all.
        let schemas: [String]?
        /// Access to the files the connection uses, held until it is closed.
        var tokens: [AccessToken] = []

        var connection: PairedConnections.Connection {
            .init(config: config, profileID: profileID, isProduction: isProduction, tokens: tokens)
        }
    }

    typealias SideFailure = PairedConnections.SideFailure
    typealias Refusal = PairedConnections.Refusal
    typealias Report = @Sendable (SchemaComparison.Side, SchemaSnapshotReader.Progress) -> Void

    let manager: ConnectionManager

    private var connections: PairedConnections { PairedConnections(manager: manager) }

    /// Returns as soon as one side fails or the task is cancelled, whether or
    /// not a server stops its statement: the driver for MySQL does not
    /// cancel the statement of an introspector. The connections are then closed
    /// in the background.
    func read(source: Side, target: Side, report: @escaping Report) async throws -> (source: SchemaSnapshot, target: SchemaSnapshot) {
        let answers = try await read([.source: source, .target: target], report: report)
        guard let one = answers[.source], let other = answers[.target] else { throw CancellationError() }
        return (source: one, target: other)
    }

    /// Reads one side or both.
    ///
    /// - Parameter readsListed: whether they are compared with the past or
    ///   saved in a file, which takes the form of the schema history too.
    func read(
        _ sides: [SchemaComparison.Side: Side], readsListed: Bool = false, report: @escaping Report
    ) async throws -> [SchemaComparison.Side: SchemaSnapshot] {
        try await connections.run(holding: sides.values.flatMap(\.tokens)) { own in
            let opened = try await PairedConnections.each(of: sides) { _, side -> Opened in try await open(side, in: own) }
            // MariaDB and MySQL have one driver, so only the servers can tell.
            if let one = opened[.source]?.catalog.engine, let other = opened[.target]?.catalog.engine, one != other {
                throw SchemaComparison.Failure.differentEngines(one, other)
            }
            return try await PairedConnections.each(of: opened) { side, one -> SchemaSnapshot in
                let schemas = sides[side]?.schemas
                let reader = SchemaSnapshotReader(one.catalog, readsListed: readsListed)
                return try await promptAnswer(whileConnected: one.tunnel?.statuses(), of: {
                    try await reader.read(schemas: schemas, progress: { report(side, $0) })
                })
            }
        }
    }

    /// Reads some tables and views of one side once more, or all with nil, as
    /// they are now, and the design of those of `tables`. The designs come
    /// first: when the objects are then what they were, so is each design.
    func readAgain(_ side: Side, watched: Set<SchemaObjectKey>?, tables: [SchemaObjectKey]) async throws -> SchemaScriptTarget {
        try await connections.run(holding: side.tokens) { own in
            let opened = try await open(side, in: own)
            let reader = SchemaSnapshotReader(opened.catalog)
            return try await promptAnswer(whileConnected: opened.tunnel?.statuses(), of: { () async throws -> SchemaScriptTarget in
                var designs: [SchemaObjectKey: TableDesign] = [:]
                for key in tables {
                    try Task.checkCancellation()
                    designs[key] = try await TableDesign.load(TableRef(database: key.database, name: key.name), from: opened.catalog.introspector)
                }
                return SchemaScriptTarget(objects: try await reader.read(named: watched), designs: designs)
            })
        }
    }

    private struct Opened: Sendable {
        let catalog: SessionCatalog
        let tunnel: SSHTunnel?
    }

    private func open(_ side: Side, in own: OwnSessions) async throws -> Opened {
        let driver = side.config.driver
        return try await connections.open(side.connection, in: own) { session in
            guard let catalog = try await SessionCatalog(on: session.connection, driver: driver) else {
                throw Refusal(errorDescription: L("The schema of this kind of database cannot be compared."))
            }
            return Opened(catalog: catalog, tunnel: session.tunnel)
        }
    }
}
