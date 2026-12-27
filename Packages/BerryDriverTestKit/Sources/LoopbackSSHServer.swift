import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// An SSH server on an ephemeral 127.0.0.1 port, run by SwiftNIO SSH inside
/// the test process, so a tunnel can open without the Docker bastions.
///
/// It accepts one user name with a password or with any of the authorized
/// public keys. Every direct-tcpip channel stands in for its target: it
/// records the target the client asked for and what the client sends,
/// sends `greeting`, then `targetPayload` bytes of `payloadByte(at:)`, and
/// then ends its output (CHANNEL_EOF), the way a server that speaks first
/// and closes its side does. It answers
/// cancel-tcpip-forward requests with a failure, as OpenSSH answers one
/// for a forward that does not exist, and counts them.
///
/// A target listed in `routes` is reached for real instead: the server
/// connects to the listed port of 127.0.0.1 and relays the channel to it,
/// so another server can stand behind this one as the next server of a
/// chain. The relay reads one side only while the other takes writes, so
/// a target that reads slowly slows the client down through the channel's
/// window instead of the bytes piling up in the relay. A routed target
/// that does not accept the connection is refused with
/// CHANNEL_OPEN_FAILURE, as OpenSSH refuses a direct-tcpip channel it
/// cannot connect. A target listed in `unansweredRoutes` gets no answer
/// until its delay has passed, when the open is refused, or until the
/// connection ends, as from a server whose own connect to the target fails
/// only after that delay. OpenSSH's sshd answers a direct-tcpip open only
/// once its non-blocking connect to the target completes or fails
/// (`server_input_channel_open` in serverloop.c and
/// `channel_post_connecting` in channels.c of OpenSSH 10.0p1).
///
/// With `questions` it asks those instead (`LoopbackQuestions`).
///
/// The connections and the relays run on `group`, by default the event
/// loops every other test of the process shares. A test that depends on
/// the server answering within a set time, such as a keepalive test,
/// passes a group of its own, so work another test does on a shared loop
/// cannot hold the server's replies back.
public final class LoopbackSSHServer: Sendable {
    public static let username = "tester"
    public static let password = "loopback-only"

    public let port: Int
    /// The host key every connection presents.
    public let hostKey: NIOSSHPrivateKey
    private let channel: Channel
    private let state: State

    /// What a direct-tcpip channel sends first.
    public static func greeting(host: String, port: Int) -> String {
        "hello from \(host):\(port)\n"
    }

