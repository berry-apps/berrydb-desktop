import BerryAppGroup
import BerryMCP
import BerryMCPRelay
import BerryStore
import BerryUI
import Foundation
import os

/// Starts the relay that serves berrydb-mcp helpers from this process, over
/// a socket in the application group container the helper can also reach.
enum MCPRelayLaunch {
    fileprivate static let log = Logger(subsystem: "dev.berrydb", category: "mcp-relay")

    /// The team that signs the app and the helper.
    static let teamIdentifier = "CAJ8TACZKD"

    /// The signature a connecting helper must carry, in a build signed by the
    /// team.
    ///
    /// Apple re-signs an app and its nested code for the Mac App Store and
    /// TestFlight. The re-signed helper's leaf certificate is "Apple Mac OS
    /// Application Signing", which carries the Mac App Store marker
    /// extension (`field.1.2.840.113635.100.6.1.9`) and no team in its
    /// subject, so `certificate leaf[subject.OU]` no longer names the team.
    /// Apple's designated requirement for such code tests that marker in
    /// place of the subject, and `codesign -dv` still reports the team in
    /// `TeamIdentifier`. The marker alone is shared by every developer's
    /// App Store code, so the relay also requires `teamIdentifier` from the
    /// signature. A Developer ID or Apple Distribution signature keeps the
    /// team in its subject.
    static let releasePeerRequirement =
        #"anchor apple generic and identifier "dev.berrydb.mcp" and "#
        + #"(certificate leaf[field.1.2.840.113635.100.6.1.9] or certificate leaf[subject.OU] = "\#(teamIdentifier)")"#

    /// The requirement a connecting helper must meet. A debug build admits
    /// any process of the same user: neither it nor a helper built beside it
    /// is signed by the team, and the socket file's mode 0600 already keeps
    /// other users out.
    static var peerRequirement: String? {
        #if DEBUG
        return nil
        #else
        return releasePeerRequirement
        #endif
    }

    /// The team a connecting helper must be signed by; nil exactly when
    /// `peerRequirement` is.
    static var peerTeamIdentifier: String? {
        peerRequirement == nil ? nil : teamIdentifier
    }

    /// `mcp.sock` in the group container, or, for a build without the
    /// application-groups entitlement, beside the store in Application
    /// Support: the socket the helper looks for.
    static func socketURL() throws -> URL {
        let files = MCPRelayFiles.standard()
        try FileManager.default.createDirectory(at: files.folder, withIntermediateDirectories: true)
        return files.socket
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
            return try MCPRelayServer.start(
                socketURL: socketURL(), peerRequirement: peerRequirement, peerTeamIdentifier: peerTeamIdentifier
            ) { handshake in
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

extension MCPRelayLaunch {
    /// Whether a project is enabled, read from the store file; nil when the
    /// store cannot be read. The handle is not kept.
    static func hasEnabledProject() async -> Bool? {
        do {
            return try await RelayStore.openReadOnly().store.mcpProjects().contains(where: \.isEnabled)
        } catch {
            log.error("MCP projects not read: \(error.localizedDescription)")
            return nil
        }
    }

    /// Tells the helper whether the app listens while it runs.
    static func note(hasEnabledProject: Bool) {
        let url = MCPRelayFiles.standard().settings
        var settings = MCPRelaySettings.load(from: url)
        guard settings.hasEnabledProject != hasEnabledProject else { return }
        settings.hasEnabledProject = hasEnabledProject
        do {
            try settings.save(to: url)
        } catch {
            log.error("MCP relay settings not saved: \(error.localizedDescription)")
        }
    }
}

/// Listens for helpers while a project is enabled, and only then: at launch
/// and after each change in Settings it reads the projects again and starts
/// or stops the relay. The steps run one after the other, so two quick
/// changes end in the state of the last.
@MainActor
final class MCPRelaySwitch {
    typealias Stop = @Sendable () async -> Void

    private let hasEnabledProject: @Sendable () async -> Bool?
    private let note: @MainActor (Bool) -> Void
    private let start: @Sendable () async -> Stop?
    private var stopRelay: Stop?
    private var lastStep: Task<Void, Never>?
    private var isClosed = false
    private var observer: (any NSObjectProtocol)?

    init(
        hasEnabledProject: @escaping @Sendable () async -> Bool? = { await MCPRelayLaunch.hasEnabledProject() },
        note: @escaping @MainActor (Bool) -> Void = { MCPRelayLaunch.note(hasEnabledProject: $0) },
        start: @escaping @Sendable () async -> Stop? = {
            // Binding blocks, so it stays off the main thread.
            guard let relay = MCPRelayLaunch.start() else { return nil }
            return { await relay.stop() }
        }
    ) {
        self.hasEnabledProject = hasEnabledProject
        self.note = note
        self.start = start
    }

    /// Reads the projects now and after every change in Settings.
    func open() {
        observer = NotificationCenter.default.addObserver(
            forName: MCPProjectsSettingsModel.projectsChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.projectsChanged() }
        }
        projectsChanged()
    }

    @discardableResult
    func projectsChanged() -> Task<Void, Never> {
        let previous = lastStep
        let step = Task {
            await previous?.value
            await followProjects()
        }
        lastStep = step
        return step
    }

    /// Ends the sessions and removes the socket; nothing starts again.
    func close() async {
        isClosed = true
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        await stopListening()
    }

    /// Projects that cannot be read leave the relay as it is.
    private func followProjects() async {
        guard !isClosed, let isWanted = await hasEnabledProject(), !isClosed else { return }
        note(isWanted)
        guard isWanted else { return await stopListening() }
        guard stopRelay == nil, let started = await start() else { return }
        // The app may have begun to quit while the relay started.
        if isClosed {
            await started()
        } else {
            stopRelay = started
        }
    }

    private func stopListening() async {
        let stop = stopRelay
        stopRelay = nil
        await stop?()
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

    /// The store as it is on disk, once it is up to date. The read-only open
    /// refuses one that is missing, which the read-write open then makes.
    static func openReadOnly() async throws -> (store: BerryStore, path: String) {
        try await StoreUpgrade.shared.finish()
        let path = try BerryStore.defaultStoreURL().path
        if let store = try? BerryStore.openReadOnly(path: path) { return (store, path) }
        // The read-write open makes the file, and applies the steps of one that
        // was locked when `StoreUpgrade` looked at it. Sessions read through a
        // separate read-only handle in either case. The workspace opens the
        // store read-write on the main actor, and two read-write opens at once
        // race in the migrator: paired opens of a fresh store from two threads
        // failed with "table already exists" or "duplicate column name" in 20
        // of 60 trials. Running this open on the main actor too orders the two.
        try await MainActor.run { _ = try BerryStore(path: path) }
        return (try BerryStore.openReadOnly(path: path), path)
    }

    private static func openNow() async throws -> Opened {
        let (store, path) = try await openReadOnly()
        // Sessions are mostly idle. The store's caches are released once
        // requests stop for a few seconds, and on memory pressure the cached
        // table graphs go with them.
        let metadata = MCPMetadataService(store: store)
        let memory = StoreMemoryManager(store: store, onPressure: { [metadata] in metadata.dropCachedGraphs() })
        return Opened(store: store, path: path, metadata: metadata, memory: memory)
    }
}
