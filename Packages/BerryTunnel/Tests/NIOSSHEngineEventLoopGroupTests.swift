import BerryDriverKit
import BerryDriverTestKit
import NIOCore
import NIOPosix
import Testing

@testable import BerryTunnel

/// The in-process engine runs its connections on the event loop group it
/// is given, so a caller can keep them off the loops other work shares.
@Suite("SwiftNIO SSH engine event loop group")
struct NIOSSHEngineEventLoopGroupTests {
    /// Shutting the given group down ends the connection; a connection on
    /// the shared singleton group would stay up.
    @Test func theConnectionRunsOnTheGroupItIsGiven() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let hop = SSHHop(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username,
            credential: .password(LoopbackSSHServer.password), knownHosts: makeIsolatedKnownHosts())
        let transport = try await AgreeingEngine(NIOSSHEngine(eventLoopGroup: group)).connect(
            to: hop, forwardingTo: SSHForwardTarget(host: "db.internal", port: 5432))
        #expect(transport.isConnected)

        try await group.shutdownGracefully()
        #expect(!transport.isConnected)
    }
}
