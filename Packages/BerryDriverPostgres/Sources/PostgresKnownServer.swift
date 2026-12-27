import BerryDriverKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

/// Opens a connection and TLS on it to a server that is known by its
/// certificates. The handshake ends unless the server shows one of them,
/// so PostgresNIO is given a channel only to the right server and signs in on
/// it (`PostgresConnection.Configuration.init(establishedChannel:…)`).
/// PostgresNIO 1.33.0 opens TLS itself with trusted roots and a name, which
/// cannot say "this one certificate".
enum PostgresKnownServer {
    /// As for a connection PostgresNIO opens: `connectTimeout` of its
    /// options, and the same again for the handshake.
    private static let limit: TimeAmount = .seconds(10)
    /// macOS may ask the network while it checks a certificate, and the event
    /// loop serves other connections too.
    private static let checks = DispatchQueue(label: "berrydb.postgres.certificates", attributes: .concurrent)

    static func tlsConfiguration(for config: ConnectionConfig) throws -> TLSConfiguration {
        var tls = TLSConfiguration.makeClientConfiguration()
        // SwiftNIO SSL asks the callback in `channel` only where it would
        // check a certificate itself (`setCustomVerificationCallback` in
        // 2.37.2).
        tls.certificateVerification = .noHostnameVerification
        try PostgresDriverConnection.applySettings(&tls, config: config)
        return tls
    }

    static func channel(to certificates: [TrustedCertificate], _ config: ConnectionConfig) async throws -> any Channel {
        let context = try NIOSSLContext(configuration: tlsConfiguration(for: config))
        let sentName = try config.sniServerName(checksHostName: false)
        let checkedName = config.certificateHostName

        let channel = try await dial(config)
        do {
            // The server says nothing before it is asked, so nothing is
            // missed while the channel has no handler.
            try await channel.eventLoop.flatSubmit {
                let isOpen = channel.eventLoop.makePromise(of: Void.self)
                do {
                    let handler = try NIOSSLClientHandler(context: context, serverHostname: sentName) { chain, answer in
                        let shown = chain.compactMap { try? Data($0.toDERBytes()) }
                        checks.async {
                            let isKnown = certificates.accepts(chain: shown, host: checkedName)
                            answer.succeed(isKnown ? .certificateVerified : .failed)
                        }
                    }
                    let opener = PostgresTLSOpener(handler, limit: limit, isOpen: isOpen)
                    try channel.pipeline.syncOperations.addHandler(opener)
                } catch {
                    isOpen.fail(error)
                }
                return isOpen.futureResult
            }.get()
            return channel
        } catch {
            channel.close(promise: nil)
            throw error
        }
    }

    /// A channel to the server with nothing sent on it yet.
    static func dial(_ config: ConnectionConfig) async throws -> any Channel {
        guard let host = config.host else { throw DriverError.connectionFailed("Missing host") }
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .connectTimeout(limit)
        if let socketPath = config.tunnelSocketPath {
            return try await bootstrap.connect(unixDomainSocketPath: socketPath).get()
        }
        return try await bootstrap.connect(host: host, port: config.port ?? 5432).get()
    }
}

/// Asks for TLS
/// (https://www.postgresql.org/docs/current/protocol-flow.html#PROTOCOL-FLOW-SSL),
/// starts it, and leaves the channel once the handshake is done.
private final class PostgresTLSOpener: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let tls: NIOSSLClientHandler
    private let limit: TimeAmount
    private let isOpen: EventLoopPromise<Void>
    private var timer: Scheduled<Void>?
    private var hasAnswer = false

    init(_ tls: NIOSSLClientHandler, limit: TimeAmount, isOpen: EventLoopPromise<Void>) {
        (self.tls, self.limit, self.isOpen) = (tls, limit, isOpen)
    }

    func handlerAdded(context: ChannelHandlerContext) {
        guard context.channel.isActive else { return end(.failure(ChannelError.alreadyClosed)) }
        begin(context)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        end(.failure(ChannelError.alreadyClosed))
    }

    private func begin(_ context: ChannelHandlerContext) {
        let isOpen = isOpen
        let channel = context.channel
        timer = context.eventLoop.scheduleTask(in: limit) {
            isOpen.fail(DriverError.connectionFailed("No answer from the server: the TLS handshake timed out."))
            channel.close(promise: nil)
        }
        var request = context.channel.allocator.buffer(capacity: 8)
        request.writeInteger(Int32(8))
        request.writeInteger(Int32(80_877_103))
        context.writeAndFlush(wrapOutboundOut(request), promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !hasAnswer else { return }
        hasAnswer = true
        var answer = unwrapInboundIn(data)
        let first = answer.readInteger(as: UInt8.self)
        // What follows the answer unencrypted is no part of the TLS
        // handshake, so the connection ends, as in libpq.
        guard first == UInt8(ascii: "S"), answer.readableBytes == 0 else {
            let isWithoutTLS = first == UInt8(ascii: "N")
            let message = isWithoutTLS
                ? TLSMode.serverWithoutTLSMessage : "The server did not answer the request for TLS as PostgreSQL does."
            end(.failure(DriverError.connectionFailed(message)))
            context.close(promise: nil)
            return
        }
        do {
            try context.pipeline.syncOperations.addHandler(tls, position: .before(self))
        } catch {
            end(.failure(error))
            context.close(promise: nil)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        context.fireUserInboundEventTriggered(event)
        guard case TLSUserEvent.handshakeCompleted = event else { return }
        end(.success(()))
        context.pipeline.syncOperations.removeHandler(self, promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        end(.failure(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        end(.failure(ChannelError.ioOnClosedChannel))
        context.fireChannelInactive()
    }

    private func end(_ result: Result<Void, any Error>) {
        timer?.cancel()
        isOpen.completeWith(result)
    }
}
