import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import Testing

@testable import BerryTunnel
@testable import NIOSSH

/// Key exchanges an SSH server starts after the sign-in, against the
/// in-process engine and an in-process server (`LoopbackSSHServer`), which
/// starts them through `NIOSSHHandler._rekey()`, the hook SwiftNIO SSH
/// keeps for its own tests. `SSHRekeyDockerTests` runs the same transfers
/// against OpenSSH's sshd.
@Suite("SwiftNIO SSH engine across key exchanges the server starts", .timeLimit(.minutes(2)))
struct NIOSSHKeyExchangeTests {
    static let echoTarget = SSHForwardTarget(host: "echo.internal", port: 7)

    /// Two connections echo megabytes through one tunnel while the server
    /// starts one key exchange after another. Every byte comes back in
    /// order and the tunnel stays up. Channel data written during a key
    /// exchange, and the window adjustments that let the server send more,
    /// are held back and sent after it at the pinned revision of
    /// swift-nio-ssh; 0.15.5 dropped both, so the echo stalled or came back
    /// with bytes missing.
    ///
    /// The echo server takes at most `EchoServer.bytesPerRead` a
    /// millisecond on each connection, and the server's relay to it passes
    /// that pace back through the channel's window, so the transfer lasts
    /// about three seconds however fast the machine is, with the client
    /// still writing and reading. Only the key exchanges that start and end
    /// while bytes are still moving are counted.
    @Test func megabytesComeBackWholeAcrossKeyExchanges() async throws {
        let echo = try await EchoServer.start()
        let server = try await LoopbackSSHServer.start(routes: ["\(Self.echoTarget.host):\(Self.echoTarget.port)": echo.port])
        defer { Task { await server.close(); await echo.close() } }
        let tunnel = try await SSHTunnel.open(
            hop: hop(port: server.port), targetHost: Self.echoTarget.host, targetPort: Self.echoTarget.port,
            engine: AgreeingEngine(NIOSSHEngine()))
        let port = tunnel.localPort
        let bytes = 24 << 20
        let total = 2 * bytes

        let done = NIOLockedValueBox(false)
        let transfers = Task {
            let results = await withTaskGroup(of: EchoTransfer.self) { group in
                for _ in 0..<2 {
                    group.addTask { await EchoTransfer.run(to: .port(port), bytes: bytes) }
                }
                var results: [EchoTransfer] = []
                for await result in group { results.append(result) }
                return results
            }
            done.withLockedValue { $0 = true }
            return results
        }
        // Key exchanges until the echo is over, or until the transfers end
        // on their own, which only a failure does that early.
        var keyExchanges = 0
        var duringTransfer = 0
        let deadline = ContinuousClock.now + .seconds(150)
        while echo.bytesEchoed < total, !done.withLockedValue({ $0 }), ContinuousClock.now < deadline {
            let bytesWereMoving = echo.bytesEchoed > 0
            try await server.keyExchange()
            keyExchanges += 1
            if bytesWereMoving, echo.bytesEchoed < total, !done.withLockedValue({ $0 }) {
                duringTransfer += 1
            }
        }
        let results = await transfers.value
        let stillConnected = tunnel.transport.isConnected
        let status = tunnel.status
        await tunnel.close()

        print("NIOSSHKeyExchangeTests: \(duringTransfer) of \(keyExchanges) key exchanges ran while 2 x \(bytes) bytes moved each way")
        #expect(duringTransfer >= 2, "only \(duringTransfer) key exchanges ran while bytes moved")
        #expect(results.count == 2)
        for result in results {
            #expect(result.isWholeEcho(of: bytes), "\(result) across \(keyExchanges) key exchanges")
        }
        #expect(stillConnected)
        #expect(status.isConnected)
    }

