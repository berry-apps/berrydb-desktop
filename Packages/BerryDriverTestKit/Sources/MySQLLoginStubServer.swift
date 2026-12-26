import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// A MySQL server that accepts any login with an OK packet and closes the
/// connection at the first command. Given a certificate it offers TLS in
/// its greeting and takes the login over TLS; without one its greeting
/// lacks CLIENT_SSL. It records each login packet it receives, so a test
/// can tell whether credentials reached it, and each connection that
/// closes, so a test can tell whether a client let go of one.
public final class MySQLLoginStubServer: Sendable {
    /// When the server sends its greeting on a new connection.
    public enum Greeting: Sendable {
        case immediately
        /// Only once `releaseGreetings()` is called, so a test can let a
        /// client's connect deadline pass while its connect is still in
        /// progress. A greeting sent after a fixed delay instead raced the
        /// deadline on CI: with the runner stalled for longer than the
        /// delay, the greeting and the deadline's timer came due together
        /// and the connect could finish first.
        case held
        /// Never: the server accepts the connection and stays silent, as one
        /// stuck before the handshake does.
        case never
    }

    public let port: Int
    private let channel: Channel
    private let logins: AsyncStream<Void>
    private let disconnects: AsyncStream<Void>
    private let loginTally = LoginTally()
    private let gate = GreetingGate()

    /// With `publicKeyPEM`, a server without TLS asks for caching_sha2_password
    /// and answers the request for its RSA key with that text.
    public init(
        certPath: String? = nil, keyPath: String? = nil, greeting: Greeting = .immediately, publicKeyPEM: String? = nil
    ) async throws {
        let tls: NIOSSLContext? = if let certPath, let keyPath {
            try NIOSSLContext(configuration: .makeServerConfiguration(
                certificateChain: try NIOSSLCertificate.fromPEMFile(certPath).map { .certificate($0) },
                privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath, format: .pem))
            ))
        } else {
            nil
        }
        let (logins, continuation) = AsyncStream<Void>.makeStream()
        self.logins = logins
        let (disconnects, disconnected) = AsyncStream<Void>.makeStream()
        self.disconnects = disconnects
        let tally = loginTally
        let silent = if case .never = greeting { true } else { false }
        let held: GreetingGate? = if case .held = greeting { gate } else { nil }
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.closeFuture.whenComplete { _ in disconnected.yield(()) }
                return channel.eventLoop.makeCompletedFuture {
                    guard !silent else { return }
                    let login = LoginHandler(publicKeyPEM: publicKeyPEM, report: {
                        tally.add()
                        continuation.yield(())
                    })
                    let sync = channel.pipeline.syncOperations
                    if let tls {
                        try sync.addHandler(SSLRequestHandler(context: tls, login: login, gate: held))
                    } else {
                        try sync.addHandler(GreetingHandler(gate: held, asksForSHA2: publicKeyPEM != nil))
                        try sync.addHandler(login)
                    }
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    /// Waits for the next login packet. A client that never sends one
    /// fails with `DeadlinePassed` instead of hanging the test.
    public func nextLogin() async throws {
        let logins = self.logins
        _ = try await BerryDriverTestKit.within { await logins.first { _ in true } }
    }

    /// Waits for the next connection to close. A connection that stays
    /// open fails with `DeadlinePassed` instead of hanging the test.
    public func nextDisconnect() async throws {
        let disconnects = self.disconnects
        _ = try await BerryDriverTestKit.within { await disconnects.first { _ in true } }
    }

    /// How many login packets the server has received so far. The stub
    /// counts a login before it answers it, so once a client's connect has
    /// returned, a login that client sent is already counted.
    public var loginsReceived: Int { loginTally.count }

    /// Sends the greeting on every connection that holds one, and on every
    /// later connection at once. Used with `Greeting.held`.
    public func releaseGreetings() {
        gate.release()
    }

    /// Closes only the listener, never an accepted connection. MySQLNIO
    /// 1.10.0 does not fail its connect when the connection closes before
    /// the login completes (`MySQLConnectionHandler.channelInactive` fails
    /// only queued commands), so closing a connection whose client still
    /// waits for the greeting would drop that connect's promise unfulfilled,
    /// which SwiftNIO stops on in debug builds (`EventLoopFuture.deinit`).
    /// Close accepted connections here too once a MySQLNIO release fails
    /// the connect when its connection closes during the handshake.
    public func stop() async {
        try? await channel.close()
    }
}

