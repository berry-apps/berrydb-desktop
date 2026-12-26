import BerryMCP
import BerryMCPServer
import Darwin
import Foundation
import Security
import Testing

@testable import BerryMCPRelay

@Suite("MCP relay server", .serialized)
struct MCPRelayServerTests {
    static let okLine = #"{"relay":1,"ok":true}"#

    /// Starts a relay at `socket` serving sessions over `store`.
    static func start(
        _ store: RelayTestStore, at socket: URL, peerRequirement: String? = nil,
        limits: MCPRelayServer.Limits = .init()
    ) throws -> MCPRelayServer {
        let metadata = MCPMetadataService(store: store.store)
        return try MCPRelayServer.start(socketURL: socket, peerRequirement: peerRequirement, peerTeamIdentifier: nil, limits: limits) { handshake in
            MCPRelaySessionComposition.session(
                store: store.store, storePath: store.path, metadata: metadata, handshake: handshake,
                version: "test", onRequest: {}, diagnostics: { _ in }, sessionDiagnostics: { _ in },
                accessKeys: store.accessKeys, auditKeys: store.auditKeys
            )
        }
    }

    @Test func relayAnswersInitializeAndToolsList() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)

        try client.send(RelayClient.initialize(id: 1))
        let initialize = await client.response(id: 1)
        let serverInfo = (initialize?["result"] as? [String: Any])?["serverInfo"] as? [String: Any]
        #expect(serverInfo?["name"] as? String == "berrydb-mcp")
        #expect(serverInfo?["version"] as? String == "test")

        try client.send(RelayClient.initialized)
        try client.send(RelayClient.toolsList(id: 2))
        let names = RelayClient.toolNames(await client.response(id: 2))
        // The project rooted at the handshake's working directory is
        // selected, so the catalog lists more than the status tool.
        #expect(names.contains("berrydb_status"))
        #expect(names.contains("berrydb_list_connections"))
    }

    @Test func messagesSentWithTheHandshakeAreNotLost() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        let handshake = try JSONSerialization.data(withJSONObject: [
            "relay": 1, "cwd": store.projectRoot, "project": NSNull(), "helperVersion": "test",
        ])
        let initialize = try JSONSerialization.data(withJSONObject: RelayClient.initialize(id: 1))
        try client.write(
            String(decoding: handshake, as: UTF8.self) + "\n" + String(decoding: initialize, as: UTF8.self) + "\n"
        )
        #expect(await client.line() == Self.okLine)
        #expect(await client.response(id: 1)?["result"] != nil)
    }

    @Test func silentClientDoesNotHoldOthers() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        // Connected, half a handshake, then silence.
        let silent = try RelayClient(path: folder.socket.path)
        try silent.write(#"{"relay":1,"#)
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
        try client.send(RelayClient.initialize(id: 1))
        #expect(await client.response(id: 1)?["result"] != nil)
        _ = silent
    }

    @Test func rootsListReachesTheClient() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        // No project is rooted at `/`, so only the client's roots can select one.
        try client.handshake(cwd: "/")
        #expect(await client.line() == Self.okLine)
        try client.send(RelayClient.initialize(id: 1, roots: true))
        _ = await client.response(id: 1)
        try client.send(RelayClient.initialized)
        try client.send(RelayClient.toolsList(id: 2))

        let request = await client.message()
        #expect(request?["method"] as? String == "roots/list")
        let requestID = try #require(request?["id"])
        try client.send([
            "jsonrpc": "2.0", "id": requestID,
            "result": ["roots": [["uri": URL(fileURLWithPath: store.projectRoot).absoluteString]]],
        ])
        #expect(RelayClient.toolNames(await client.response(id: 2)).contains("berrydb_list_connections"))
    }

    @Test(arguments: [
        ("not json", "malformed handshake"),
        (#"{"relay":2,"cwd":"/","project":null,"helperVersion":"1"}"#, "unsupported relay version 2"),
        (#"{"relay":2}"#, "unsupported relay version 2"),
        (#"{"relay":1}"#, "malformed handshake"),
        (#"{"relay":1,"cwd":"/a\u0000b","project":null,"helperVersion":"1"}"#, "cwd is not a valid path"),
        (#"{"relay":1,"cwd":"/"# + String(repeating: "d", count: 1100) + #"","project":null,"helperVersion":"1"}"#, "cwd is not a valid path"),
        (#"{"relay":true,"cwd":"/","project":null,"helperVersion":"1"}"#, "malformed handshake"),
        (#"{"relay":1,"cwd":"work","project":null,"helperVersion":"1"}"#, "cwd must be an absolute path"),
        (#"{"relay":1,"cwd":"/","project":"","helperVersion":"1"}"#, "project must be a project UUID or name"),
    ])
    func badHandshakeIsRefused(line: String, error: String) async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        try client.write(line + "\n")
        #expect(await client.line() == #"{"relay":1,"ok":false,"error":"\#(error)"}"#)
        #expect(await client.line() == nil)
    }

    @Test func handshakeLongerThanTheLimitIsRefused() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        // No newline within the limit: the relay stops reading and refuses.
        try? client.write(String(repeating: " ", count: 64 * 1024 + 1))
        #expect(await client.line() == #"{"relay":1,"ok":false,"error":"handshake line too long"}"#)
    }

    @Test func peerFailingTheRequirementIsDropped() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket, peerRequirement: #"identifier "nope""#)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        try? client.handshake(cwd: store.projectRoot)
        // Closed without a reply line.
        #expect(await client.line() == nil)
    }

    @Test func peerMeetingTheRequirementIsServed() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        // The test process connects to itself, so its own designated
        // requirement is one the peer meets.
        var me: SecCode?
        #expect(SecCodeCopySelf([], &me) == errSecSuccess)
        var staticMe: SecStaticCode?
        #expect(SecCodeCopyStaticCode(try #require(me), [], &staticMe) == errSecSuccess)
        var requirement: SecRequirement?
        #expect(SecCodeCopyDesignatedRequirement(try #require(staticMe), [], &requirement) == errSecSuccess)
        var text: CFString?
        #expect(SecRequirementCopyString(try #require(requirement), [], &text) == errSecSuccess)

        let relay = try Self.start(store, at: folder.socket, peerRequirement: try #require(text) as String)
        defer { stopSoon(relay) }
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
    }

    @Test func peerOfAnotherTeamIsDropped() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let metadata = MCPMetadataService(store: store.store)
        // The requirement is the process's own, so only the team differs.
        var me: SecCode?
        var staticMe: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        #expect(SecCodeCopySelf([], &me) == errSecSuccess)
        #expect(SecCodeCopyStaticCode(try #require(me), [], &staticMe) == errSecSuccess)
        #expect(SecCodeCopyDesignatedRequirement(try #require(staticMe), [], &requirement) == errSecSuccess)
        #expect(SecRequirementCopyString(try #require(requirement), [], &text) == errSecSuccess)
        let relay = try MCPRelayServer.start(
            socketURL: folder.socket, peerRequirement: try #require(text) as String,
            peerTeamIdentifier: "NOTOURTEAM0"
        ) { handshake in
            MCPRelaySessionComposition.session(
                store: store.store, storePath: store.path, metadata: metadata, handshake: handshake,
                version: "test", onRequest: {}, diagnostics: { _ in }, sessionDiagnostics: { _ in },
                accessKeys: store.accessKeys, auditKeys: store.auditKeys
            )
        }
        defer { stopSoon(relay) }
        let client = try RelayClient(path: folder.socket.path)
        try? client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == nil)
    }

    @Test func invalidPeerRequirementIsReported() throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        #expect(throws: MCPRelayError.invalidPeerRequirement) {
            _ = try Self.start(store, at: folder.socket, peerRequirement: "this is not a requirement (")
        }
    }

    @Test func secondListenerLeavesALiveSocketAlone() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let first = try Self.start(store, at: folder.socket)
        defer { stopSoon(first) }

        #expect(throws: MCPRelayError.alreadyListening) {
            _ = try Self.start(store, at: folder.socket)
        }
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
    }

    @Test func staleSocketFileIsReplaced() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        try leaveStaleSocket(at: folder.socket)
        #expect(FileManager.default.fileExists(atPath: folder.socket.path))

        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.socket.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
    }

    @Test func socketPathTooLongIsReported() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let prefix = folder.url.path + "/"
        let longest = URL(fileURLWithPath: prefix + String(repeating: "s", count: 103 - prefix.utf8.count))
        let tooLong = URL(fileURLWithPath: prefix + String(repeating: "s", count: 104 - prefix.utf8.count))
        #expect(longest.path.utf8.count == 103)

        #expect(throws: MCPRelayError.socketPathTooLong(bytes: 104, limit: 103)) {
            _ = try Self.start(store, at: tooLong)
        }
        #expect(!FileManager.default.fileExists(atPath: tooLong.path))
        let relay = try Self.start(store, at: longest)
        await relay.stop()
    }

    @Test func codexInitializeIsSanitizedOverTheSocket() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
        // The object-valued entry Codex 0.154.0 sends does not decode in the
        // pinned SDK unless the transport drops it.
        try client.send(RelayClient.initialize(id: 1, experimental: ["codex/auth-change": [:]]))
        let initialize = await client.response(id: 1)
        #expect((initialize?["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
    }

    @Test func stopEndsSessionsAndRemovesTheSocket() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
        await relay.stop()
        #expect(await client.line() == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.socket.path))
    }

    @Test func stopLeavesASocketThatAnotherServerCreated() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        // Another process replaced the file after this server bound it.
        unlink(folder.socket.path)
        try leaveStaleSocket(at: folder.socket)

        await relay.stop()
        #expect(FileManager.default.fileExists(atPath: folder.socket.path))
    }

    @Test func dependenciesFailureIsAnswered() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        struct Unavailable: Error {}
        let relay = try MCPRelayServer.start(socketURL: folder.socket, peerRequirement: nil, peerTeamIdentifier: nil) { _ -> MCPRelaySession in
            throw Unavailable()
        }
        defer { stopSoon(relay) }

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: "/")
        #expect(await client.line() == #"{"relay":1,"ok":false,"error":"the session could not start"}"#)
        #expect(await client.line() == nil)
    }

    @Test func sessionEndRunsOnEndWhileARequestIsStillInFlight() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let gate = DispatchSemaphore(value: 0)
        let blocked = Flag()
        let ended = Flag()
        let metadata = MCPMetadataService(store: store.store)
        let relay = try MCPRelayServer.start(socketURL: folder.socket, peerRequirement: nil, peerTeamIdentifier: nil) { handshake in
            // A request that stays in flight: reading the projects blocks
            // until the test opens the gate.
            let resolver = MCPProjectContextResolver(
                loadProjects: {
                    blocked.set()
                    gate.wait()
                    return []
                },
                verify: { _ in nil }
            )
            let dependencies = BerryMCPServerFactory.Dependencies(
                resolver: resolver, metadata: metadata, explicitProject: nil,
                workingDirectory: handshake.cwd, version: "test", diagnostics: { _ in }
            )
            return MCPRelaySession(dependencies: dependencies, onEnd: { ended.set() })
        }
        defer { stopSoon(relay) }

        var client: RelayClient? = try RelayClient(path: folder.socket.path)
        try client?.handshake(cwd: store.projectRoot)
        #expect(await client?.line() == Self.okLine)
        try client?.send(RelayClient.initialize(id: 1))
        _ = await client?.response(id: 1)
        try client?.send(RelayClient.toolsList(id: 2))
        #expect(await eventually { blocked.isSet })
        client = nil

        #expect(await eventually { ended.isSet })
        gate.signal()
    }

    @Test func stopReturnsAfterEverySessionEnded() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let ended = Flag()
        let metadata = MCPMetadataService(store: store.store)
        let relay = try MCPRelayServer.start(socketURL: folder.socket, peerRequirement: nil, peerTeamIdentifier: nil) { handshake in
            let session = MCPRelaySessionComposition.session(
                store: store.store, storePath: store.path, metadata: metadata, handshake: handshake,
                version: "test", onRequest: {}, diagnostics: { _ in }, sessionDiagnostics: { _ in },
                accessKeys: store.accessKeys, auditKeys: store.auditKeys
            )
            return MCPRelaySession(dependencies: session.dependencies, onEnd: {
                await session.onEnd()
                try? await Task.sleep(for: .milliseconds(200))
                ended.set()
            })
        }

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
        await relay.stop()
        #expect(ended.isSet)
    }

    @Test func connectionsBeyondTheLimitsAreClosed() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket, limits: .init(handshakes: 1, sessions: 2))
        defer { stopSoon(relay) }

        // One connection is in its handshake, so the next is closed at once.
        let first = try RelayClient(path: folder.socket.path)
        try first.write(#"{"relay":1,"#)
        try await Task.sleep(for: .milliseconds(100))
        let refusedDuringHandshake = try RelayClient(path: folder.socket.path)
        #expect(await refusedDuringHandshake.line() == nil)

        try first.write(#""cwd":"/","project":null,"helperVersion":"1"}"# + "\n")
        #expect(await first.line() == Self.okLine)
        let second = try RelayClient(path: folder.socket.path)
        try second.handshake(cwd: "/")
        #expect(await second.line() == Self.okLine)
        // Two sessions are open, the limit.
        let third = try RelayClient(path: folder.socket.path)
        #expect(await third.line() == nil)
    }

    /// A host can send its handshake and close before the relay accepts
    /// the connection. A reply written to that socket raises SIGPIPE unless
    /// the socket has SO_NOSIGPIPE, and setsockopt(2) refuses that option
    /// with EINVAL once the peer is gone. In a burst of such hosts most
    /// are accepted after they closed. Each must be dropped without a
    /// reply, and the relay must keep serving.
    @Test func hostsThatCloseBeforeTheirConnectionIsAcceptedAreDropped() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { stopSoon(relay) }

        for _ in 0..<64 {
            // A malformed line is answered with a refusal; the client
            // closes as it goes out of scope. A host beyond the handshake
            // limit is closed at once, so its write may fail.
            let client = try RelayClient(path: folder.socket.path)
            try? client.write("not json\n")
        }
        // Refusals still in their handshake can hold every handshake slot
        // for a moment, and a host beyond the limit is closed unanswered.
        var served = false
        for _ in 0..<1_500 where !served {
            let client = try RelayClient(path: folder.socket.path)
            try? client.handshake(cwd: "/")
            served = await client.line() == Self.okLine
            if !served { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(served)
    }

    @Test func lockHeldByAnotherServerIsReported() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let lock = open(folder.socket.path + ".lock", O_RDWR | O_CREAT, 0o600)
        defer { close(lock) }
        #expect(flock(lock, LOCK_EX | LOCK_NB) == 0)
        try leaveStaleSocket(at: folder.socket)

        #expect(throws: MCPRelayError.alreadyListening) {
            _ = try Self.start(store, at: folder.socket)
        }
        // The lock holder's file, stale or not, is not touched.
        #expect(FileManager.default.fileExists(atPath: folder.socket.path))
    }

    @Test func liveListenerWithoutTheLockIsLeftAlone() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let listener = try listenWithoutLock(at: folder.socket)
        defer { close(listener) }

        #expect(throws: MCPRelayError.alreadyListening) {
            _ = try Self.start(store, at: folder.socket)
        }
        #expect(FileManager.default.fileExists(atPath: folder.socket.path))
    }
}
