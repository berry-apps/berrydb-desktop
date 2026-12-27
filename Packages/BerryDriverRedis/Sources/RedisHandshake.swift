import BerryDriverKit
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

/// Why a server and the client do not agree on TLS.
///
/// valkey-swift 1.4.0 says only that the connection ended: its
/// ValkeyChannelHandler.swift passes a TLS error by. So the handshake is made
/// once more on a connection that keeps the error, and nothing is sent after
/// it. Remove this once a release hands the error to whoever connects.
struct RedisHandshake: Sendable {
    let config: ConnectionConfig

    /// Nil without TLS, when the handshake succeeds, and when the server is
    /// not reached or ends the connection.
    func failure() async -> (any Error)? {
        guard let settings = try? RedisConnection.tlsSettings(for: config),
              let context = try? NIOSSLContext(configuration: settings.configuration)
        else { return nil }
        let serverName = settings.serverName
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        let channel: any Channel
        do {
            if let path = config.tunnelSocketPath {
                channel = try await bootstrap.connect(unixDomainSocketPath: path).get()
            } else {
                channel = try await bootstrap.connect(host: config.host ?? "127.0.0.1", port: config.port ?? 6379).get()
            }
        } catch {
            return nil
        }
        let outcome = channel.eventLoop.makePromise(of: (any Error)?.self)
        channel.closeFuture.whenComplete { _ in outcome.succeed(nil) }
        let limit = channel.eventLoop.scheduleTask(in: .seconds(5)) { channel.close(promise: nil) }
        channel.eventLoop.execute {
            do {
                let pipeline = channel.pipeline.syncOperations
                try pipeline.addHandler(Outcome(promise: outcome))
                let tls = try NIOSSLClientHandler(context: context, serverHostname: serverName)
                try pipeline.addHandler(tls, position: .first)
            } catch {
                channel.close(promise: nil)
            }
        }
        let error = try? await outcome.futureResult.get()
        limit.cancel()
        channel.close(promise: nil)
        return error.map { DriverError.connectionFailed("TLS: \($0)") }
    }

    private final class Outcome: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer

        /// How SwiftNIO SSL reports that the other end closed.
        private static let closed = NIOSSLError.handshakeFailed(.sslError([.eofDuringHandshake]))

        private let promise: EventLoopPromise<(any Error)?>

        init(promise: EventLoopPromise<(any Error)?>) { self.promise = promise }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case TLSUserEvent.handshakeCompleted = event { promise.succeed(nil) }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            let isAboutTLS = (error is NIOSSLError || error is NIOSSLExtraError) && (error as? NIOSSLError) != Self.closed
            promise.succeed(isAboutTLS ? error : nil)
        }
    }
}