    /// The byte at `index` of what a direct-tcpip channel sends after its
    /// greeting.
    public static func payloadByte(at index: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: index % payloadCycle)
    }

    private static let payloadCycle = 251

    public static func start(
        hostKey: NIOSSHPrivateKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()),
        authorizedKeys: [NIOSSHPublicKey] = [],
        routes: [String: Int] = [:],
        unansweredRoutes: [String: TimeAmount] = [:],
        targetPayload: Int = 0,
        port: Int = 0,
        questions: LoopbackQuestions? = nil,
        group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) async throws -> LoopbackSSHServer {
        let state = State(authorizedKeys: authorizedKeys)
        let channel = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    state.accepted(child)
                    let authentication: any NIOSSHServerUserAuthenticationDelegate =
                        if let questions { LoopbackQuestioner(questions) } else { Authentication(state: state) }
                    let configuration = SSHServerConfiguration(
                        hostKeys: [hostKey],
                        userAuthDelegate: authentication,
                        globalRequestDelegate: GlobalRequests(state: state))
                    try child.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(configuration),
                        allocator: child.allocator,
                        inboundChildChannelInitializer: { channel, type in
                            guard case .directTCPIP(let request) = type else {
                                return channel.eventLoop.makeFailedFuture(ServerError.unsupportedChannel)
                            }
                            let target = "\(request.targetHost):\(request.targetPort)"
                            if let port = routes[target] {
                                return relay(channel, toPort: port, target: target, state: state)
                            }
                            if let delay = unansweredRoutes[target] {
                                state.box.withLockedValue { $0.targets.append(target) }
                                return refuse(channel, after: delay)
                            }
                            return channel.eventLoop.makeCompletedFuture {
                                try channel.syncOptions?.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                                try channel.pipeline.syncOperations.addHandler(TargetStandIn(
                                    target: "\(request.targetHost):\(request.targetPort)",
                                    greeting: greeting(host: request.targetHost, port: request.targetPort),
                                    payload: targetPayload, state: state))
                            }
                        }
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: port).get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw ServerError.noLocalPort
        }
        return LoopbackSSHServer(port: port, hostKey: hostKey, channel: channel, state: state)
    }

    private init(port: Int, hostKey: NIOSSHPrivateKey, channel: Channel, state: State) {
        self.port = port
        self.hostKey = hostKey
        self.channel = channel
        self.state = state
    }

    /// The targets of the direct-tcpip channels opened so far, `host:port`.
    public var requestedTargets: [String] { state.box.withLockedValue { $0.targets } }

    /// Everything the clients of direct-tcpip channels sent, in order.
    public var receivedData: String { state.box.withLockedValue { $0.received } }

    /// The connections accepted so far that are still open.
    public var openConnections: Int { state.box.withLockedValue { $0.connections.filter(\.isActive).count } }

    /// The connection accepted last of those still open. An earlier one may
    /// have closed already: a client that does not know the host key yet
    /// closes its connection, asks, and connects again.
    private var newestConnection: Channel? {
        state.box.withLockedValue { $0.connections.last(where: \.isActive) }
    }

    /// The keys and passwords received so far, refused ones too.
    public var signInRequests: Int { state.box.withLockedValue { $0.signInRequests } }

    /// The cancel-tcpip-forward requests answered so far.
    public var cancelForwardRequests: Int { state.box.withLockedValue { $0.cancelRequests } }

    /// The direct-tcpip channels whose CHANNEL_EOF has gone to the client.
    public var targetsThatEndedTheirOutput: Int { state.box.withLockedValue { $0.outputsEnded } }

    /// The direct-tcpip channels that received the client's CHANNEL_EOF.
    public var targetsThatReachedTheEndOfInput: Int { state.box.withLockedValue { $0.inputsEnded } }

    /// Stops reading from every connection accepted so far, as a server or
    /// network that went away without closing would: nothing the client
    /// sends is answered any more.
    public func stopResponding() async {
        let connections = state.box.withLockedValue { $0.connections }
        for connection in connections {
            try? await connection.setOption(ChannelOptions.autoRead, value: false).get()
        }
    }

    /// Reads again from every connection `stopResponding()` stopped, what
    /// arrived meanwhile first.
    public func resumeResponding() async {
        let connections = state.box.withLockedValue { $0.connections }
        for connection in connections {
            try? await connection.setOption(ChannelOptions.autoRead, value: true).get()
        }
    }

    /// Writes `bytes` to the newest open connection beneath its SSH handler,
    /// so the client reads them as transport data, as it would read a
    /// corrupted stream or a hostile server.
    public func sendBeneathSSH(_ bytes: [UInt8]) async throws {
        guard let connection = newestConnection else { throw ServerError.noConnection }
        try await connection.eventLoop.flatSubmit {
            do {
                let ssh = try connection.pipeline.syncOperations.context(handlerType: NIOSSHHandler.self)
                return ssh.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)))
            } catch {
                return connection.eventLoop.makeFailedFuture(error)
            }
        }.get()
    }

    /// Opens a session channel from the server toward the client of the
    /// newest open connection, which RFC 4254 section 5.1 allows either side to
    /// do. Returns once the client confirms it and throws once the client
    /// refuses it.
    public func openSessionChannelTowardClient() async throws {
        guard let connection = newestConnection else { throw ServerError.noConnection }
        _ = try await connection.eventLoop.flatSubmit { () -> EventLoopFuture<Channel> in
            let opened = connection.eventLoop.makePromise(of: Channel.self)
            do {
                let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(opened, channelType: .session) { channel, _ in
                    channel.eventLoop.makeSucceededVoidFuture()
                }
            } catch {
                opened.fail(error)
            }
            return opened.futureResult
        }.get()
    }

    /// Runs `body` on the event loop of the newest open connection, with
    /// that connection and its SSH handler, and returns what the future it
    /// returns gives. A test reaches SwiftNIO SSH's internal API through it,
    /// such as `NIOSSHHandler._rekey()`, which starts a key exchange from the
    /// server: only a test target imports NIOSSH with `@testable`, since a
    /// release build compiles NIOSSH without testability.
    public func withSSHHandler<Value: Sendable>(
        _ body: @escaping @Sendable (NIOSSHHandler, Channel) throws -> EventLoopFuture<Value>
    ) async throws -> Value {
        guard let connection = newestConnection else { throw ServerError.noConnection }
        return try await connection.eventLoop.flatSubmit { () -> EventLoopFuture<Value> in
            do {
                let ssh = try connection.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                return try body(ssh, connection)
            } catch {
                return connection.eventLoop.makeFailedFuture(error)
            }
        }.get()
    }

    /// Closes every connection accepted so far and goes on accepting others.
    public func dropConnections() async {
        let connections = state.box.withLockedValue { $0.connections }
        for connection in connections {
            try? await connection.close()
        }
    }

    /// Stops listening before it closes the connections: a tunnel whose
    /// connection ends signs in again by itself, and while the port still
    /// accepts, it can get a connection that `dropConnections()` has not
    /// seen and that nothing closes any more.
    public func close() async {
        try? await channel.close()
        await dropConnections()
    }

    /// Fails the open of `channel` after `delay` on its event loop, or once
    /// the channel ends with its connection. SwiftNIO SSH answers the open
    /// only when the initializer's future completes, and a failed one is
    /// sent as CHANNEL_OPEN_FAILURE.
    private static func refuse(_ channel: Channel, after delay: TimeAmount) -> EventLoopFuture<Void> {
        let answered = channel.eventLoop.makePromise(of: Void.self)
        let refusal = channel.eventLoop.scheduleTask(in: delay) { answered.fail(ServerError.unsupportedChannel) }
        channel.closeFuture.whenComplete { _ in
            refusal.cancel()
            answered.fail(ServerError.unsupportedChannel)
        }
        return answered.futureResult
    }

    /// Connects to `port` of 127.0.0.1 and relays `channel` to it both ways.
    private static func relay(
        _ channel: Channel, toPort port: Int, target: String, state: State
    ) -> EventLoopFuture<Void> {
        ClientBootstrap(group: channel.eventLoop)
            .connect(host: "127.0.0.1", port: port)
            .flatMap { socket in
                state.box.withLockedValue { $0.targets.append(target) }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(ChannelToSocket(socket: socket))
                    try socket.pipeline.syncOperations.addHandler(SocketToChannel(channel: channel))
                }
            }
    }

    /// The socket and the channel share one event loop: the relay connects
    /// the socket on the channel's loop.
    private final class ChannelToSocket: ChannelDuplexHandler {
        typealias InboundIn = SSHChannelData
        typealias OutboundIn = Any
        let socket: Channel

        init(socket: Channel) {
            self.socket = socket
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .byteBuffer(let bytes) = unwrapInboundIn(data).data else { return }
            socket.writeAndFlush(bytes, promise: nil)
        }

        func read(context: ChannelHandlerContext) {
            if socket.isWritable { context.read() }
        }

        func channelWritabilityChanged(context: ChannelHandlerContext) {
            if context.channel.isWritable { socket.read() }
            context.fireChannelWritabilityChanged()
        }

        func channelInactive(context: ChannelHandlerContext) {
            socket.close(promise: nil)
            context.fireChannelInactive()
        }
    }

    private final class SocketToChannel: ChannelDuplexHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundIn = Any
        let channel: Channel

        init(channel: Channel) {
            self.channel = channel
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = unwrapInboundIn(data)
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(bytes)), promise: nil)
        }

        func read(context: ChannelHandlerContext) {
            if channel.isWritable { context.read() }
        }

        func channelWritabilityChanged(context: ChannelHandlerContext) {
            if context.channel.isWritable { channel.read() }
            context.fireChannelWritabilityChanged()
        }

        func channelInactive(context: ChannelHandlerContext) {
            channel.close(promise: nil)
            context.fireChannelInactive()
        }
    }

    private enum ServerError: Error {
        case noLocalPort
        case noConnection
        case unsupportedChannel
    }

    private final class State: Sendable {
        struct Value {
            var connections: [Channel] = []
            var targets: [String] = []
            var received = ""
            var cancelRequests = 0
            var signInRequests = 0
            var outputsEnded = 0
            var inputsEnded = 0
        }

        let authorizedKeys: [NIOSSHPublicKey]
        let box = NIOLockedValueBox(Value())

        init(authorizedKeys: [NIOSSHPublicKey]) {
            self.authorizedKeys = authorizedKeys
        }

        func accepted(_ connection: Channel) {
            box.withLockedValue { $0.connections.append(connection) }
        }
    }

    private final class Authentication: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = [.password, .publicKey]
        private let state: State

        init(state: State) {
            self.state = state
        }

        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            // It carries no credential and only asks for the methods.
            if case .none = request.request { return responsePromise.succeed(.failure) }
            state.box.withLockedValue { $0.signInRequests += 1 }
            guard request.username == LoopbackSSHServer.username else {
                responsePromise.succeed(.failure)
                return
            }
            switch request.request {
            case .password(let password) where password.password == LoopbackSSHServer.password:
                responsePromise.succeed(.success)
            case .publicKey(let key) where state.authorizedKeys.contains(key.publicKey):
                responsePromise.succeed(.success)
            default:
                responsePromise.succeed(.failure)
            }
        }
    }

    private final class GlobalRequests: GlobalRequestDelegate {
        private let state: State

        init(state: State) {
            self.state = state
        }

        func tcpForwardingRequest(
            _ request: GlobalRequest.TCPForwardingRequest, handler: NIOSSHHandler,
            promise: EventLoopPromise<GlobalRequest.TCPForwardingResponse>
        ) {
            if case .cancel = request {
                state.box.withLockedValue { $0.cancelRequests += 1 }
            }
            promise.fail(ServerError.unsupportedChannel)
        }
    }

    private final class TargetStandIn: ChannelInboundHandler {
        typealias InboundIn = SSHChannelData
        typealias OutboundOut = SSHChannelData

        private let target: String
        private let greeting: String
        private let payload: Int
        private let state: State

        init(target: String, greeting: String, payload: Int, state: State) {
            self.target = target
            self.greeting = greeting
            self.payload = payload
            self.state = state
        }

        func channelActive(context: ChannelHandlerContext) {
            state.box.withLockedValue { $0.targets.append(target) }
            var bytes = ByteBuffer(string: greeting)
            // A whole cycle of the pattern at a time. Written a byte at a
            // time, 7.5 MiB held this event loop for 1.3 s in a debug build
            // and for over 2 s with the CPUs busy, and every connection on
            // the loop, other tests' servers among them, went unanswered
            // for that long.
            let cycle = (0..<LoopbackSSHServer.payloadCycle).map(LoopbackSSHServer.payloadByte(at:))
            bytes.reserveCapacity(bytes.readableBytes + payload)
            var remaining = payload
            while remaining > 0 {
                let count = min(remaining, cycle.count)
                bytes.writeBytes(cycle[..<count])
                remaining -= count
            }
            let data = SSHChannelData(type: .channel, data: .byteBuffer(bytes))
            context.writeAndFlush(wrapOutboundOut(data), promise: nil)
            let state = state
            context.close(mode: .output).whenSuccess {
                state.box.withLockedValue { $0.outputsEnded += 1 }
            }
            context.fireChannelActive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let data = unwrapInboundIn(data)
            guard case .byteBuffer(let bytes) = data.data else { return }
            state.box.withLockedValue { $0.received += String(buffer: bytes) }
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case ChannelEvent.inputClosed = event {
                state.box.withLockedValue { $0.inputsEnded += 1 }
                context.close(promise: nil)
            }
            context.fireUserInboundEventTriggered(event)
        }
    }
}
