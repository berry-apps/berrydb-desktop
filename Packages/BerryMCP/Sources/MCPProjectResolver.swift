import BerryCredentials
import BerryDriverKit
import BerryStore
import Foundation

/// What a tool needs from a profile: metadata never opens a connection;
/// liveRead requires the verified per-profile switch (spec §8.4).
public enum MCPAccessLevel: Sendable {
    case metadata
    case liveRead
}

/// Why `MCPProjectResolver.resolve(profileID:access:)` refused a profile.
/// With the store-backed resolver every case is raised before any
/// credential is read or connection opened. `unauthorizedProfile` is
/// reported the same way whether or not the profile exists, so the error
/// never reveals profiles outside the selected project.
public enum MCPProjectResolutionError: Error, Equatable, Sendable {
    case projectNotFound
    case projectDisabled
    case unauthorizedProfile(UUID)
    case liveReadNotEnabled(UUID)
    case liveReadExpired(UUID)
    case missingProfile(UUID)
    case unsupportedDriver(String)
    /// A DynamoDB profile that connects over SSH; the helper opens no tunnel for it.
    case tunnelUnsupported(UUID)
}

/// A resolved profile ready for the connection coordinator: its ID, driver,
/// and a `ConnectionConfig` that carries the profile's Keychain secrets in
/// memory. Only produced by `MCPProjectResolver` after the project and
/// access checks pass, and never serialized or returned to an MCP client.
public struct MCPConnectionProfile: Sendable {
    public let id: UUID
    public let driverID: DriverID
    public let config: ConnectionConfig
    /// True when the saved profile carries the production label, or when
    /// the project's access row for it was sealed under the label (see
    /// `MCPVerifiedProject.productionSealedProfileIDs`), whichever is
    /// stricter. It selects tighter result limits only; it never decides
    /// authorization.
    public let isProduction: Bool
    /// Column names whose values never leave the helper, as verified for the
    /// project's access row (lowercased, deduplicated, sorted).
    public let redactedColumns: [String]

    public init(
        id: UUID, driverID: DriverID, config: ConnectionConfig,
        isProduction: Bool = false, redactedColumns: [String] = []
    ) {
        self.id = id
        self.driverID = driverID
        self.config = config
        self.isProduction = isProduction
        self.redactedColumns = redactedColumns
    }

    /// The same profile with `columns` as its redactions, and under the
    /// production limits when `sealedProduction` says its access row was
    /// sealed under the label, whatever the profile's own label says now.
    public func verified(redacting columns: [String], sealedProduction: Bool) -> MCPConnectionProfile {
        MCPConnectionProfile(
            id: id, driverID: driverID, config: config,
            isProduction: isProduction || sealedProduction, redactedColumns: columns
        )
    }
}

/// Reads a profile's secrets for the helper. Injectable so tests never
/// touch the real Keychain; `keychain` reads them through
/// `KeychainService`, whose items only BerryDB-signed binaries can read.
/// The returned secrets stay in memory and are never logged or emitted.
public struct MCPCredentialResolver: Sendable {
    public let resolve: @Sendable (UUID) async throws -> ConnectionSecrets

    public init(resolve: @escaping @Sendable (UUID) async throws -> ConnectionSecrets) {
        self.resolve = resolve
    }

    public static let keychain = MCPCredentialResolver { profileID in
        ConnectionSecrets(
            dbPassword: KeychainService.readPassword(profileID: profileID),
            sshPassword: KeychainService.readPassword(kind: .ssh, profileID: profileID),
            sshPassphrase: KeychainService.readPassword(kind: .sshPassphrase, profileID: profileID),
            elasticsearchAPIKey: KeychainService.readPassword(kind: .elasticsearchAPIKey, profileID: profileID),
            sshJumpHosts: KeychainService.readPassword(kind: .sshJumpHosts, profileID: profileID)
        )
    }
}

/// Resolves a profile for one request of the helper's selected project.
///
/// The project is reloaded on every call so disabling a project or a
/// profile's live reads in the app takes effect on the next request.
/// Unassigned profiles produce the same error whether or not they exist.
public struct MCPProjectResolver: Sendable {
    private let loadProject: @Sendable () async throws -> MCPVerifiedProject?
    private let loadProfile: @Sendable (UUID, MCPVerifiedProject) async throws -> MCPConnectionProfile?

    /// Injectable sources for tests. `loadProject` must return a freshly
    /// verified view of the selected project on every call (it is invoked
    /// once per `resolve`), and `profile` is only called after every access
    /// check has passed, so a refused request never reads credentials.
    public init(
        loadProject: @escaping @Sendable () async throws -> MCPVerifiedProject?,
        profile: @escaping @Sendable (UUID) async throws -> MCPConnectionProfile?
    ) {
        self.loadProject = loadProject
        self.loadProfile = { id, _ in try await profile(id) }
    }

