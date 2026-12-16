import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

/// A server that speaks a database protocol only up to its TLS handshake,
/// listening on 127.0.0.1 and on a Unix domain socket at once. It records
/// whether each handshake completed. A client that refuses the chain never
/// completes it; one that refuses only the name may, because SwiftNIO SSL
/// checks the name after BoringSSL's handshake (NIOSSLHandler.swift,
/// `doHandshakeStep`), so tests read that refusal from the client.
public final class TLSStubServer: Sendable {
    /// What the server sends and reads before the TLS handshake.
    public enum Prelude: Sendable {
        /// TLS from the first byte (Redis).
        case none
        /// The client's 8-byte SSLRequest, answered with `S` (Postgres).
        case postgres
        /// A protocol 10 greeting offering TLS, then the client's 36-byte
        /// SSLRequest packet (MySQL).
        case mysql
    }

    public let port: Int
    public let socketPath: String
    private let directory: String
    private let tcpChannel: Channel
    private let socketChannel: Channel
    private let outcomes: AsyncStream<Bool>

    public init(certPath: String, keyPath: String, prelude: Prelude) async throws {
        let context = try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: try NIOSSLCertificate.fromPEMFile(certPath).map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath, format: .pem))
        ))
        let (outcomes, continuation) = AsyncStream<Bool>.makeStream()
        self.outcomes = outcomes
        let initializer: @Sendable (Channel) -> EventLoopFuture<Void> = { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandler(
                    PreludeHandler(prelude: prelude, context: context, report: { continuation.yield($0) })
                )
            }
        }
        directory = NSTemporaryDirectory() + "ts-" + UUID().uuidString.prefix(8).lowercased()
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        socketPath = directory + "/s"
        tcpChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer(initializer)
            .bind(host: "127.0.0.1", port: 0).get()
        socketChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer(initializer)
            .bind(unixDomainSocketPath: socketPath).get()
        port = tcpChannel.localAddress?.port ?? 0
    }

    /// Whether the next handshake completed. A handshake that never ends
    /// throws `DeadlinePassed` rather than reading as a refused one, so a
    /// test that expects a refusal cannot pass on a hang.
    public func nextHandshakeCompleted() async throws -> Bool {
        let outcomes = self.outcomes
        return try await BerryDriverTestKit.within { await outcomes.first { _ in true } ?? false }
    }

    public func stop() async {
        try? await tcpChannel.close()
        try? await socketChannel.close()
        try? FileManager.default.removeItem(atPath: directory)
    }
}

/// Reads the bytes `prelude` expects, then hands the connection to TLS.
private final class PreludeHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let prelude: TLSStubServer.Prelude
    private let context: NIOSSLContext
    private let report: @Sendable (Bool) -> Void
    private var buffered = ByteBuffer()

    init(prelude: TLSStubServer.Prelude, context: NIOSSLContext, report: @escaping @Sendable (Bool) -> Void) {
        self.prelude = prelude
        self.context = context
        self.report = report
    }

    private var expected: Int {
        switch prelude {
        case .none: 0
        case .postgres: 8
        case .mysql: 36
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        if case .mysql = prelude {
            context.writeAndFlush(wrapOutboundOut(Self.mysqlGreeting(allocator: context.channel.allocator)), promise: nil)
        }
        context.fireChannelActive()
        if expected == 0 { startTLS(context: context) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        buffered.writeBuffer(&bytes)
        guard buffered.readableBytes >= expected else { return }
        if case .postgres = prelude {
            context.writeAndFlush(wrapOutboundOut(context.channel.allocator.buffer(string: "S")), promise: nil)
        }
        buffered.moveReaderIndex(forwardBy: expected)
        startTLS(context: context)
    }

    private func startTLS(context: ChannelHandlerContext) {
        do {
            let sync = context.pipeline.syncOperations
            try sync.addHandler(NIOSSLServerHandler(context: self.context), position: .after(self))
            try sync.addHandler(OutcomeHandler(report: report), position: .last)
        } catch {
            report(false)
            context.close(promise: nil)
            return
        }
        if buffered.readableBytes > 0 {
            context.fireChannelRead(wrapInboundOut(buffered))
        }
        context.pipeline.syncOperations.removeHandler(self, promise: nil)
    }

    /// A protocol 10 handshake with CLIENT_PROTOCOL_41, CLIENT_SSL,
    /// CLIENT_SECURE_CONNECTION, CLIENT_LONG_PASSWORD and CLIENT_PLUGIN_AUTH
    /// for mysql_native_password, the fields MySQLNIO 1.9.1 reads before it
    /// asks for TLS (MySQLProtocol+HandshakeV10.swift); without a plugin
    /// name it stops with "Unsupported auth plugin name".
    static func mysqlGreeting(allocator: ByteBufferAllocator) -> ByteBuffer {
        var payload = allocator.buffer(capacity: 64)
        payload.writeInteger(UInt8(10))
        payload.writeString("8.0.0")
        payload.writeInteger(UInt8(0))
        payload.writeInteger(UInt32(1), endianness: .little)
        payload.writeRepeatingByte(0x61, count: 8)
        payload.writeInteger(UInt8(0))
        payload.writeInteger(UInt16(0x8A01), endianness: .little)
        payload.writeInteger(UInt8(0x21))
        payload.writeInteger(UInt16(0x0002), endianness: .little)
        payload.writeInteger(UInt16(0x0008), endianness: .little)
        payload.writeInteger(UInt8(21))
        payload.writeRepeatingByte(0, count: 10)
        payload.writeRepeatingByte(0x62, count: 12)
        payload.writeInteger(UInt8(0))
        payload.writeString("mysql_native_password")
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
}

/// Reports the first handshake outcome and closes the connection.
private final class OutcomeHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let report: @Sendable (Bool) -> Void
    private var reported = false

    init(report: @escaping @Sendable (Bool) -> Void) {
        self.report = report
    }

    private func finish(_ completed: Bool, context: ChannelHandlerContext) {
        guard !reported else { return }
        reported = true
        report(completed)
        context.close(promise: nil)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event { finish(true, context: context) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(false, context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(false, context: context)
        context.fireChannelInactive()
    }
}