    /// A key exchange that fails after the sign-in, here at a host key check
    /// against a pin that changed meanwhile, ends the connection
    /// (`CloseOnErrorHandler`), and a channel write that was waiting for the
    /// key exchange fails with it. SwiftNIO SSH only reports the error, and
    /// holds a channel write made during a key exchange until this side's
    /// NEWKEYS, which never comes once the exchange has failed; with the
    /// connection left open the write would wait for good.
    @Test func aFailedKeyExchangeEndsTheConnectionAndTheWritesWaitingForIt() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            to: hop(port: server.port, knownHosts: knownHosts), forwardingTo: Self.echoTarget)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        let child = NIOLockedValueBox<Channel?>(nil)
        try await transport.openChannel(to: Self.echoTarget) { channel in
            child.withLockedValue { $0 = channel }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        let channel = try #require(child.withLockedValue { $0 })
        knownHosts.repin(host: "127.0.0.1", port: server.port, fingerprint: TestHostKeys.ecdsaP256Fingerprint)

        // The server's reply to the client's KEXINIT is held, so the client
        // stays between its KEXINIT and its NEWKEYS until it is released.
        let gate = try await server.startKeyExchangeHoldingTheReply()
        try await gate.clientAnswered.get()
        try await Task.sleep(for: .milliseconds(50))
        let written = NIOLockedValueBox<Result<Void, any Error>?>(nil)
        let write = channel.eventLoop.makePromise(of: Void.self)
        write.futureResult.whenComplete { result in written.withLockedValue { $0 = result } }
        channel.writeAndFlush(ByteBuffer(string: "during the key exchange"), promise: write)
        try await Task.sleep(for: .milliseconds(300))
        #expect(written.withLockedValue { $0 } == nil, "the write was not held back during the key exchange")
        #expect(transport.isConnected)

        try await gate.release()
        try await waitUntil { ended.withLockedValue { $0 } == 1 && written.withLockedValue { $0 } != nil }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(!transport.isConnected)
        #expect(transport.endReason == .connectionClosed)
        let result = try #require(written.withLockedValue { $0 })
        #expect(throws: (any Error).self) { try result.get() }
        await transport.close()
    }

    /// The same failure on the connection to the server behind a jump
    /// host, whose SSH session runs over a channel of the jump host's
    /// connection rather than a socket, and has its own
    /// `CloseOnErrorHandler`. Closing that channel ends the tunnel's last
    /// connection, so the waiting write fails and the transport reports
    /// the end.
    @Test func aFailedKeyExchangeBehindAJumpHostEndsTheConnectionAndTheWritesWaitingForIt() async throws {
        let inner = try await LoopbackSSHServer.start()
        let edge = try await LoopbackSSHServer.start(routes: ["inner.internal:22": inner.port])
        defer { Task { await edge.close(); await inner.close() } }
        let knownHosts = makeIsolatedKnownHosts()
        let transport = try await AgreeingEngine(NIOSSHEngine()).connect(
            through: [hop(port: edge.port, knownHosts: knownHosts)],
            to: hop(host: "inner.internal", port: 22, knownHosts: knownHosts), forwardingTo: Self.echoTarget)
        let ended = NIOLockedValueBox(0)
        transport.onDisconnect { ended.withLockedValue { $0 += 1 } }
        let child = NIOLockedValueBox<Channel?>(nil)
        try await transport.openChannel(to: Self.echoTarget) { channel in
            child.withLockedValue { $0 = channel }
            return channel.eventLoop.makeSucceededVoidFuture()
        }
        let channel = try #require(child.withLockedValue { $0 })
        #expect(inner.requestedTargets == ["\(Self.echoTarget.host):\(Self.echoTarget.port)"])
        knownHosts.repin(host: "inner.internal", port: 22, fingerprint: TestHostKeys.ecdsaP256Fingerprint)

        let gate = try await inner.startKeyExchangeHoldingTheReply()
        try await gate.clientAnswered.get()
        try await Task.sleep(for: .milliseconds(50))
        let written = NIOLockedValueBox<Result<Void, any Error>?>(nil)
        let write = channel.eventLoop.makePromise(of: Void.self)
        write.futureResult.whenComplete { result in written.withLockedValue { $0 = result } }
        channel.writeAndFlush(ByteBuffer(string: "during the key exchange"), promise: write)
        try await Task.sleep(for: .milliseconds(300))
        #expect(written.withLockedValue { $0 } == nil, "the write was not held back during the key exchange")
        #expect(transport.isConnected)

        try await gate.release()
        try await waitUntil { ended.withLockedValue { $0 } == 1 && written.withLockedValue { $0 } != nil }
        #expect(ended.withLockedValue { $0 } == 1)
        #expect(!transport.isConnected)
        #expect(transport.endReason == .connectionClosed)
        let result = try #require(written.withLockedValue { $0 })
        #expect(throws: (any Error).self) { try result.get() }
        await transport.close()
    }
}

extension LoopbackSSHServer {
    /// Starts a key exchange from the server on its newest connection and
    /// returns once it is over. A global request asked for after
    /// `_rekey()` waits in SwiftNIO SSH until the connection is active
    /// again (`NIOSSHHandler.sendGlobalRequestsIfPossible`), so the client's
    /// answer to it comes after the key exchange ended. `_rekey()` traps
    /// while another key exchange runs, so only one runs at a time.
    func keyExchange() async throws {
        try await withSSHHandler { ssh, connection in
            guard connection.isActive else { throw ChannelError.ioOnClosedChannel }
            try ssh._rekey()
            let answered = connection.eventLoop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
            ssh.sendTCPForwardingRequest(.cancel(host: "", port: 0), promise: answered)
            return answered.futureResult.map { _ in () }.flatMapErrorThrowing { error in
                // The client refuses every forwarding request; the refusal
                // is its answer.
                guard (error as? NIOSSHError)?.type == .globalRequestRefused else { throw error }
            }
        }
    }

