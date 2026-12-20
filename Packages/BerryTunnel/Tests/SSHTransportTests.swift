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

    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws {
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
    let client = try await ClientBootstrap(group: loop)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(
                    Collector(expected: expected, done: done, lifetime: lifetime))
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

/// Every end a tunnel reported to one observer, in order.
private final class EndRecorder: Sendable {
    private let box = NIOLockedValueBox([SSHTunnelEnd]())
    var ends: [SSHTunnelEnd] { box.withLockedValue { $0 } }
    func record(_ end: SSHTunnelEnd) { box.withLockedValue { $0.append(end) } }
}

private final class DisconnectCounter: Sendable {
    private let box = NIOLockedValueBox(0)
    var value: Int { box.withLockedValue { $0 } }
    func increment() { box.withLockedValue { $0 += 1 } }
}

/// Adds an "early" handler that blocks until released, ends the tunnel on
/// another thread, adds a "late" handler while the early one runs, and
/// returns what had run by then; returns once the end is reported. It is
/// synchronous and its semaphores block the calling thread, a thread of
/// the async test that calls it, until the end has been reported on a
/// global queue thread.
private func addLateHandler(
    to tunnel: SSHTunnel, whileTheEarlyOneRuns end: @escaping @Sendable () -> Void,
    order: NIOLockedValueBox<[String]>
) -> [String] {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let reported = DispatchSemaphore(value: 0)
    tunnel.onEnd { _ in
        started.signal()
        release.wait()
        order.withLockedValue { $0.append("early") }
    }
    DispatchQueue.global().async {
        end()
        reported.signal()
    }
    started.wait()
    tunnel.onEnd { _ in order.withLockedValue { $0.append("late") } }
    let orderWhileEarlyRan = order.withLockedValue { $0 }
    release.signal()
    reported.wait()
    return orderWhileEarlyRan
}

/// The time limit only catches a hang. On a 3-vCPU CI runner, with the
/// whole suite in one process, a test here has waited about 48 s for
/// threads of the cooperative pool before doing any work of its own.
@Suite("SSH transport seam", .timeLimit(.minutes(3)))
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

        await tunnel.close()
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

    /// A connection that ends without `close()` ends the tunnel: the owner
    /// hears why, once, an observer added after the end hears it at once,
    /// and a local connection made after the end is closed at once, through
    /// the port and the socket, without asking the transport for a channel.
    @Test func aTransportThatEndsOnItsOwnEndsTheTunnelWithItsReason() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        let early = EndRecorder()
        tunnel.onEnd { early.record($0) }
        #expect(tunnel.end == nil)

        transport.drop(.keepAliveUnanswered)
        #expect(tunnel.end == .keepAliveUnanswered)
        #expect(early.ends == [.keepAliveUnanswered])
        let late = EndRecorder()
        tunnel.onEnd { late.record($0) }
        #expect(late.ends == [.keepAliveUnanswered])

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
        #expect(portSpan < .seconds(30))
        #expect(socketSpan < .seconds(30))
        #expect(transport.openCount == 0)

        await tunnel.close()
        #expect(early.ends == [.keepAliveUnanswered])
        #expect(late.ends == [.keepAliveUnanswered])
    }

    /// A handler added from inside an earlier one runs after every handler
    /// added before it, not in the middle of them.
    @Test func aHandlerAddedWhileTheEndIsReportedRunsAfterTheEarlierOnes() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        let order = NIOLockedValueBox([String]())
        tunnel.onEnd { _ in
            order.withLockedValue { $0.append("first") }
            tunnel.onEnd { _ in order.withLockedValue { $0.append("added by first") } }
        }
        tunnel.onEnd { _ in order.withLockedValue { $0.append("second") } }

        transport.drop()
        #expect(order.withLockedValue { $0 } == ["first", "second", "added by first"])
        await tunnel.close()
    }

    /// An end that no handler was waiting for still finishes its report,
    /// so a handler added after it runs at once.
    @Test func aHandlerAddedAfterAnEndNobodyWatchedRunsAtOnce() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        transport.drop(.keepAliveUnanswered)
        let late = EndRecorder()
        tunnel.onEnd { late.record($0) }
        #expect(late.ends == [.keepAliveUnanswered])
        await tunnel.close()
    }

    /// A handler added on another thread while the end is still being
    /// reported waits for the handlers added before it.
    @Test func aHandlerAddedOnAnotherThreadDuringTheReportWaitsForTheEarlierOnes() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        let order = NIOLockedValueBox([String]())
        let orderWhileEarlyRan = addLateHandler(to: tunnel, whileTheEarlyOneRuns: { transport.drop() }, order: order)
        #expect(orderWhileEarlyRan.isEmpty)
        #expect(order.withLockedValue { $0 } == ["early", "late"])
        await tunnel.close()
    }

    /// `close()` is the owner ending the tunnel, which it needs no report of.
    @Test func closingTheTunnelReportsNoEnd() async throws {
        let transport = LocalEndpointTransport(endpointPort: 9)
        let tunnel = try await SSHTunnel.open(
            hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: FakeEngine(transport: transport))
        let ends = EndRecorder()
        tunnel.onEnd { ends.record($0) }

        await tunnel.close()
        #expect(transport.closeCount == 1)
        #expect(tunnel.end == nil)
        #expect(ends.ends.isEmpty)

        let late = EndRecorder()
        tunnel.onEnd { late.record($0) }
        #expect(late.ends.isEmpty)
    }

    /// Opening again after an end connects a new transport behind new
    /// listeners; the ended tunnel keeps refusing.
    @Test func theNextOpenAfterAnEndGetsANewWorkingTunnel() async throws {
        let target = try await startTarget()
        let first = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let second = LocalEndpointTransport(endpointPort: target.localAddress!.port!)
        let engine = FakeEngine(transports: [first, second])
        let ended = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
        first.drop(.keepAliveUnanswered)
        #expect(ended.end == .keepAliveUnanswered)

        let next = try await SSHTunnel.open(hop: hop(), targetHost: "db.internal", targetPort: 5432, engine: engine)
        #expect(next !== ended)
        #expect(next.localPort != ended.localPort)
        #expect(next.localSocketPath != ended.localSocketPath)
        #expect(next.end == nil)
        #expect(engine.connects.withLockedValue { $0 }.count == 2)

        let viaNext = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: next.localPort), send: "ping", expected: 4)
        let viaEnded = try await exchange(
            with: try SocketAddress(ipAddress: "127.0.0.1", port: ended.localPort), send: "ping", expected: 4)
        #expect(viaNext == "ping")
        #expect(viaEnded.isEmpty)
        #expect(first.openCount == 0)
        #expect(second.openCount == 1)

        await ended.close()
        await next.close()
        try await target.close()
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

    /// Without the supervisor nothing can sign in with an RSA key; the
    /// in-process engine refuses it before connecting, with an error naming
    /// what is missing.
    @Test func anRSAKeyWithoutTheSupervisorFailsSayingSo() async throws {
        let engine = SSHTransportPolicy.engine(for: hop(credential: try fixtureKey("rsa")), target: target, supervisor: nil)
        #expect(engine is NIOSSHEngine)
        do {
            _ = try await engine.connect(to: hop(credential: try fixtureKey("rsa")), forwardingTo: target)
            Issue.record("connected with an RSA key and no system ssh")
        } catch DriverError.connectionFailed(let message) {
            #expect(message == "SSH: RSA keys sign in through the system ssh, and this build does not include berrydb-ssh-supervisor")
        }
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

    /// The system ssh carries the whole route or none of it, so an RSA key
    /// on any jump host sends the route there.
    @Test func anRSAKeyOnAJumpHostSendsTheRouteToTheSystemSSH() throws {
        let supervisor = URL(fileURLWithPath: "/Applications/BerryDB.app/Contents/Helpers/berrydb-ssh-supervisor")
        let engine = SSHTransportPolicy.engine(
            for: hop(credential: try fixtureKey("ed25519")), jumps: [hop(), hop(credential: try fixtureKey("rsa"))],
            target: target, supervisor: supervisor)
        #expect((engine as? SystemSSHEngine)?.supervisor == supervisor)
        let inProcess = SSHTransportPolicy.engine(
            for: hop(credential: try fixtureKey("rsa")), jumps: [], target: target, supervisor: nil)
        #expect(inProcess is NIOSSHEngine)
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
            ])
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
            jumpHosts: [SSHJumpHost(host: "edge.example", username: "ops")])
        do {
            _ = try await SSHTunnel.jumps(for: ssh, knownHosts: makeIsolatedKnownHosts())
            Issue.record("loaded a jump host with no credential")
        } catch DriverError.connectionFailed(let message) {
            #expect(message == "SSH, jump host 1 (edge.example:22): missing password or private key")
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
