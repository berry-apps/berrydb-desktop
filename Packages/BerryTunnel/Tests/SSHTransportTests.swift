import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing

@testable import BerryTunnel

/// A transport that reaches its target the way an engine running another
/// program would: by connecting a socket to a local endpoint. Here the
/// endpoint is a test server on 127.0.0.1, so the tunnel's listeners, glue
/// and close order run without an SSH server.
private final class LocalEndpointTransport: SSHTransport, @unchecked Sendable {
    let endpointPort: Int
    let failsToOpen: Bool
    private let state = NIOLockedValueBox((closes: 0, connected: true, targets: [String]()))

    init(endpointPort: Int, failsToOpen: Bool = false) {
        self.endpointPort = endpointPort
        self.failsToOpen = failsToOpen
    }

    var closeCount: Int { state.withLockedValue { $0.closes } }
    var targets: [String] { state.withLockedValue { $0.targets } }
    var isConnected: Bool { state.withLockedValue { $0.connected } }

    func openChannel(
        targetHost: String, targetPort: Int,
        initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {
        state.withLockedValue { $0.targets.append("\(targetHost):\(targetPort)") }
        if failsToOpen { throw DriverError.connectionFailed("test transport refuses to open") }
        _ = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer(initializer)
            .connect(host: "127.0.0.1", port: endpointPort).get()
    }

    func close() async {
        state.withLockedValue {
            $0.closes += 1
            $0.connected = false
        }
    }
}

private struct FakeEngine: SSHTransportEngine {
    let transport: LocalEndpointTransport?
    var error: (any Error)?
    let hops = NIOLockedValueBox([String]())

    func connect(to hop: SSHHop) async throws -> any SSHTransport {
        hops.withLockedValue { $0.append("\(hop.username)@\(hop.host):\(hop.port)") }
        if let error { throw error }
        return transport!
    }
}

/// Echoes every byte back, or writes a greeting as soon as a client
/// connects and then echoes.
private final class TargetHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let greeting: String?

    init(greeting: String?) { self.greeting = greeting }

    func channelActive(context: ChannelHandlerContext) {
        if let greeting {
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(string: greeting)), promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

private func startTarget(greeting: String? = nil) async throws -> Channel {
    try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .childChannelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(TargetHandler(greeting: greeting))
            }
        }
        .bind(host: "127.0.0.1", port: 0).get()
}

/// Collects what a client receives and completes once `expected` bytes have
/// arrived, or with what there is when the connection closes.
private final class Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let expected: Int
    let done: EventLoopPromise<String>
    private var received = ""
    private var finished = false

    init(expected: Int, done: EventLoopPromise<String>) {
        self.expected = expected
        self.done = done
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readString(length: buffer.readableBytes) ?? ""
        if received.utf8.count >= expected { finish() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        done.succeed(received)
    }
}

/// Connects to `address`, sends `message` and returns what came back once
/// `expected` bytes have arrived or the connection closed.
private func exchange(with address: SocketAddress, send message: String, expected: Int) async throws -> String {
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    let done = loop.makePromise(of: String.self)
    let client = try await ClientBootstrap(group: loop)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(Collector(expected: expected, done: done))
            }
        }
        .connect(to: address).get()
    if !message.isEmpty {
        // The tunnel may already have closed a connection it cannot forward.
        try? await client.writeAndFlush(client.allocator.buffer(string: message)).get()
    }
    let received = try await done.futureResult.get()
    try? await client.close()
    return received
}

private func hop() -> SSHHop {
    SSHHop(host: "bastion.example", port: 2222, username: "deploy",
           credential: .password("test-only-password"), knownHosts: makeIsolatedKnownHosts())
}

@Suite("SSH transport seam", .timeLimit(.minutes(1)))
struct SSHTransportTests {
    @Test func forwardsThroughThePortAndTheSocket() async throws {
        let target = try await startTarget()
        let transport = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let engine = FakeEngine(transport: transport)
        let tunnel = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)

