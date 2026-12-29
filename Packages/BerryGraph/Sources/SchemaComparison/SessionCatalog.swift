import BerryCore
import BerryDriverKit

/// The catalog of a server on a connection that nothing else uses, with what
/// a `SchemaSnapshotReader` has to know of the server.
public struct SessionCatalog: Sendable {
    public let introspector: any TableRulesReading
    public let connection: any DriverConnection
    public let engine: SchemaSnapshot.Engine
    public let version: String

    public init(
        introspector: any TableRulesReading, connection: any DriverConnection, engine: SchemaSnapshot.Engine, version: String
    ) {
        self.introspector = introspector
        self.connection = connection
        self.engine = engine
        self.version = version
    }

    /// Asks the server for its version. Nil for a kind of database whose rules
    /// cannot be read.
    package init?(on connection: any DriverConnection, driver: DriverID) async throws {
        let version = try await ServerVersion.read(on: connection, driver: driver) ?? ""
        guard let engine = SchemaSnapshot.Engine(driver: driver, version: version),
              let introspector = connection.introspector as? any TableRulesReading else { return nil }
        self.init(introspector: introspector, connection: connection, engine: engine, version: version)
    }

    /// Opens a connection for `work` and closes it after it. The connection
    /// has the settings of the session and takes its SSH tunnel. It starts in
    /// the database of those settings, also when the session has changed to
    /// another one since; `CatalogFacts.database` tells which one was read.
    ///
    /// On PostgreSQL, MySQL, MariaDB and SQLite the connection is in read-only
    /// mode, also when the session is not: the server refuses a write, and the
    /// reading fails where the mode cannot be set. SQL Server and libSQL have
    /// no such mode for a connection, so there only the rights of the account
    /// keep `work` from writing.
    ///
    /// Returns at once when the task is cancelled, the session closes or the
    /// tunnel drops, whether or not the server stops its statement: not every
    /// driver can cancel one of an introspector. The connection is closed in
    /// the background for the same reason.
    ///
    /// By default `work` runs in one scope for catalog reads where the driver
    /// has them. Every statement on PostgreSQL then has the time limit of
    /// `MetadataConnections`, which it has only in there. After one that the
    /// server refuses, PostgreSQL takes no other in the same scope, so what
    /// may be refused goes into a `withCatalogReads(on:)` of its own, as a
    /// `SchemaSnapshotReader` does. The whole is one transaction there, so
    /// `work` should do nothing slow between two reads: a server can end a
    /// session that is idle in one, and `executeReadOnly`, which needs one of
    /// its own, is refused.
    ///
    /// - Parameter inOneScope: False for `work` that opens a scope for each of
    ///   its reads, as a `SchemaSnapshotReader` and `StatsHarvester` do. No
    ///   lock then lasts until the end, so the harvester also asks for the
    ///   sequences of PostgreSQL, which it leaves out in a scope of its
    ///   caller. A statement outside such a scope has no time limit there.
    public static func reading<Value: Sendable>(
        _ session: Session, inOneScope: Bool = true, _ work: @escaping @Sendable (SessionCatalog) async throws -> Value
    ) async throws -> Value {
        guard !session.hasPrivateDatabase else {
            throw DriverError.unsupported("Another connection cannot see a database in memory or a temporary one.")
        }
        try session.gate.requireOpen()
        let connections = MetadataConnections(isReadOnly: true)
        // Also closes a connection that opens only after the reading was
        // given up.
        defer { Task { await connections.close(sessionID: session.id) } }
        return try await promptAnswer(unless: {
            await session.gate.untilClosed()
            throw DriverError.notConnected
        }, of: {
            try await promptAnswer(whileConnected: session.tunnel?.statuses(), of: {
                let connection = try await connections.connection(for: session)
                return try await withTaskCancellationHandler {
                    guard let catalog = try await SessionCatalog(on: connection, driver: session.config.driver) else {
                        throw DriverError.unsupported("The schema of this kind of database cannot be read.")
                    }
                    guard inOneScope else { return try await work(catalog) }
                    return try await withCatalogReads(on: catalog.introspector) { try await work(catalog) }
                } onCancel: {
                    connection.cancelCurrentQuery()
                }
            })
        })
    }
}
