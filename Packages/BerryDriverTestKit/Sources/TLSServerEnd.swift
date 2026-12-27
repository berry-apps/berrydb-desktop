import NIOCore
import NIOEmbedded
import NIOSSL
import NIOTLS

/// The server's end of a TLS connection without a socket: bytes in, bytes
/// out. For the stub of a protocol that carries the handshake in messages of
/// its own. It is used on the thread that made it.
public final class TLSServerEnd {
    private let channel = EmbeddedChannel()
    private let handshake = HandshakeWatcher()

    /// TLS 1.2 at most, with which the handshake ends with a message of the
    /// server and nothing of it follows later.
    public init(certPath: String, keyPath: String) throws {
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: try NIOSSLCertificate.fromPEMFile(certPath).map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath, format: .pem))
        )
        configuration.maximumTLSVersion = .tlsv12
        let context = try NIOSSLContext(configuration: configuration)
        let pipeline = channel.pipeline.syncOperations
        try pipeline.addHandler(NIOSSLServerHandler(context: context))
        try pipeline.addHandler(handshake)
        // Nothing is dialed; the handler starts once the channel is active.
        channel.connect(to: try SocketAddress(ipAddress: "127.0.0.1", port: 1), promise: nil)
    }

    public var isHandshakeDone: Bool { handshake.isDone }

    /// Takes what the client sent and returns the text it decrypts to.
    /// Throws when the client ended the handshake.
    public func receive(_ bytes: [UInt8]) throws -> [UInt8] {
        try channel.writeInbound(ByteBuffer(bytes: bytes))
        var plain: [UInt8] = []
        while let buffer = try channel.readInbound(as: ByteBuffer.self) {
            plain += Array(buffer.readableBytesView)
        }
        return plain
    }

    public func encrypt(_ plain: [UInt8]) throws -> [UInt8] {
        try channel.writeOutbound(ByteBuffer(bytes: plain))
        return try output()
    }

    /// What is waiting to be sent to the client.
    public func output() throws -> [UInt8] {
        var bytes: [UInt8] = []
        while let buffer = try channel.readOutbound(as: ByteBuffer.self) {
            bytes += Array(buffer.readableBytesView)
        }
        return bytes
    }

    /// The handler waits for the client's close_notify, which FreeTDS does not
    /// send, or for its time limit. The loop's clock only moves when told to,
    /// so `finish()` would wait for good.
    public func close() {
        channel.close(promise: nil)
        channel.embeddedEventLoop.advanceTime(by: .seconds(60))
    }
}

private final class HandshakeWatcher: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private(set) var isDone = false

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event { isDone = true }
        context.fireUserInboundEventTriggered(event)
    }
}