    /// Starts a key exchange from the server on its newest connection and
    /// holds back everything the server sends after its KEXINIT, the reply
    /// to the client's KEXINIT included, until `release()`.
    func startKeyExchangeHoldingTheReply() async throws -> KeyExchangeGate {
        try await withSSHHandler { ssh, connection in
            let gate = OutputGate(connection: connection)
            try connection.pipeline.syncOperations.addHandler(gate, position: .first)
            try ssh._rekey()
            gate.holding = true
            return connection.eventLoop.makeSucceededFuture(
                KeyExchangeGate(gate: NIOLoopBound(gate, eventLoop: connection.eventLoop), connection: connection))
        }
    }
}

/// The handle `startKeyExchangeHoldingTheReply()` returns.
struct KeyExchangeGate: Sendable {
    fileprivate let gate: NIOLoopBound<OutputGate>
    fileprivate let connection: Channel

    /// Succeeds once the client has sent something after the server's
    /// KEXINIT, its own KEXINIT: the client is then in the key exchange.
    var clientAnswered: EventLoopFuture<Void> {
        connection.eventLoop.flatSubmit { gate.value.firstRead.futureResult }
    }

    func release() async throws {
        try await connection.eventLoop.submit { gate.value.release() }.get()
    }
}

/// Beneath a server connection's SSH handler: while `holding`, keeps what
/// the handler writes instead of passing it to the socket, and completes
/// `firstRead` at the first bytes from the client.
private final class OutputGate: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer

    var holding = false
    let firstRead: EventLoopPromise<Void>
    private var readWhileHolding = false
    private var held: [(NIOAny, EventLoopPromise<Void>?)] = []
    private var context: ChannelHandlerContext?

    init(connection: Channel) {
        firstRead = connection.eventLoop.makePromise()
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        if !readWhileHolding {
            readWhileHolding = true
            firstRead.fail(ChannelError.ioOnClosedChannel)
        }
        for (_, promise) in held { promise?.fail(ChannelError.ioOnClosedChannel) }
        held = []
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if holding, !readWhileHolding {
            readWhileHolding = true
            firstRead.succeed(())
        }
        context.fireChannelRead(data)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        if holding {
            held.append((data, promise))
        } else {
            context.write(data, promise: promise)
        }
    }

    func flush(context: ChannelHandlerContext) {
        if !holding { context.flush() }
    }

    func release() {
        holding = false
        guard let context else { return }
        let held = held
        self.held = []
        for (data, promise) in held { context.write(data, promise: promise) }
        context.flush()
    }
}

/// A TCP server on 127.0.0.1 that writes back everything it reads, and
/// counts the bytes it wrote back. Each connection reads at most
/// `bytesPerRead` bytes a millisecond, so a transfer through it takes a
/// time set by its size rather than by the machine's speed.
private final class EchoServer: Sendable {
    static let bytesPerRead = 8 << 10

    let port: Int
    private let channel: Channel
    private let echoed: NIOLockedValueBox<Int>

    private final class Echo: ChannelDuplexHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let echoed: NIOLockedValueBox<Int>
        private var readScheduled = false

        init(echoed: NIOLockedValueBox<Int>) {
            self.echoed = echoed
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = unwrapInboundIn(data)
            let count = bytes.readableBytes
            let echoed = echoed
            context.writeAndFlush(wrapOutboundOut(bytes)).whenSuccess {
                echoed.withLockedValue { $0 += count }
            }
        }

        func read(context: ChannelHandlerContext) {
            guard !readScheduled else { return }
            readScheduled = true
            context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(1)) { [self] in
                readScheduled = false
                context.read()
            }
        }
    }

    static func start() async throws -> EchoServer {
        let echoed = NIOLockedValueBox(0)
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: bytesPerRead))
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(Echo(echoed: echoed))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return EchoServer(port: channel.localAddress!.port!, channel: channel, echoed: echoed)
    }

    private init(port: Int, channel: Channel, echoed: NIOLockedValueBox<Int>) {
        self.port = port
        self.channel = channel
        self.echoed = echoed
    }

    var bytesEchoed: Int { echoed.withLockedValue { $0 } }

    func close() async {
        try? await channel.close()
    }
}

private func hop(
    host: String = "127.0.0.1", port: Int, knownHosts: KnownHostsStore = makeIsolatedKnownHosts()
) -> SSHHop {
    SSHHop(
        host: host, port: port, username: LoopbackSSHServer.username,
        credential: .password(LoopbackSSHServer.password), knownHosts: knownHosts)
}

/// Polls `condition` until it holds or `timeout` has passed. The timeout
/// only ends a wait that would otherwise never end: on a 3-vCPU CI runner,
/// with the whole suite in one process, the work a condition waits for can
/// itself wait 40 s or more for a thread of the cooperative pool.
private func waitUntil(timeout: Duration = .seconds(150), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}
