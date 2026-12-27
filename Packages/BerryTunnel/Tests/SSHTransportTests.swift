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
    private let state = NIOLockedValueBox((closes: 0, connected: true, opens: 0, end: SSHTunnelEnd.connectionClosed))
    private let disconnect = DisconnectSignal()

    init(endpointPort: Int, failsToOpen: Bool = false) {
        self.endpointPort = endpointPort
        self.failsToOpen = failsToOpen
    }

    var closeCount: Int { state.withLockedValue { $0.closes } }
    var openCount: Int { state.withLockedValue { $0.opens } }
    var isConnected: Bool { state.withLockedValue { $0.connected } }
    var endReason: SSHTunnelEnd { state.withLockedValue { $0.end } }

    var onlyTarget: SSHForwardTarget? { nil }
    func probe() {}

    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws {
        state.withLockedValue { $0.opens += 1 }
        if failsToOpen { throw DriverError.connectionFailed("test transport refuses to open") }
        _ = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer(initializer)
            .connect(host: "127.0.0.1", port: endpointPort).get()
    }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        disconnect.observe(handler)
    }

    /// The server or the network ends the connection, for `reason`.
    func drop(_ reason: SSHTunnelEnd = .connectionClosed) {
        state.withLockedValue {
            $0.connected = false
            $0.end = reason
        }
        disconnect.fire()
    }

    func close() async {
        state.withLockedValue {
            $0.closes += 1
            $0.connected = false
        }
        disconnect.fire()
    }
}

private struct FakeEngine: SSHTransportEngine {
    /// Each connect takes the first transport left; the last one is kept
    /// for every connect after it.
    let transports: NIOLockedValueBox<[LocalEndpointTransport]>
    var error: (any Error)?
    let connects = NIOLockedValueBox([String]())
    let keepAlives = NIOLockedValueBox([SSHKeepAlive?]())

    init(transport: LocalEndpointTransport?) {
        transports = NIOLockedValueBox(transport.map { [$0] } ?? [])
    }

    init(transports: [LocalEndpointTransport]) {
        self.transports = NIOLockedValueBox(transports)
    }

    /// Records the route as `user@host:port > … -> target`, jump hosts
    /// first.
    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        let route = (jumps + [hop]).map { "\($0.username)@\($0.host):\($0.port)" }.joined(separator: " > ")
        connects.withLockedValue { $0.append("\(route) -> \(target.host):\(target.port)") }
        keepAlives.withLockedValue { $0 += (jumps + [hop]).map(\.keepAlive) }
        if let error { throw error }
        return transports.withLockedValue { $0.count > 1 ? $0.removeFirst() : $0[0] }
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
    let lifetime: ConnectionLifetime?
    private var received = ""
    private var finished = false

    init(expected: Int, done: EventLoopPromise<String>, lifetime: ConnectionLifetime?) {
        self.expected = expected
        self.done = done
        self.lifetime = lifetime
    }

    func channelActive(context: ChannelHandlerContext) {
        lifetime?.connected()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readString(length: buffer.readableBytes) ?? ""
        if received.utf8.count >= expected { finish() }
    }

    func channelInactive(context: ChannelHandlerContext) {
        lifetime?.closed()
        finish()
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        done.succeed(received)
    }
}

/// How long a client connection stayed up, from its connect to its close,
/// as its event loop saw them. Neither end waits for Swift's cooperative
/// pool, so the span holds on a test process whose pool is starved, where
/// a time taken around `await`s is mostly the wait for a pool thread.
private final class ConnectionLifetime: Sendable {
    private let times = NIOLockedValueBox<(connected: NIODeadline?, closed: NIODeadline?)>((nil, nil))

    fileprivate func connected() { times.withLockedValue { $0.connected = .now() } }
    fileprivate func closed() { times.withLockedValue { $0.closed = .now() } }

    /// Nil until the connection has both connected and closed.
    var span: TimeAmount? {
        times.withLockedValue { times in
            guard let connected = times.connected, let closed = times.closed else { return nil }
            return closed - connected
        }
    }
}

