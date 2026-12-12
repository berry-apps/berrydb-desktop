import BerryCore
import BerryMCP
import BerryMCPRelay
import BerryStore
import Foundation
import os

/// Starts the relay that serves berrydb-mcp helpers from this process, over
/// a socket in the application group container the helper can also reach.
enum MCPRelayLaunch {
    fileprivate static let log = Logger(subsystem: "dev.berrydb", category: "mcp-relay")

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

    /// Starts listening, or logs why not and returns nil; the app runs
    /// without the relay then. Binding blocks, so it is called off the main
    /// thread. The store is not opened here but by the first session.
    static func start() -> MCPRelayServer? {
        let store = RelayStore()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        // Diagnostics can name projects or describe store contents, so they
        // keep the unified log's default private redaction.
        let diagnose: @Sendable (String) -> Void = { log.error("\($0)") }
        do {
            return try MCPRelayServer.start(socketURL: socketURL(), peerRequirement: peerRequirement) { handshake in
                let opened = try await store.open()
                return MCPRelaySessionComposition.session(
                    store: opened.store, storePath: opened.path, metadata: opened.metadata, handshake: handshake,
                    version: version, onRequest: { [memory = opened.memory] in memory.touch() },
                    diagnostics: diagnose, sessionDiagnostics: diagnose
                )
            }
        } catch let error as MCPRelayError {
            log.error("MCP relay not started: \(error.description, privacy: .public)")
        } catch {
            log.error("MCP relay not started: \(error.localizedDescription)")
        }
        return nil
    }
}

/// The relay's own read-only handle on the store, opened when the first
/// session needs it rather than at launch, and shared by every session.
private actor RelayStore {
    struct Opened: Sendable {
        let store: BerryStore
        let path: String
        let metadata: MCPMetadataService
        let memory: StoreMemoryManager
    }

    private var opening: Task<Opened, Error>?

    /// The open handle; a failed open is retried by the next session.
    func open() async throws -> Opened {
        if let opening, let opened = try? await opening.value {
            return opened
        }
        let task = Task { try await Self.openNow() }
        opening = task
        do {
            return try await task.value
        } catch {
            opening = nil
            throw error
        }
    }

    private static func openNow() async throws -> Opened {
        let path = try BerryStore.defaultStoreURL().path
        // The read-write open applies any pending migration, which the
        // read-only open refuses to run; sessions then read through a
        // separate read-only handle, as the helper did when it opened the
        // store itself. The workspace opens the store read-write on the main
        // actor, and two read-write opens at once race in the migrator:
        // paired opens of a fresh store from two threads failed with "table
        // already exists" or "duplicate column name" in 20 of 60 trials.
        // Running this open on the main actor too orders the two.
        try await MainActor.run { _ = try BerryStore(path: path) }
        let store = try BerryStore.openReadOnly(path: path)
        // Sessions are mostly idle. The store's caches are released once
        // requests stop for a few seconds, and on memory pressure the cached
        // table graphs go with them.
        let metadata = MCPMetadataService(store: store)
        let memory = StoreMemoryManager(store: store, onPressure: { [metadata] in metadata.dropCachedGraphs() })
        return Opened(store: store, path: path, metadata: metadata, memory: memory)
    }
}
