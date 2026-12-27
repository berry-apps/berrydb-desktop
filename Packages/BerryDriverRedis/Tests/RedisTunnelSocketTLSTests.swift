import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Testing
import Valkey

@testable import BerryDriverRedis

/// valkey-swift 1.4.0 retries a failed handshake in the background without
/// reporting it, so these tests make the connection valkey-swift makes
/// themselves: the address the driver picks, a `NIOSSLClientHandler` with
/// the driver's TLS settings and server name (ValkeyConnection.swift,
/// `_setupChannel`), and a stub server presenting a certificate from the
/// profile's CA.
@Suite("Redis TLS through the SSH tunnel's socket")
struct RedisTunnelSocketTLSTests {
    private func tunneled(_ server: TLSStubServer, caCertPath: String) -> ConnectionConfig {
        ConnectionConfig(driver: .redis, name: "redis", host: "cache.example.test", port: 6379, tlsMode: .verifyFull, caCertPath: caCertPath)
            .replacingEndpoint(host: "127.0.0.1", port: server.port, socketPath: server.socketPath)
    }

    /// The client's handshake error, nil when it accepted the certificate.
    private func handshakeError(subjectAltName: String) async throws -> String? {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: subjectAltName)
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .none)
        let config = tunneled(server, caCertPath: ca.caPath)
        let settings = try #require(try RedisConnection.tlsSettings(for: config))
        let context = try NIOSSLContext(configuration: settings.configuration)
        let address = RedisConnection.serverAddress(for: config) == .unixDomainSocket(path: server.socketPath)
            ? try SocketAddress(unixDomainSocketPath: server.socketPath)
            : try SocketAddress(ipAddress: "127.0.0.1", port: server.port)
        let result = HandshakeResult()
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSLClientHandler(context: context, serverHostname: settings.serverName)
                    )
                    try channel.pipeline.syncOperations.addHandler(result)
                }
            }
            .connect(to: address).get()
        let outcome = try await within { try await result.outcome.futureResult.get() }
        try? await channel.close()
        await server.stop()
        return outcome
    }

    /// The driver itself, through valkey-swift, over the socket: the stub
    /// completes the handshake and then closes, so the connect itself
    /// fails later on its ping and is not awaited.
    @Test("valkey-swift completes TLS with the profile's host over the tunnel's socket")
    func driverHandshakesOverSocket() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: "DNS:cache.example.test")
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .none)
        let config = tunneled(server, caCertPath: ca.caPath)
        let connecting = Task { _ = try? await RedisConnection(config: config) }
        defer { connecting.cancel() }
        #expect(try await server.nextHandshakeCompleted())
        await server.stop()
    }

    @Test("A server known by its certificate is the only one there is a root for")
    func knownServer() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let root = try TestCertificateAuthority.chain(ca.caPath)
        let known = try #require(ServerCertificate(chain: root, host: "10.0.0.5")).trusted
        let config = ConnectionConfig(driver: .redis, name: "redis", host: "10.0.0.5", port: 6379)

        let settings = try #require(try RedisConnection.tlsSettings(for: config.recognised(as: .trusted([known]))))

        #expect(settings.configuration.trustRoots == .certificates([try NIOSSLCertificate(bytes: Array(root[0]), format: .der)]))
        #expect(settings.configuration.certificateVerification == .noHostnameVerification)
        #expect(settings.serverName == nil)
    }

    @Test("Through a tunnel without TLS the driver dials the tunnel's port")
    func dialsTunnelPortWithoutTLS() {
        let config = ConnectionConfig(driver: .redis, name: "redis", host: "cache.example.test", port: 6379, tlsMode: .disable)
            .replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
        #expect(RedisConnection.serverAddress(for: config) == .hostname("127.0.0.1", port: 6000))
    }

    @Test("Through a tunnel with TLS the driver dials the tunnel's socket")
    func dialsTunnelSocket() {
        let config = ConnectionConfig(driver: .redis, name: "redis", host: "cache.example.test", port: 6379, tlsMode: .verifyFull)
        #expect(RedisConnection.serverAddress(for: config) == .hostname("cache.example.test", port: 6379))
        let tunneled = config.replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
        #expect(RedisConnection.serverAddress(for: tunneled) == .unixDomainSocket(path: "/tmp/bt/s"))
    }

    @Test("A certificate for 127.0.0.1 is refused for a profile host that is a DNS name")
    func loopbackCertificateRefused() async throws {
        let error = try await handshakeError(subjectAltName: "IP:127.0.0.1")
        #expect(error?.contains("failedToValidateHostname") == true, "\(error ?? "accepted")")
    }

    @Test("A certificate for the profile's host is accepted")
    func profileHostAccepted() async throws {
        #expect(try await handshakeError(subjectAltName: "DNS:cache.example.test") == nil)
    }
}

/// Completes with nil once the handshake completes, or with the error that
/// ended it. Its state is touched only on the channel's event loop.
private final class HandshakeResult: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    let outcome = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: String?.self)
    private var done = false

    private func finish(_ value: String?) {
        guard !done else { return }
        done = true
        outcome.succeed(value)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event { finish(nil) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(String(describing: error))
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish("closed")
        context.fireChannelInactive()
    }
}
