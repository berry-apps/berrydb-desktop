import BerryCredentials
import BerryMCP
import BerryMCPServer
import BerryStore
import Foundation

/// Composes the server dependencies of one MCP session over the BerryDB
/// store. The app builds one per relay connection; the berrydb-mcp helper
/// builds one for the session it serves on standard input and output.
///
/// Nothing composed here connects until a live read is called. The integrity
/// key is read from `accessKeys` on every tool or resource request once
/// selection has chosen a project, whether or not that project is enabled.
/// Connection secrets are read from the Keychain only for a live-read
/// profile, and only after the project's integrity and the profile's
/// verified switch have passed.
public enum MCPRelaySessionComposition {
    /// The server's dependencies over `store`, answering metadata from
    /// `metadata` and reporting every request to `onRequest`. The integrity
    /// key is loaded inside `verify`, which runs on every tool or resource
    /// request once selection has chosen a project, including while that
    /// project is disabled or after it was deleted, because the key is read
    /// before the project row. A key rotated in the app therefore applies to
    /// the next request, and a session whose selection chose no project never
    /// touches the Keychain.
    ///
    /// Tool calls are recorded in the audit file beside the store at
    /// `storePath` rather than at a fixed location, so a session served from
    /// a test store leaves the real audit file alone. The audit key is read
    /// from `auditKeys` only when a call's query is digested, so a session
    /// that never serves a live read, including one that selected no project,
    /// never reads it. Audit write and digest failures go to `diagnostics`;
    /// session diagnostics, such as an unreadable store, go to
    /// `sessionDiagnostics`.
    ///
    /// Also returns the connection coordinator, which owns every connection a
    /// live read opened. Each request opens its own connection and closes it
    /// as the request unwinds; `closeAll()` cancels the requests still in
    /// flight and closes theirs within a deadline.
    public static func dependencies(
        store: BerryStore,
        storePath: String,
        metadata: MCPMetadataService,
        explicitProject: MCPProjectReference?,
        workingDirectory: String,
        version: String,
        onRequest: @escaping @Sendable () -> Void,
        diagnostics: @escaping @Sendable (String) -> Void,
        sessionDiagnostics: @escaping @Sendable (String) -> Void = MCPSessionContext.standardError,
        accessKeys: MCPAccessKeyStore = .keychain,
        auditKeys: MCPAuditKeyStore = .keychain
    ) -> (BerryMCPServerFactory.Dependencies, MCPConnectionCoordinator) {
        let resolver = MCPProjectContextResolver(
            loadProjects: { try store.mcpProjects() },
            verify: { try store.verifiedMCPProject(id: $0, key: accessKeys.load()) }
        )
        let source = MCPSessionProjectSource()
        let liveResolver = MCPProjectResolver(
            loadProject: { await source.project() },
            profile: MCPProjectResolver.storeProfileLoader(store: store, credentialResolver: .keychain)
        )
        let coordinator = MCPConnectionCoordinator(resolver: liveResolver)
        // Both services take their slots from the live-read service, so SQL
        // reads and DynamoDB queries together stay within one cap.
        let liveReads = MCPLiveReadService(coordinator: coordinator)
        let dependencies = BerryMCPServerFactory.Dependencies(
            resolver: resolver,
            metadata: metadata,
            explicitProject: explicitProject,
            workingDirectory: workingDirectory,
            version: version,
            liveReads: BerryMCPServerFactory.LiveReads(
                service: liveReads, projectSource: source, partition: MCPPartitionQueryService(sharing: liveReads)
            ),
            diagnostics: sessionDiagnostics,
            onRequest: onRequest,
            audit: MCPAudit(
                writer: MCPAuditWriter(url: MCPAuditLog.url(besideStore: storePath), diagnostics: diagnostics),
                digester: MCPAuditDigester(keyStore: auditKeys, diagnostics: diagnostics)
            )
        )
        return (dependencies, coordinator)
    }

    /// A relay session composed as `dependencies` composes one. When the
    /// session ends, the coordinator cancels the live reads still in flight
    /// and closes their connections within its deadline.
    public static func session(
        store: BerryStore,
        storePath: String,
        metadata: MCPMetadataService,
        handshake: RelayHandshake,
        version: String,
        onRequest: @escaping @Sendable () -> Void,
        diagnostics: @escaping @Sendable (String) -> Void,
        sessionDiagnostics: @escaping @Sendable (String) -> Void = MCPSessionContext.standardError,
        accessKeys: MCPAccessKeyStore = .keychain,
        auditKeys: MCPAuditKeyStore = .keychain
    ) -> MCPRelaySession {
        let (dependencies, coordinator) = self.dependencies(
            store: store, storePath: storePath, metadata: metadata, explicitProject: handshake.project,
            workingDirectory: handshake.cwd, version: version, onRequest: onRequest, diagnostics: diagnostics,
            sessionDiagnostics: sessionDiagnostics, accessKeys: accessKeys, auditKeys: auditKeys
        )
        return MCPRelaySession(dependencies: dependencies, onEnd: { _ = await coordinator.closeAll() })
    }
}