/// Connects to `address`, sends `message` and returns what came back once
/// `expected` bytes have arrived or the connection closed. `lifetime`, when
/// given, records when the connection came up and when it closed.
private func exchange(
    with address: SocketAddress, send message: String, expected: Int, lifetime: ConnectionLifetime? = nil
) async throws -> String {
    let loop = MultiThreadedEventLoopGroup.singleton.next()
    let done = loop.makePromise(of: String.self)
    let connecting = ClientBootstrap(group: loop)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(
                    Collector(expected: expected, done: done, lifetime: lifetime))
            }
        }
        .connect(to: address)
    // A promise that is never completed ends the test process.
    connecting.whenFailure { done.fail($0) }
    let client = try await connecting.get()
    if !message.isEmpty {
        // The tunnel may already have closed a connection it cannot forward.
        try? await client.writeAndFlush(client.allocator.buffer(string: message)).get()
    }
    let received = try await done.futureResult.get()
    try? await client.close()
    return received
}

/// A target that sends `reply`, then shuts down only its output, the way
/// mongod ends a connection it will not serve while still reading. Completes
/// `done` with what it read once its own input ends.
private final class HalfClosingTarget: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    let reply: String
    let done: EventLoopPromise<String>
    private var received = ""
    private var finished = false

    init(reply: String, done: EventLoopPromise<String>) {
        self.reply = reply
        self.done = done
    }

    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(channel.allocator.buffer(string: reply))).whenComplete { _ in
            channel.close(mode: .output, promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readString(length: buffer.readableBytes) ?? ""
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event { finish() }
        context.fireUserInboundEventTriggered(event)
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

/// Completes `endOfInput` with what the client read once its input ends,
/// whether as a half-closure or a full close; `fullyClosed` says which.
private final class EndOfInputCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    let endOfInput: EventLoopPromise<(received: String, fullyClosed: Bool)>
    private var received = ""
    private var finished = false

    init(endOfInput: EventLoopPromise<(received: String, fullyClosed: Bool)>) {
        self.endOfInput = endOfInput
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readString(length: buffer.readableBytes) ?? ""
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event { finish(fullyClosed: false) }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(fullyClosed: true)
    }

    private func finish(fullyClosed: Bool) {
        guard !finished else { return }
        finished = true
        endOfInput.succeed((received, fullyClosed))
    }
}

private func hop(
    keepAlive: SSHKeepAlive? = nil, credential: SSHCredential = .password("test-only-password"),
    host: String = "bastion.example", username: String = "deploy"
) -> SSHHop {
    SSHHop(host: host, port: 2222, username: username,
           credential: credential, knownHosts: makeIsolatedKnownHosts(),
           keepAlive: keepAlive)
}

/// The unencrypted key fixture of `type`, decoded.
private func fixtureKey(_ type: String) throws -> SSHCredential {
    guard case .decoded(let key) = try SSHPrivateKey.prepare(
        fileContents: try OpenSSHKeyFixtures.unencrypted(type), passphrase: nil)
    else { throw SSHKeyError.malformed }
    return .privateKey(key)
}

private final class DisconnectCounter: Sendable {
    private let box = NIOLockedValueBox(0)
    var value: Int { box.withLockedValue { $0 } }
    func increment() { box.withLockedValue { $0 += 1 } }
}

/// The time limit only catches a hang. On a 3-vCPU CI runner, with the
/// whole suite in one process, a test here has waited about 48 s for
/// threads of the cooperative pool before doing any work of its own.
@Suite("SSH transport seam", .timeLimit(.minutes(5)))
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
        #expect(engine.connects.withLockedValue { $0 } == ["deploy@bastion.example:2222 -> db.internal:5432"])
        #expect(transport.openCount == 2)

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

    /// A target that answers and then shuts down only its output still
    /// reads what the client sends after that. The client sees the reply
    /// and then the end of input, not a closed connection, and what it
    /// writes next still reaches the target.
    @Test func passesOnTheTargetsEndOfInputAndKeepsForwardingTheOtherWay() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let targetDone = loop.makePromise(of: String.self)
        let target = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(HalfClosingTarget(reply: "bye", done: targetDone))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let transport = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 27017, engine: FakeEngine(transport: transport))

        let endOfInput = loop.makePromise(of: (received: String, fullyClosed: Bool).self)
        let client = try await ClientBootstrap(group: loop)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(EndOfInputCollector(endOfInput: endOfInput))
                }
            }
            .connect(host: "127.0.0.1", port: tunnel.localPort).get()

        let (reply, fullyClosed) = try await endOfInput.futureResult.get()
        #expect(reply == "bye")
        #expect(!fullyClosed)
        try? await client.writeAndFlush(client.allocator.buffer(string: "ack")).get()
        try? await client.close(mode: .output).get()
        #expect(try await targetDone.futureResult.get() == "ack")

        try? await client.close()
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
        #expect(transport.openCount == 1)

        // The driver only saw the end of its connection.
        let shown = await tunnel.close(after: DriverError.connectionLost("closed"))
        #expect(shown.localizedDescription.contains("test transport refuses to open"))
    }

    /// Every other error is the driver's own, and a person who cancels is not
    /// told of a refused channel.
    @Test func onlyARefusedChannelReplacesTheErrorOfTheDriver() async throws {
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432,
            engine: FakeEngine(transport: LocalEndpointTransport(endpointPort: 9)))
        let wrongPassword = DriverError.connectionFailed("the password is wrong")
        let shown = await tunnel.close(after: wrongPassword)
        #expect(shown.localizedDescription == wrongPassword.localizedDescription)

        let refused = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432,
            engine: FakeEngine(transport: LocalEndpointTransport(endpointPort: 9, failsToOpen: true)))
        _ = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: refused.localPort), send: "ping", expected: 1)
        #expect(await refused.close(after: CancellationError()) is CancellationError)
    }

    /// The forwarded side's glue holds the local side's reads until its
    /// channel is active. A channel that fails after the glue is added, here
    /// a socket whose connect is refused, never becomes active, so the local
    /// connection is closed instead of being left holding its reads.
    @Test func closesTheLocalConnectionWhenTheForwardedSocketCannotConnect() async throws {
        let closedServer = try await startTarget()
        let refusedPort = closedServer.localAddress!.port!
        try await closedServer.close()
        let transport = LocalEndpointTransport(endpointPort: refusedPort)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))

        let received = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "ping", expected: 1)
        #expect(received.isEmpty)
        #expect(transport.openCount == 1)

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

        let disconnects = DisconnectCounter()
        tunnel.transport.onDisconnect { disconnects.increment() }

        await tunnel.close()
        #expect(transport.closeCount == 1)
        #expect(!tunnel.transport.isConnected)
        #expect(disconnects.value == 1)
        #expect(!FileManager.default.fileExists(atPath: tunnel.localSocketPath))
        #expect(!FileManager.default.fileExists(atPath: tunnel.socketDirectory))
    }

    @Test func theConfigurationBecomesTheHop() async throws {
        let ssh = SSHConfig(host: "bastion.example", port: 2222, username: "deploy", password: "test-only-password", acceptsNewHostKeys: true)
        let store = makeIsolatedKnownHosts()
        let built = try await SSHTunnel.hop(for: ssh, knownHosts: store)
        #expect(built.host == "bastion.example" && built.port == 2222 && built.username == "deploy")
        guard case .password(let password) = built.credential else {
            Issue.record("expected password auth")
            return
        }
        #expect(password == "test-only-password")
        #expect(built.keepAlive == SSHKeepAlive(interval: .seconds(15), maxMissed: 3))
    }

    @Test func theHopsKeepAliveSettingReachesTheEngine() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let engine = FakeEngine(transport: transport)
        let keepAlive = SSHKeepAlive(interval: .seconds(15), maxMissed: 3)
        let tunnel = try await SSHTunnel.open(
            hop: hop(keepAlive: keepAlive), targetHost: "db.internal", targetPort: 5432, engine: engine)
        #expect(engine.keepAlives.withLockedValue { $0 } == [keepAlive])
        await tunnel.close()
    }

    /// A connection the server ends tells every observer once, including
    /// one that starts watching after the end, and reports itself down.
    @Test func aDroppedTransportSignalsOnceAndReportsItselfDown() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        let early = DisconnectCounter()
        tunnel.transport.onDisconnect { early.increment() }
        #expect(early.value == 0)

        transport.drop()
        #expect(!tunnel.transport.isConnected)
        #expect(early.value == 1)

        let late = DisconnectCounter()
        tunnel.transport.onDisconnect { late.increment() }
        #expect(late.value == 1)

        await tunnel.close()
        #expect(early.value == 1)
        #expect(late.value == 1)
    }

    /// While the SSH connection is down, a local connection is closed at
    /// once, through the port and the socket, without asking for a channel.
    @Test func whileTheConnectionIsDownLocalConnectionsAreClosed() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        transport.drop(.keepAliveUnanswered)
        #expect(!tunnel.isConnected)
        tunnel.stopTrying()
        #expect(tunnel.status == SSHTunnelStatus(phase: .stopped(.byPerson), problem: .ended(.keepAliveUnanswered)))

        // The tunnel closes each connection as it accepts it, so neither
        // stays up for long; one that waited for a channel would stay up
        // until the test's time limit, and `openCount` shows no channel was
        // asked for. The bound is loose: both times are taken on event
        // loops, but with the BerryTunnel suites running next to the Docker
        // test servers the socket connection's span once reached 3.9 s.
        let portLifetime = ConnectionLifetime()
        let socketLifetime = ConnectionLifetime()
        let viaPort = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "ping", expected: 4,
            lifetime: portLifetime)
        let viaSocket = try await exchange(
            with: try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath), send: "ping", expected: 4,
            lifetime: socketLifetime)
        #expect(viaPort.isEmpty && viaSocket.isEmpty)
        let portSpan = try #require(portLifetime.span)
        let socketSpan = try #require(socketLifetime.span)
        #expect(portSpan < .seconds(120))
        #expect(socketSpan < .seconds(120))
        #expect(transport.openCount == 0)
        await tunnel.close()
    }

    /// The port and the socket stay bound over a drop and forward through
    /// the new connection, so a driver goes on with the endpoint it has.
    @Test func afterADropTheSamePortAndSocketForwardAgain() async throws {
        let target = try await startTarget()
        let first = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let second = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let engine = FakeEngine(transports: [first, second])
        let tunnel = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
        first.drop()
        tunnel.tryNow()
        for await status in tunnel.statuses() where status.isConnected { break }

        let viaPort = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: tunnel.localPort), send: "ping", expected: 4)
        let viaSocket = try await exchange(
            with: try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath), send: "pong", expected: 4)
        #expect(viaPort == "ping")
        #expect(viaSocket == "pong")
        #expect(first.openCount == 0)
        #expect(second.openCount == 2)
        #expect(engine.connects.withLockedValue { $0 }.count == 2)

        await tunnel.close()
        #expect(second.closeCount == 1)
        try await target.close()
    }

    /// `close()` is the owner ending the tunnel, which is no drop.
    @Test func closingTheTunnelEndsItsStatusesAndTriesNothing() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let engine = FakeEngine(transport: transport)
        let tunnel = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
        let statuses = tunnel.statuses()
        await tunnel.close()
        await tunnel.close()
        var seen: [SSHTunnelStatus] = []
        for await status in statuses { seen.append(status) }
        #expect(seen == [SSHTunnelStatus(phase: .connected)])
        #expect(transport.closeCount == 1)
        #expect(!tunnel.isConnected)
        #expect(engine.connects.withLockedValue { $0 }.count == 1)
    }

    /// The connection that ends first records the reason; a jump host's
    /// end then closes the connections behind it, and their later records
    /// must not replace it.
    @Test func theEndRecorderKeepsTheFirstReason() {
        let recorder = SSHConnectionEndRecorder()
        #expect(recorder.recorded == nil)
        recorder.record(.keepAliveUnanswered)
        recorder.record(.connectionClosed)
        #expect(recorder.recorded == .keepAliveUnanswered)
    }

    private let target = SSHForwardTarget(host: "db.internal", port: 5432)

    @Test func anRSAKeyRunsOnTheSystemSSHWhenTheSupervisorIsThere() throws {
        let supervisor = URL(fileURLWithPath: "/Applications/BerryDB.app/Contents/Helpers/berrydb-ssh-supervisor")
        let engine = SSHTransportPolicy.engine(for: hop(credential: try fixtureKey("rsa")), target: target, supervisor: supervisor)
        #expect((engine as? SystemSSHEngine)?.supervisor == supervisor)
    }

    @Test func anRSAKeyWithoutTheSupervisorRunsInProcess() throws {
        let engine = SSHTransportPolicy.engine(for: hop(credential: try fixtureKey("rsa")), target: target, supervisor: nil)
        #expect((engine as? NIOSSHEngine)?.fallback == nil)
        #expect(engine is NIOSSHEngine)
    }

    /// A value the system ssh cannot take is reported by the system engine
    /// when it writes the configuration, naming the value.
    @Test func anRSAKeyWithAUserNameTheSystemSSHRefusesFailsNamingIt() async throws {
        let supervisor = URL(fileURLWithPath: "/Applications/BerryDB.app/Contents/Helpers/berrydb-ssh-supervisor")
        let rsaHop = hop(credential: try fixtureKey("rsa"), host: "bastion.example", username: "o'brien")
        let engine = SSHTransportPolicy.engine(for: rsaHop, target: target, supervisor: supervisor)
        do {
            _ = try await engine.connect(to: rsaHop, forwardingTo: target)
            Issue.record("connected with a user name the system ssh refuses")
        } catch DriverError.connectionFailed(let message) {
            #expect(message == """
                SSH: the SSH user name "o'brien" cannot be passed to the system ssh: it contains ', which OpenSSH \
                10.0 (the ssh of macOS 26.0 to 26.2) refuses in a user name
                """)
        }
    }

    @Test(arguments: ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521"])
    func anyOtherKeyRunsInProcessWithTheSystemSSHBehindIt(type: String) throws {
        let supervisor = URL(fileURLWithPath: "/usr/local/libexec/berrydb-ssh-supervisor")
        let engine = SSHTransportPolicy.engine(for: hop(credential: try fixtureKey(type)), target: target, supervisor: supervisor)
        let native = try #require(engine as? NIOSSHEngine)
        #expect((native.fallback as? SystemSSHEngine)?.supervisor == supervisor)
        let alone = SSHTransportPolicy.engine(for: hop(credential: try fixtureKey(type)), target: target, supervisor: nil)
        #expect((alone as? NIOSSHEngine)?.fallback == nil)
    }

    @Test func aRouteWithoutAnRSAKeyRunsInProcess() throws {
        let supervisor = URL(fileURLWithPath: "/usr/local/libexec/berrydb-ssh-supervisor")
        let engine = SSHTransportPolicy.engine(
            for: hop(), jumps: [hop(credential: try fixtureKey("ecdsa-p256")), hop()], target: target,
            supervisor: supervisor)
        #expect(engine is NIOSSHEngine)
    }

    /// Each jump host is signed in to with its own credential, loaded here
    /// like the SSH host's, and keeps its place in the list.
    @Test func theConfigurationsJumpHostsBecomeHopsInOrder() async throws {
        let keyPath = try OpenSSHKeyFixtures.directory.appendingPathComponent("ed25519/unencrypted").path
        let ssh = SSHConfig(
            host: "bastion.internal", username: "deploy", password: "bastion-password",
            jumpHosts: [
                SSHJumpHost(host: "edge.example", port: 2200, username: "ops", password: "edge-password"),
                SSHJumpHost(host: "inner.internal", username: "relay", password: "unused", privateKeyPath: keyPath),
            ], acceptsNewHostKeys: true)
        let store = makeIsolatedKnownHosts()
        let jumps = try await SSHTunnel.jumps(for: ssh, knownHosts: store)
        #expect(jumps.map(\.host) == ["edge.example", "inner.internal"])
        #expect(jumps.map(\.port) == [2200, 22])
        #expect(jumps.map(\.username) == ["ops", "relay"])
        #expect(jumps.allSatisfy { $0.keepAlive == .standard })
        guard case .password(let password) = jumps[0].credential, case .privateKey(let key) = jumps[1].credential else {
            Issue.record("expected a password, then a key")
            return
        }
        #expect(password == "edge-password")
        #expect(key.keyType == "ssh-ed25519")
    }

    @Test func aJumpHostWithoutAnyCredentialIsNamed() async throws {
        let ssh = SSHConfig(
            host: "bastion.internal", username: "deploy", password: "bastion-password",
            jumpHosts: [SSHJumpHost(host: "edge.example", username: "ops")], acceptsNewHostKeys: true)
        do {
            _ = try await SSHTunnel.jumps(for: ssh, knownHosts: makeIsolatedKnownHosts())
            Issue.record("loaded a jump host with no credential")
        } catch let needed as SSHSecretNeeded {
            #expect(needed.message == "SSH, jump host 1 (edge.example:22): missing password or private key")
            #expect(needed.server == "ops@edge.example:22")
        }
    }

    @Test func aTunnelThroughJumpHostsHandsTheEngineTheWholeRoute() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let engine = FakeEngine(transport: transport)
        let tunnel = try await SSHTunnel.open(
            jumps: [hop(host: "edge.example", username: "ops"), hop(host: "inner.internal", username: "relay")],
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
        #expect(engine.connects.withLockedValue { $0 }
            == ["ops@edge.example:2222 > relay@inner.internal:2222 > deploy@bastion.example:2222 -> db.internal:5432"])
        await tunnel.close()
    }

    @Test func aPasswordRunsInProcess() {
        let supervisor = URL(fileURLWithPath: "/usr/local/libexec/berrydb-ssh-supervisor")
        #expect(SSHTransportPolicy.engine(for: hop(), target: target, supervisor: supervisor) is NIOSSHEngine)
    }

    /// `swift test` runs under a test runner, not an app: no supervisor is
    /// found next to it, so the suites that open tunnels through
    /// `SSHTunnel.open` run on the in-process engine alone.
    @Test func noSupervisorIsFoundOutsideAnApp() {
        #expect(SystemSSHEngine.bundledSupervisor() == nil)
    }

    /// The layout scripts/make_app.sh produces. A wrong path here would
    /// fail every RSA-key tunnel of the shipped app.
    @Test func theSupervisorIsFoundInTheAppsHelpers() throws {
        let app = URL(fileURLWithPath: NSTemporaryDirectory() + "SupervisorLookup-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let helpers = app.appendingPathComponent("Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let supervisor = helpers.appendingPathComponent("berrydb-ssh-supervisor")
        try Data("#!/bin/sh\n".utf8).write(to: supervisor)
        let bundle = try #require(Bundle(url: app))
        #expect(SystemSSHEngine.bundledSupervisor(in: bundle) == nil, "a file that cannot run is not taken")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: supervisor.path)
        #expect(SystemSSHEngine.bundledSupervisor(in: bundle)?.standardizedFileURL.path
            == supervisor.standardizedFileURL.path)
    }
}

/// Runs /usr/bin/nc, which sends "ping" and prints what comes back.
/// `started` is called with its process number as soon as it runs.
private func netcat(_ arguments: [String], started: (pid_t) -> Void = { _ in }) async throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    process.arguments = ["-w", "5"] + arguments
    let (input, output) = (Pipe(), Pipe())
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try input.fileHandleForWriting.write(contentsOf: Data("ping".utf8))
    try process.run()
    started(process.processIdentifier)
    // The input stays open: at its end nc would stop reading.
    let read = Task.detached { output.fileHandleForReading.availableData }
    let answer = await read.value
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    return String(decoding: answer, as: UTF8.self)
}

/// Who may use the local ends of a tunnel. nc stands for a program that the
/// app did not start, and for a client tool that it did.
@Suite("SSH tunnel local ends", .timeLimit(.minutes(5)))
struct SSHTunnelLocalEndTests {
    private func withTunnel(
        needsPort: Bool = true, _ body: (SSHTunnel, LocalEndpointTransport) async throws -> Void
    ) async throws {
        let target = try await startTarget()
        let targetPort = try #require(target.localAddress?.port)
        let transport = LocalEndpointTransport(endpointPort: targetPort)
        let tunnel = try await SSHTunnel.open(
            jumps: [], hop: hop(), targetHost: "db.internal", targetPort: 5432, needsPort: needsPort,
            engine: FakeEngine(transport: transport))
        do {
            try await body(tunnel, transport)
        } catch {
            await tunnel.close()
            try? await target.close()
            throw error
        }
        await tunnel.close()
        try await target.close()
    }

    private func ownExchange(port: Int, expected: Int = 4) async throws -> String {
        let address = try SocketAddress(ipAddress: "127.0.0.1", port: port)
        return try await exchange(with: address, send: "ping", expected: expected)
    }

    /// The event loop closes a socket a moment after it is told to, and until
    /// then the system takes connections that nothing answers.
    private func expectClosed(port: Int) async throws {
        let end = ContinuousClock.now + .seconds(150)
        while .now < end, let answer = try? await ownExchange(port: port) {
            #expect(answer.isEmpty)
            try await Task.sleep(for: .milliseconds(20))
        }
        await #expect(throws: (any Error).self) { try await ownExchange(port: port) }
    }

    /// No SSH channel is opened for a connection that is refused.
    @Test func thePortIsForThisProcess() async throws {
        try await withTunnel { tunnel, transport in
            let refused = try await netcat(["127.0.0.1", "\(tunnel.localPort)"])
            #expect(refused.isEmpty)
            #expect(transport.openCount == 0)
            let answer = try await ownExchange(port: tunnel.localPort)
            #expect(answer == "ping")
            #expect(transport.openCount == 1)
        }
    }

    @Test func theSocketIsForThisProcess() async throws {
        try await withTunnel { tunnel, transport in
            #expect(try await netcat(["-U", tunnel.localSocketPath]).isEmpty)
            #expect(transport.openCount == 0)
            let address = try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath)
            #expect(try await exchange(with: address, send: "ping", expected: 4) == "ping")
        }
    }

    /// Checking the socket when it is made opens no SSH channel either.
    @Test func aSocketPutInTheTunnelsPlaceIsNotDialed() async throws {
        try await withTunnel(needsPort: false) { tunnel, transport in
            let path = SSHTunnel.socketPath(in: tunnel.socketDirectory)
            #expect(transport.openCount == 0)
            #expect(unlink(path) == 0)
            let other = try SSHLocalSocket.listen(at: path)
            defer { Darwin.close(other) }
            let address = try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath)
            await #expect(throws: (any Error).self) { try await exchange(with: address, send: "ping", expected: 4) }
            // Nobody has connected there.
            _ = fcntl(other, F_SETFL, O_NONBLOCK)
            #expect(Darwin.accept(other, nil, nil) == -1)
        }
    }

    @Test(arguments: [(252, true), (253, false)])
    func aSocketPathMayBeLongerThanSunPath(length: Int, fits: Bool) throws {
        let base = try SSHTunnel.makeSocketDirectory()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let folder = base + "/" + String(repeating: "d", count: 100)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        let path = folder + "/" + String(repeating: "s", count: length - folder.utf8.count - 1)
        guard fits else {
            #expect(throws: SSHLocalSocket.Failure.self) { try SSHLocalSocket.listen(at: path) }
            return
        }
        let listener = try SSHLocalSocket.listen(at: path)
        defer { Darwin.close(listener) }
        let connection = try SSHLocalSocket.connect(to: path)
        defer { Darwin.close(connection) }
        #expect(SSHLocalSocket.peer(of: connection) == getpid())
    }

    @Test func aTunnelForADriverOnTheSocketHasNoPort() async throws {
        try await withTunnel(needsPort: false) { tunnel, _ in
            #expect(tunnel.localPort == 0)
            let address = try SocketAddress(unixDomainSocketPath: tunnel.localSocketPath)
            #expect(try await exchange(with: address, send: "ping", expected: 4) == "ping")
        }
    }

    /// The tool can connect before the app has learned its process number.
    @Test func theToolPortIsForTheTool() async throws {
        try await withTunnel(needsPort: false) { tunnel, transport in
            let port = try tunnel.openToolPort()
            defer { port.close() }
            let answer = try await netcat(["127.0.0.1", "\(port.port)"]) { tool in
                usleep(200_000)
                #expect(transport.openCount == 0)
                port.admit(tool)
            }
            #expect(answer == "ping")
            #expect(!port.refusedEveryConnection)
            #expect(try await ownExchange(port: port.port).isEmpty)
            #expect(transport.openCount == 1)
        }
    }

    @Test func theToolPortRefusesEveryOtherProcess() async throws {
        try await withTunnel(needsPort: false) { tunnel, transport in
            let port = try tunnel.openToolPort()
            defer { port.close() }
            port.admit(getpid())
            #expect(try await netcat(["127.0.0.1", "\(port.port)"]).isEmpty)
            #expect(port.refusedEveryConnection)
            #expect(transport.openCount == 0)
        }
    }

    /// The run of a tool works also where macOS does not tell whose a
    /// connection is, and the port still ends with the run.
    @Test func theToolPortTakesAnyProgramWhereToolsAreNotRecognized() async throws {
        try await withTunnel(needsPort: false) { tunnel, transport in
            let port = try tunnel.openToolPort()
            #expect(await !port.prepare(recognizesTools: { false }))
            let answer = try await netcat(["127.0.0.1", "\(port.port)"]) { _ in
                usleep(200_000)
                #expect(transport.openCount == 0)
                port.admit(getpid())
            }
            #expect(answer == "ping")
            #expect(!port.refusedEveryConnection)
            port.close()
            try await expectClosed(port: port.port)
        }
    }

    /// A connection made just after `close()` can reach the event loop before
    /// the closing of the listener does.
    @Test func aConnectionThatComesWithTheClosingIsNotTaken() async throws {
        try await withTunnel(needsPort: false) { tunnel, _ in
            let port = try tunnel.openToolPort()
            #expect(await !port.prepare(recognizesTools: { false }))
            port.admit(getpid())
            port.close()
            #expect(!port.state.withLockedValue { $0.takes(isTool: true) })
            #expect(!port.refusedEveryConnection)
        }
    }

    @Test func whereToolsAreRecognizedThePortStaysForTheTool() async throws {
        try await withTunnel(needsPort: false) { tunnel, _ in
            let port = try tunnel.openToolPort()
            defer { port.close() }
            #expect(await port.prepare(recognizesTools: { true }))
            port.admit(getpid())
            #expect(try await netcat(["127.0.0.1", "\(port.port)"]).isEmpty)
        }
    }

    /// No result is not the same as the result that tools are not recognized.
    @Test func theTrialTellsAToolThatIsNotRecognizedFromNoResult() {
        #expect(SSHToolRecognition.trial() == true)
        #expect(SSHToolRecognition.trial(isHeld: { _, _ in false }) == false)
        #expect(SSHToolRecognition.trial(program: "/usr/bin/true", within: .milliseconds(300)) == nil)
        #expect(SSHToolRecognition.trial(program: "/nonexistent") == nil)
    }

    @Test func aClosedToolPortTakesNoConnection() async throws {
        try await withTunnel(needsPort: false) { tunnel, _ in
            let port = try tunnel.openToolPort()
            port.close()
            try await expectClosed(port: port.port)
        }
    }

    /// The records as macOS 27.3 writes them: a head, then for each connection
    /// its ends and its socket, whose process number is at byte 68.
    @Test func theKernelsListNamesTheProcessOfAConnection() {
        func record(kind: UInt32, _ fields: [(offset: Int, bytes: [UInt8])]) -> [UInt8] {
            var record = [UInt8](repeating: 0, count: 104)
            record.replaceSubrange(0..<8, with: words(104, kind))
            for field in fields {
                record.replaceSubrange(field.offset..<field.offset + field.bytes.count, with: field.bytes)
            }
            return record
        }
        func words(_ values: UInt32...) -> [UInt8] {
            values.flatMap { value in withUnsafeBytes(of: value) { Array($0) } }
        }
        let head = words(24, 0) + [UInt8](repeating: 0, count: 16)
        let loopback: [UInt8] = [127, 0, 0, 1]
        // From port 0xC001 to port 0xC000.
        let ends = record(kind: 0x10, [(16, [0xC0, 0x00]), (18, [0xC0, 0x01]), (60, loopback), (76, loopback)])
        let away = record(kind: 0x10, [(16, [0xC0, 0x00]), (18, [0xC0, 0x02]), (60, [10, 0, 0, 1]), (76, loopback)])
        let socket = record(kind: 0x01, [(68, words(4242))])
        #expect(SSHPortPeer.holders(in: head + ends + socket + away + socket + head) == [0xC001_C000: 4242])
        #expect(SSHPortPeer.holders(in: []).isEmpty)
        #expect(SSHPortPeer.holders(in: head).isEmpty)
        // A shorter record is a layout this code does not know.
        let short = words(40, 0x10) + [UInt8](repeating: 0, count: 32)
        #expect(SSHPortPeer.holders(in: head + ends + socket + short).isEmpty)
    }
}
