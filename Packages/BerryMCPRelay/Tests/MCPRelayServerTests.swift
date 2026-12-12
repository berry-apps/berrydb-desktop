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
        _ store: RelayTestStore, at socket: URL, peerRequirement: String? = nil
    ) throws -> MCPRelayServer {
        let metadata = MCPMetadataService(store: store.store)
        return try MCPRelayServer.start(socketURL: socket, peerRequirement: peerRequirement) { handshake in
            MCPRelaySessionComposition.dependencies(
                store: store.store, storePath: store.path, metadata: metadata,
                explicitProject: handshake.project, workingDirectory: handshake.cwd, version: "test",
                onRequest: {}, diagnostics: { _ in }, sessionDiagnostics: { _ in },
                accessKeys: store.accessKeys, auditKeys: store.auditKeys
            ).0
        }
    }

    @Test func relayAnswersInitializeAndToolsList() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { relay.stop() }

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
        defer { relay.stop() }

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
        defer { relay.stop() }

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
        defer { relay.stop() }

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
        (#"{"relay":2,"cwd":"/","project":null,"helperVersion":"1"}"#, "unsupported relay version"),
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
        defer { relay.stop() }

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
        defer { relay.stop() }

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
        defer { relay.stop() }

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
        defer { relay.stop() }
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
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
        defer { first.stop() }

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
        defer { relay.stop() }
        let attributes = try FileManager.default.attributesOfItem(atPath: folder.socket.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: store.projectRoot)
        #expect(await client.line() == Self.okLine)
    }

    @Test func socketPathTooLongIsReported() throws {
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
        relay.stop()
    }

    @Test func codexInitializeIsSanitizedOverTheSocket() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        defer { relay.stop() }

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
        relay.stop()
        #expect(await client.line() == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.socket.path))
    }

    @Test func stopLeavesASocketThatAnotherServerCreated() throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        let store = try RelayTestStore()
        defer { store.remove() }
        let relay = try Self.start(store, at: folder.socket)
        // Another process replaced the file after this server bound it.
        unlink(folder.socket.path)
        try leaveStaleSocket(at: folder.socket)

        relay.stop()
        #expect(FileManager.default.fileExists(atPath: folder.socket.path))
    }

    @Test func dependenciesFailureIsAnswered() async throws {
        let folder = try ShortFolder()
        defer { folder.remove() }
        struct Unavailable: Error {}
        let relay = try MCPRelayServer.start(socketURL: folder.socket, peerRequirement: nil) { _ in
            throw Unavailable()
        }
        defer { relay.stop() }

        let client = try RelayClient(path: folder.socket.path)
        try client.handshake(cwd: "/")
        #expect(await client.line() == #"{"relay":1,"ok":false,"error":"the session could not start"}"#)
        #expect(await client.line() == nil)
    }
}
