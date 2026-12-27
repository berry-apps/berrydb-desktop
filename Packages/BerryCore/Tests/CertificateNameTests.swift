import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryTunnel
import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import BerryCore
@testable import BerryDriverRedis

/// Without SSH, the certificate must name the host the person typed. A stub
/// server on 127.0.0.1 presents a certificate of the profile's CA, and the
/// connection is opened the way a session opens it. An acceptance is read on
/// the server, a refusal on the client, as `PostgresTunnelSocketTLSTests`
/// explains.
@Suite("The certificate names the host that was typed")
struct CertificateNameTests {
    private static func config(_ driver: DriverID, host: String, port: Int, caPath: String) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: "stub", host: host, port: port,
            username: "berry", password: "secret", database: driver == .redis ? nil : "berry",
            tlsMode: .verifyFull, caCertPath: caPath
        )
    }

    private static func connect(_ config: ConnectionConfig) async throws {
        switch config.driver {
        case .mysql: try await MySQLDriver().connect(config).close()
        // Not `RedisDriver`: its time to connect is over before a loaded
        // machine has answered.
        case .redis: try await RedisConnection(config: config, connectTimeout: .seconds(240)).close()
        default: try await PostgresDriver().connect(config).close()
        }
    }

    /// A name that no resolver knows. The socket leads to the stub instead of
    /// to the address of the name.
    private static let otherName = "db.example.test"

    /// Whether the server completed the handshake and, where it is awaited,
    /// the error of the client.
    private func outcome(
        _ driver: DriverID, host: String, subjectAltName: String, awaitsError: Bool = false
    ) async throws -> (completed: Bool, error: String?) {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: subjectAltName)
        let prelude: TLSStubServer.Prelude = switch driver {
        case .mysql: .mysql
        case .redis: .none
        default: .postgres
        }
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: prelude)
        var config = Self.config(driver, host: host, port: server.port, caPath: ca.caPath)
        if host == Self.otherName {
            config = config.dialing(socketPath: try await DirectSocket.to(host: "127.0.0.1", port: server.port).path)
        }
        let failure = Task { [config] () -> String? in
            do {
                try await config.connecting { try await Self.connect($0) }
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        let completed = try await server.nextHandshakeCompleted()
        var error: String?
        if awaitsError { error = try await within { await failure.value } }
        failure.cancel()
        await server.stop()
        return (completed, error)
    }

    /// Dialed without the socket, and accepted because SwiftNIO SSL also
    /// compares the address of the connection, which is why `DirectSocket`
    /// exists. When this fails, the library no longer does: the drivers can
    /// dial every host themselves, and `localhost` needs a rule of its own.
    @Test("For localhost a certificate that lists only the address is accepted", arguments: [DriverID.postgres, .mysql, .redis])
    func anAddressStandsForLocalhost(driver: DriverID) async throws {
        #expect(try await outcome(driver, host: "localhost", subjectAltName: "IP:127.0.0.1").completed)
    }

    @Test("A certificate that lists only the address is refused for another name", arguments: [DriverID.postgres, .mysql, .redis])
    func anAddressDoesNotStandForAName(driver: DriverID) async throws {
        let outcome = try await outcome(driver, host: Self.otherName, subjectAltName: "IP:127.0.0.1", awaitsError: true)
        #expect(outcome.error?.contains(Self.otherName) == true, "\(outcome)")
        #expect(outcome.error?.contains("Enter the host as the certificate names it") == true, "\(outcome)")
    }

    @Test("A certificate for another host is refused for localhost and says so", arguments: [DriverID.postgres, .mysql, .redis])
    func localhostIsStillChecked(driver: DriverID) async throws {
        let outcome = try await outcome(driver, host: "localhost", subjectAltName: "DNS:db.example.test", awaitsError: true)
        #expect(outcome.error?.contains("does not name “localhost”") == true, "\(outcome)")
    }

    @Test("A certificate that lists the name is accepted", arguments: [DriverID.postgres, .mysql, .redis])
    func theNameIsAccepted(driver: DriverID) async throws {
        #expect(try await outcome(driver, host: "localhost", subjectAltName: "DNS:localhost").completed)
        #expect(try await outcome(driver, host: Self.otherName, subjectAltName: "DNS:db.example.test").completed)
    }

    @Test("A certificate that lists the typed address is accepted", arguments: [DriverID.postgres, .mysql, .redis])
    func theTypedAddressIsAccepted(driver: DriverID) async throws {
        #expect(try await outcome(driver, host: "127.0.0.1", subjectAltName: "IP:127.0.0.1").completed)
    }

    /// The test reads what the driver dials: over a Unix socket only the name
    /// counts (`RedisTunnelSocketTLSTests`).
    @Test("Redis dials the socket where the CA file is used", arguments: TLSMode.allCases)
    func redisDialsTheSocket(mode: TLSMode) async throws {
        let config = ConnectionConfig(
            driver: .redis, name: "redis", host: "cache.example.test", port: 6379, tlsMode: mode, caCertPath: "/ca.pem"
        )
        let dialed = try await config.connecting { $0 }
        let address = String(describing: RedisConnection.serverAddress(for: dialed))
        #expect((address == "cache.example.test:6379") == !mode.verifiesCertificate, "\(address)")
        #expect((address == dialed.tunnelSocketPath) == mode.verifiesCertificate, "\(address)")
    }

    @Test func onlyANameThatIsCheckedNeedsTheSocket() {
        func needs(_ driver: DriverID, _ mode: TLSMode, host: String? = "db.example.test", file: String? = "/ca.pem") -> Bool {
            ConnectionConfig(driver: driver, name: "c", host: host, tlsMode: mode, caCertPath: file).needsSocketWithoutAddress
        }
        #expect(needs(.postgres, .verifyFull) && needs(.mysql, .verifyFull) && needs(.redis, .verifyFull))
        #expect(needs(.redis, .verifyCA) && !needs(.redis, .require) && !needs(.redis, .disable))
        #expect(!needs(.postgres, .verifyCA) && !needs(.mysql, .require))
        // Without a file macOS checks the name. An empty path is no file, and
        // the drivers read the same property.
        for driver in [DriverID.postgres, .mysql, .redis] {
            #expect(!needs(driver, .verifyFull, file: nil) && !needs(driver, .verifyFull, file: ""), "\(driver)")
        }
        #expect(ConnectionConfig(driver: .postgres, name: "c", caCertPath: "").caCertPath == nil)
        #expect(!needs(.postgres, .verifyFull, host: "localhost") && !needs(.redis, .verifyCA, host: "localhost"))
        #expect(needs(.postgres, .verifyFull, host: "localhost.example.test") && needs(.mysql, .verifyFull, host: "shop.local"))
        #expect(!needs(.postgres, .verifyFull, host: "10.0.0.5") && !needs(.redis, .verifyFull, host: "::1"))
        #expect(!needs(.postgres, .verifyFull, host: nil) && !needs(.mongodb, .verifyFull))
        let direct = ConnectionConfig(
            driver: .postgres, name: "c", host: "db.example.test", tlsMode: .verifyFull, caCertPath: "/ca.pem"
        )
        #expect(direct.needsSocketWithoutAddress)
        let tunnelled = direct.replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
        #expect(!tunnelled.needsSocketWithoutAddress)
    }

    /// The driver sees only that its connection ended; the person reads why.
    @Test func aServerThatIsNotReachedIsNamed() async throws {
        let taken = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(taken.localAddress?.port)
        try await taken.close()
        let socket = try await DirectSocket.to(host: "127.0.0.1", port: port)
        let config = Self.config(.postgres, host: Self.otherName, port: port, caPath: "/ca.pem")
            .dialing(socketPath: socket.path)
        let start = ContinuousClock.now
        await #expect(throws: DriverError.self) { try await within { try await Self.dial(config) } }
        let reason = socket.reason(for: DriverError.connectionLost("closed"), since: start)
        let text = reason.localizedDescription
        #expect(text.contains("“127.0.0.1” refused the connection on port \(port)."), "\(text)")

        // The next attempt ends before it dials, over a file for example.
        let own = socket.reason(for: DriverError.connectionFailed("client.pem"), since: .now)
        #expect(own.localizedDescription.contains("client.pem"), "\(own)")
    }

    /// The names under `.invalid` are never given out (RFC 6761, 6.4).
    @Test func aNameThatCannotBeFoundIsSaid() async throws {
        let socket = try await DirectSocket.to(host: "berrydb.invalid", port: 5432)
        let config = Self.config(.postgres, host: Self.otherName, port: 5432, caPath: "/ca.pem")
            .dialing(socketPath: socket.path)
        let start = ContinuousClock.now
        await #expect(throws: DriverError.self) { try await within { try await Self.dial(config) } }
        let text = socket.reason(for: DriverError.connectionLost("closed"), since: start).localizedDescription
        #expect(text.contains("“berrydb.invalid” cannot be found."), "\(text)")
    }

    /// Connects and waits for the other end to close.
    private static func dial(_ config: ConnectionConfig) async throws {
        let path = try #require(config.tunnelSocketPath)
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(unixDomainSocketPath: path).get()
        try await channel.closeFuture.get()
        throw DriverError.connectionLost("closed")
    }

    /// Nothing is lost or reordered on the way, in either direction, and one
    /// socket serves every connection to the server.
    @Test func bytesPassThroughUnchanged() async throws {
        let echo = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Echo()) }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(echo.localAddress?.port)
        let socket = try await DirectSocket.to(host: "127.0.0.1", port: port)
        #expect(try await DirectSocket.to(host: "127.0.0.1", port: port).path == socket.path)
        let sent = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        let collector = Collector(expecting: sent.count)
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(collector) }
            .connect(unixDomainSocketPath: socket.path).get()
        try await channel.writeAndFlush(ByteBuffer(bytes: sent))
        let received = try await within { try await collector.received.futureResult.get() }
        #expect(received == sent)
        try await channel.close()
        try await echo.close()
    }
}

private final class Echo: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.writeAndFlush(data, promise: nil)
    }
}

/// Used on its channel's event loop only.
private final class Collector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    let received = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: [UInt8].self)
    private let count: Int
    private var bytes: [UInt8] = []

    init(expecting count: Int) { self.count = count }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        if bytes.count >= count { received.succeed(bytes) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        received.fail(ChannelError.eof)
    }
}