    /// Opens a connection as `loadProject` read it for its check, and reads
    /// its secrets through `credentialResolver`, so a password goes only to
    /// the address that was checked. Only a connection with live reads has
    /// been checked; any other counts as missing.
    public init(
        loadProject: @escaping @Sendable () async throws -> MCPVerifiedProject?,
        credentialResolver: MCPCredentialResolver
    ) {
        self.loadProject = loadProject
        self.loadProfile = { id, verified in
            guard let checked = verified.checkedProfiles[id] else { return nil }
            return try await Self.connection(to: checked, credentialResolver: credentialResolver)
        }
    }

    /// Resolves against `store` for the project `projectID`. Every call
    /// re-verifies the project's integrity tags with the key `keyStore`
    /// loads at that moment (a missing key means no live reads), and reads
    /// secrets through `credentialResolver` only for a profile that passed
    /// those checks.
    public init(
        store: BerryStore,
        projectID: UUID,
        keyStore: MCPAccessKeyStore = .keychain,
        credentialResolver: MCPCredentialResolver = .keychain
    ) {
        self.init(
            loadProject: { try store.verifiedMCPProject(id: projectID, key: keyStore.load()) },
            credentialResolver: credentialResolver
        )
    }

    /// The drivers the helper opens a read-only session for: SQL drivers
    /// through `MCPConnectionFactories.enforceSQLReadOnly`, DynamoDB through
    /// partition queries. The helper reads secrets for no other.
    private static let liveReadDrivers: Set<DriverID> = [.postgres, .mysql, .sqlite, .dynamodb]

    /// `profile` with its secrets. `isProduction` follows its environment
    /// label; `resolve` then raises it for a row sealed under the label.
    /// A profile whose driver has no read-only session the helper can open
    /// throws `unsupportedDriver` before its secrets are read, so its
    /// Keychain items are never asked for and no connection is attempted,
    /// whatever check a caller made before.
    static func connection(
        to profile: ConnectionProfile, credentialResolver: MCPCredentialResolver
    ) async throws -> MCPConnectionProfile {
        guard let driverID = DriverID(rawValue: profile.driverID), liveReadDrivers.contains(driverID) else {
            throw MCPProjectResolutionError.unsupportedDriver(profile.driverID)
        }
        // The partition factory opens the profile's own endpoint and never
        // a tunnel, so a tunnelled DynamoDB profile is refused here, before
        // its secrets are read.
        if driverID == .dynamodb, profile.sshEnabled {
            throw MCPProjectResolutionError.tunnelUnsupported(profile.id)
        }
        let secrets = try await credentialResolver.resolve(profile.id)
        return MCPConnectionProfile(
            id: profile.id,
            driverID: driverID,
            config: profile.makeConfig(
                password: secrets.dbPassword,
                sshPassword: secrets.sshPassword,
                sshPassphrase: secrets.sshPassphrase,
                elasticsearchAPIKey: secrets.elasticsearchAPIKey,
                jumpHostSecrets: SSHJumpHostSecret.decode(secrets.sshJumpHosts)
            ),
            isProduction: profile.isProduction
        )
    }

    /// Resolves `profileID` against the freshly loaded project. `.metadata`
    /// access needs no credentials, but this call still loads them through
    /// `loadProfile` for either access level, and the store serves only
    /// connections with live reads; the connection coordinator,
    /// its only caller, always requests `.liveRead`.
    public func resolve(profileID: UUID, access: MCPAccessLevel) async throws -> MCPConnectionProfile {
        guard let verified = try await loadProject() else { throw MCPProjectResolutionError.projectNotFound }
        guard verified.project.isEnabled else { throw MCPProjectResolutionError.projectDisabled }
        guard verified.project.profiles.contains(where: { $0.profileID == profileID }) else {
            throw MCPProjectResolutionError.unauthorizedProfile(profileID)
        }
        if access == .liveRead {
            // An expired row is in neither the live nor the sealed set, so
            // the expired set is asked first: otherwise it would read as
            // "not enabled" and the user would not learn that renewing the
            // consent is what restores the access.
            if verified.expiredLiveReadProfileIDs.contains(profileID) {
                throw MCPProjectResolutionError.liveReadExpired(profileID)
            }
            if !verified.liveReadProfileIDs.contains(profileID) {
                throw MCPProjectResolutionError.liveReadNotEnabled(profileID)
            }
        }
        guard let profile = try await loadProfile(profileID, verified) else {
            throw MCPProjectResolutionError.missingProfile(profileID)
        }
        let redactions = verified.project.profiles.first(where: { $0.profileID == profileID })?.redactedColumns ?? []
        return profile.verified(
            redacting: redactions, sealedProduction: verified.productionSealedProfileIDs.contains(profileID)
        )
    }
}