        let viaPort = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "ping", expected: 4)
        let viaSocket = try await exchange(
            with: try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath), send: "pong", expected: 4)
        #expect(viaPort == "ping")
        #expect(viaSocket == "pong")
        #expect(engine.hops.withLockedValue { $0 } == ["deploy@bastion.example:2222"])
        #expect(transport.targets == ["db.internal:5432", "db.internal:5432"])

        await tunnel.close()
        try await target.close()
    }

    /// The tunnel's glue is on the channel before the transport connects
    /// it, so bytes a target sends unprompted reach the local client.
    @Test func passesOnWhatATargetSaysFirst() async throws {
        let target = try await startTarget(greeting: "220 ready\r\n")
        let transport = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "mail.internal", targetPort: 25, engine: FakeEngine(transport: transport))

        let greeting = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "", expected: 11)
        #expect(greeting == "220 ready\r\n")

        await tunnel.close()
        try await target.close()
    }

    @Test func closesTheLocalConnectionWhenTheTransportCannotOpenAChannel() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9, failsToOpen: true)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))

        let received = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "ping", expected: 1)
        #expect(received.isEmpty)
        #expect(transport.targets == ["db.internal:5432"])

        await tunnel.close()
    }

    @Test func aConnectErrorReachesTheCallerUnchanged() async throws {
        var engine = FakeEngine(transport: nil)
        engine.error = DriverError.sshHostKeyChanged(
            host: "bastion.example", port: 2222, stored: "SHA256:stored", presented: "SHA256:presented")
        do {
            _ = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
            Issue.record("expected the connect error")
        } catch let DriverError.sshHostKeyChanged(host, port, stored, presented) {
            #expect(host == "bastion.example" && port == 2222)
            #expect(stored == "SHA256:stored" && presented == "SHA256:presented")
        }
    }

    @Test func closeClosesTheTransportOnceAndRemovesTheSocket() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        #expect(FileManager.default.fileExists(atPath: tunnel.localSocketPath))
        #expect(tunnel.transport.isConnected)

        await tunnel.close()
        #expect(transport.closeCount == 1)
        #expect(!tunnel.transport.isConnected)
        #expect(!FileManager.default.fileExists(atPath: tunnel.localSocketPath))
        #expect(!FileManager.default.fileExists(atPath: (tunnel.localSocketPath as NSString).deletingLastPathComponent))
    }

    @Test func theConfigurationBecomesTheHop() async throws {
        let ssh = SSHConfig(host: "bastion.example", port: 2222, username: "deploy", password: "test-only-password")
        let store = makeIsolatedKnownHosts()
        let built = try await SSHTunnel.hop(for: ssh, knownHosts: store)
        #expect(built.host == "bastion.example" && built.port == 2222 && built.username == "deploy")
        guard case .password(let password) = built.credential else {
            Issue.record("expected password auth")
            return
        }
        #expect(password == "test-only-password")
    }

    @Test func everyHopRunsOnTheCitadelEngine() {
        #expect(SSHTransportPolicy.engine(for: hop()) is CitadelTransportEngine)
    }
}

@Suite("Citadel transport errors")
struct CitadelTransportErrorTests {
    private struct HandshakeFailed: Error, CustomStringConvertible {
        var description: String { "handshake failed" }
    }

    @Test func aDriverErrorPassesThrough() {
        let mapped = CitadelTransportEngine.connectError(
            DriverError.cancelled, host: "bastion.example", port: 22, hostKeyMismatch: nil)
        guard case DriverError.cancelled = mapped else {
            Issue.record("got \(mapped)")
            return
        }
    }

    /// The handshake fails with a generic error when the validator refuses
    /// the key, so the mismatch the validator recorded decides the error.
    @Test func aRecordedHostKeyMismatchBecomesHostKeyChanged() {
        let mapped = CitadelTransportEngine.connectError(
            HandshakeFailed(), host: "bastion.example", port: 22,
            hostKeyMismatch: (stored: "SHA256:stored", presented: "SHA256:presented"))
        guard case let DriverError.sshHostKeyChanged(host, port, stored, presented) = mapped else {
            Issue.record("got \(mapped)")
            return
        }
        #expect(host == "bastion.example" && port == 22)
        #expect(stored == "SHA256:stored" && presented == "SHA256:presented")
    }

    @Test func anyOtherErrorIsAConnectionFailureCarryingItsText() {
        let mapped = CitadelTransportEngine.connectError(
            HandshakeFailed(), host: "bastion.example", port: 22, hostKeyMismatch: nil)
        guard case let DriverError.connectionFailed(detail) = mapped else {
            Issue.record("got \(mapped)")
            return
        }
        #expect(detail == "SSH: handshake failed")
    }
}