/// A count of login packets that a test can read at any time, unlike the
/// `logins` stream, which a reader consumes.
private final class LoginTally: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }

    func add() { lock.withLock { value += 1 } }
}

/// Greetings held until a test releases them, each sent on its own
/// connection's event loop.
private final class GreetingGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiting: [(loop: EventLoop, send: @Sendable () -> Void)] = []

    /// Runs `send` now when the gate is already released, else on `loop`
    /// once it is. Called on `loop`.
    func whenReleased(on loop: EventLoop, _ send: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in
            if released { return true }
            waiting.append((loop, send))
            return false
        }
        if now { send() }
    }

    func release() {
        let pending = lock.withLock { () -> [(loop: EventLoop, send: @Sendable () -> Void)] in
            released = true
            defer { waiting = [] }
            return waiting
        }
        for entry in pending { entry.loop.execute(entry.send) }
    }
}

/// Sends a greeting without CLIENT_SSL when the connection opens, or once
/// `gate` is released.
private final class GreetingHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let gate: GreetingGate?
    private let asksForSHA2: Bool

    init(gate: GreetingGate?, asksForSHA2: Bool) {
        self.gate = gate
        self.asksForSHA2 = asksForSHA2
    }

    func channelActive(context: ChannelHandlerContext) {
        greet(context, offersTLS: false, plugin: asksForSHA2 ? "caching_sha2_password" : "mysql_native_password", gate: gate)
        context.fireChannelActive()
    }
}

/// Writes the greeting at once without a `gate`, otherwise once the gate
/// is released.
private func greet(
    _ context: ChannelHandlerContext, offersTLS: Bool, plugin: String = "mysql_native_password", gate: GreetingGate?
) {
    let greeting = mysqlGreeting(allocator: context.channel.allocator, offersTLS: offersTLS, plugin: plugin)
    guard let gate else {
        context.writeAndFlush(NIOAny(greeting), promise: nil)
        return
    }
    let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
    gate.whenReleased(on: context.eventLoop) {
        bound.value.writeAndFlush(NIOAny(greeting), promise: nil)
    }
}

/// Sends a greeting offering TLS, reads the client's 36-byte SSLRequest
/// packet, then puts TLS and the login handler in its place. Bytes that
/// arrived after the SSLRequest go to TLS.
private final class SSLRequestHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let context: NIOSSLContext
    private let login: LoginHandler
    private let gate: GreetingGate?
    private var buffered = ByteBuffer()

    init(context: NIOSSLContext, login: LoginHandler, gate: GreetingGate?) {
        self.context = context
        self.login = login
        self.gate = gate
    }

    func channelActive(context: ChannelHandlerContext) {
        greet(context, offersTLS: true, gate: gate)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        buffered.writeBuffer(&bytes)
        guard buffered.readableBytes >= 36 else { return }
        buffered.moveReaderIndex(forwardBy: 36)
        do {
            let sync = context.pipeline.syncOperations
            try sync.addHandler(NIOSSLServerHandler(context: self.context), position: .after(self))
            try sync.addHandler(login, position: .last)
        } catch {
            context.close(promise: nil)
            return
        }
        if buffered.readableBytes > 0 {
            context.fireChannelRead(wrapInboundOut(buffered))
        }
        context.pipeline.syncOperations.removeHandler(self, promise: nil)
    }
}

