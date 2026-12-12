import BerryCore
import BerryMCP
import BerryMCPRelay
import BerryStore
import Foundation
import os

/// Starts the relay that serves berrydb-mcp helpers from this process, over
/// a socket in the application group container the helper can also reach.
enum MCPRelayLaunch {
    private static let log = Logger(subsystem: "dev.berrydb", category: "mcp-relay")

    /// The signature a connecting helper must carry. A debug build admits
    /// any process of the same user: neither it nor a helper built beside it
    /// is signed by the team, and the socket file's mode 0600 already keeps
    /// other users out.
    static var peerRequirement: String? {
        #if DEBUG
        return nil
        #else
        return #"anchor apple generic and identifier "dev.berrydb.mcp" and certificate leaf[subject.OU] = "CAJ8TACZKD""#
        #endif
    }

    /// `mcp.sock` in the group container, or, for a build without the
    /// application-groups entitlement, beside the store in Application
    /// Support.
    static func socketURL() throws -> URL {
        let folder = try AppGroup.containerURL()
            ?? BerryStore.defaultStoreURL().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("mcp.sock")
    }

    /// Opens the store for the relay and starts listening, or logs why not
    /// and returns nil; the app runs without the relay then. Called off the
    /// main actor: only the read-write open below runs on it.
    static func start() async -> MCPRelayServer? {
        do {
            let storePath = try BerryStore.defaultStoreURL().path
            // The read-write open applies any pending migration, which the
            // read-only open refuses to run; sessions then read through a
            // read-only handle, as the helper did when it opened the store
            // itself. The workspace opens the store read-write on the main
            // actor, and two read-write opens at once race in the migrator:
            // paired opens of a fresh store from two threads failed with
            // "table already exists" or "duplicate column name" in 20 of 60
            // trials. Running this open on the main actor too orders the two.
            try await MainActor.run { _ = try BerryStore(path: storePath) }
            let store = try BerryStore.openReadOnly(path: storePath)
            // Sessions are mostly idle. The store's caches are released once
            // requests stop for a few seconds, and on memory pressure the
            // cached table graphs go with them.
            let metadata = MCPMetadataService(store: store)
            let memory = StoreMemoryManager(store: store, onPressure: { [metadata] in metadata.dropCachedGraphs() })
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
            let diagnose: @Sendable (String) -> Void = { log.error("\($0, privacy: .public)") }
            return try MCPRelayServer.start(socketURL: socketURL(), peerRequirement: peerRequirement) { handshake in
                // The coordinator is not kept: each live read opens its own
                // connection and closes it as the request unwinds, so a
                // session that ended holds no connection.
                MCPRelaySessionComposition.dependencies(
                    store: store, storePath: storePath, metadata: metadata,
                    explicitProject: handshake.project, workingDirectory: handshake.cwd, version: version,
                    onRequest: { [memory] in memory.touch() },
                    diagnostics: diagnose, sessionDiagnostics: diagnose
                ).0
            }
        } catch let error as MCPRelayError {
            log.error("MCP relay not started: \(error.description, privacy: .public)")
        } catch {
            log.error("MCP relay not started: \(error.localizedDescription)")
        }
        return nil
    }
}
