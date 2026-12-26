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
    public let connection: any DataSourceConnection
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
    /// Opens another connection like `connection`, through the same tunnel.
    /// The caller closes it.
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
        self.connection = connection
        self.kind = kind
        self.capabilities = capabilities
        self.driverDisplayName = driverDisplayName
        self.displayName = displayName
        self.tunnel = tunnel
        self.openAnother = openAnother
    }
}