/// Answers the client's HandshakeResponse41 with OK, and closes the
/// connection at the next packet, or at a first packet too short to be a
/// login.
private final class LoginHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let publicKeyPEM: String?
    private let report: @Sendable () -> Void
    private var buffered = ByteBuffer()
    private var loggedIn = false
    private var hasSentKey = false

    init(publicKeyPEM: String?, report: @escaping @Sendable () -> Void) {
        self.publicKeyPEM = publicKeyPEM
        self.report = report
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        buffered.writeBuffer(&bytes)
        // A packet is a 3-byte little-endian payload length, a sequence
        // number, then the payload.
        while buffered.readableBytes >= 4,
              let b0 = buffered.getInteger(at: buffered.readerIndex, as: UInt8.self),
              let b1 = buffered.getInteger(at: buffered.readerIndex + 1, as: UInt8.self),
              let b2 = buffered.getInteger(at: buffered.readerIndex + 2, as: UInt8.self),
              let sequence = buffered.getInteger(at: buffered.readerIndex + 3, as: UInt8.self) {
            let length = Int(b0) | Int(b1) << 8 | Int(b2) << 16
            guard buffered.readableBytes >= 4 + length else { return }
            buffered.moveReaderIndex(forwardBy: 4 + length)
            // The request for the key is the single byte 0x02
            // (https://dev.mysql.com/doc/dev/mysql-server/latest/page_caching_sha2_authentication_exchanges.html).
            if loggedIn, !hasSentKey, length == 1, let publicKeyPEM {
                hasSentKey = true
                send([0x01] + Array(publicKeyPEM.utf8), after: sequence, context)
                continue
            }
            // A HandshakeResponse41 carries at least 32 bytes before the
            // user name: capability flags, maximum packet size, character
            // set and 23 reserved bytes
            // (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_connection_phase_packets_protocol_handshake_response.html).
            // A shorter first packet is no login: MySQLNIO 1.10.0 sends a
            // 1-byte COM_QUIT when it refuses a greeting without TLS.
            guard !loggedIn, length >= 32 else {
                context.close(promise: nil)
                return
            }
            loggedIn = true
            report()
            // AuthMoreData with perform_full_authentication, or an OK packet:
            // header 0x00, no affected rows, no insert id,
            // SERVER_STATUS_AUTOCOMMIT and no warnings.
            send(publicKeyPEM == nil ? [0x00, 0, 0, 0x02, 0x00, 0x00, 0x00] : [0x01, 0x04], after: sequence, context)
        }
    }

    private func send(_ payload: [UInt8], after sequence: UInt8, _ context: ChannelHandlerContext) {
        var packet = context.channel.allocator.buffer(capacity: payload.count + 4)
        packet.writeBytes([UInt8(payload.count & 0xFF), UInt8(payload.count >> 8 & 0xFF), 0, sequence &+ 1])
        packet.writeBytes(payload)
        context.writeAndFlush(wrapOutboundOut(packet), promise: nil)
    }
}

/// A protocol 10 handshake with CLIENT_PROTOCOL_41, CLIENT_SECURE_CONNECTION,
/// CLIENT_LONG_PASSWORD and CLIENT_PLUGIN_AUTH for `plugin`,
/// and CLIENT_SSL when `offersTLS`: the fields MySQLNIO 1.9.1 reads before
/// it asks for TLS (MySQLProtocol+HandshakeV10.swift). Without a plugin
/// name it stops with "Unsupported auth plugin name".
func mysqlGreeting(allocator: ByteBufferAllocator, offersTLS: Bool, plugin: String = "mysql_native_password") -> ByteBuffer {
    // CLIENT_SSL is 0x0800 in the lower capability flags.
    let lowerCapabilities: UInt16 = offersTLS ? 0x8A01 : 0x8201
    var payload = allocator.buffer(capacity: 64)
    payload.writeInteger(UInt8(10))
    payload.writeString("8.0.0")
    payload.writeInteger(UInt8(0))
    payload.writeInteger(UInt32(1), endianness: .little)
    payload.writeRepeatingByte(0x61, count: 8)
    payload.writeInteger(UInt8(0))
    payload.writeInteger(lowerCapabilities, endianness: .little)
    payload.writeInteger(UInt8(0x21))
    payload.writeInteger(UInt16(0x0002), endianness: .little)
    payload.writeInteger(UInt16(0x0008), endianness: .little)
    payload.writeInteger(UInt8(21))
    payload.writeRepeatingByte(0, count: 10)
    payload.writeRepeatingByte(0x62, count: 12)
    payload.writeInteger(UInt8(0))
    payload.writeString(plugin)
    payload.writeInteger(UInt8(0))
    var packet = allocator.buffer(capacity: payload.readableBytes + 4)
    let length = UInt32(payload.readableBytes)
    packet.writeInteger(UInt8(length & 0xFF))
    packet.writeInteger(UInt8((length >> 8) & 0xFF))
    packet.writeInteger(UInt8((length >> 16) & 0xFF))
    packet.writeInteger(UInt8(0))
    packet.writeBuffer(&payload)
    return packet
}
