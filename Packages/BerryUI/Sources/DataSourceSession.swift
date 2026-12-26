import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryTunnel
import Foundation

/// The NoSQL/vector sibling of `Session` (BerryCore) — one active
/// `DataSourceDriver` connection per workspace, mutually exclusive with the
/// SQL `session` on `WorkspaceViewModel`:
/// connecting to one tears down the other.
public struct DataSourceSession: ProtectedSession, Sendable, Identifiable {
    public let id: UUID
    /// Saved profile this session was opened from — mirrors `Session.profileID`.
    public let profileID: UUID?
    package let liveProtection: LiveProtection
    let live: ReopenableConnection<any DataSourceConnection>
    public var connection: any DataSourceConnection { live.current }
    /// Nil where the server does not hold several databases.
    var workingDatabase: String? { (connection as? any DatabaseListing)?.workingDatabase }
    public let kind: DataSourceKind
    public let capabilities: DataSourceCapabilities
    public let driverDisplayName: String
    /// The connection's display name (profile name). `Session.displayName`
    /// reads `config.name` from a stored `ConnectionConfig`; there is no
    /// equivalent config kept here, so this carries the same value directly.
    public let displayName: String
 /// Non-nil when the connection runs through an SSH tunnel
    /// closed together with the session, mirroring `Session.tunnel`.
    public let tunnel: SSHTunnel?
    /// What an editor on this connection completes.
    let searchNames = SearchNames()
    /// Opens another connection like `connection`, through the same tunnel,
    /// also in place of one that was lost with it. The caller closes it.
    let openAnother: OpenAnother?

    public typealias OpenAnother = @Sendable () async throws -> any DataSourceConnection

    public init(
        id: UUID = UUID(),
        profileID: UUID?,
        isProduction: Bool = false,
        protection: ConnectionProtection? = nil,
        connection: any DataSourceConnection,
        kind: DataSourceKind,
        capabilities: DataSourceCapabilities,
        driverDisplayName: String,
        displayName: String,
        tunnel: SSHTunnel? = nil,
        openAnother: OpenAnother? = nil
    ) {
        self.id = id
        self.profileID = profileID
        liveProtection = LiveProtection(protection ?? ConnectionProtection(isProduction: isProduction))
        live = ReopenableConnection(connection, tunnel: tunnel, connect: openAnother)
        self.kind = kind
        self.capabilities = capabilities
        self.driverDisplayName = driverDisplayName
        self.displayName = displayName
        self.tunnel = tunnel
        self.openAnother = openAnother
    }

    func reopen() async throws {
        try await live.reopen(prepare: { await register($0) }, close: { await $0.close() })
    }

    /// Closes the connection and its tunnel once the writes that were sent
    /// have ended.
    func closeWhenIdle() async {
        await live.waitForWrites()
        await connection.close()
        await tunnel?.close()
    }

    /// Marks `connection`, the session's own one, as BerryDB's in the list of
    /// what runs on the server.
    func register(_ connection: any DataSourceConnection) async {
        guard let identifying = connection as? any ServerSessionIdentifying else { return }
        await OwnServerSessions.shared.register(identifying, role: .main, sessionID: id, profileID: profileID)
    }

    /// Runs `query`. Through a tunnel, a lost connection is reported as
    /// `ReopenableConnection.sending` does.
    func query(_ query: DataSourceQuery, isWrite: Bool = false) -> AsyncThrowingStream<DataSourceEvent, Error> {
        live.query(query, isWrite: isWrite)
    }
}

extension DataSourceSession {
    /// Ends the read of this session that was sent with `tag`. MongoDB
    /// answers one command of a connection after the other, so without this
    /// the next read would wait for the one that nobody wants any more, and
    /// the request to stop it has to come over another connection. Only the
    /// login's own operations are looked at.
    func stopRead(tagged tag: String) async {
        guard let openAnother, connection is any OperationMonitoring, let another = try? await openAnother() else { return }
        if let monitoring = another as? any OperationMonitoring {
            let ownOnly = ActivityAccess(leavesOutSessions: true)
            let running = try? await monitoring.operations(ownConnections: [:], knownAccess: ownOnly)
            for operation in running?.sessions ?? [] where operation.query.contains(tag) {
                try? await monitoring.stopOperation(operation.key.id)
            }
        }
        await another.close()
    }
}
