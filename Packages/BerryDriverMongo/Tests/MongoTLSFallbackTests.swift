import BerryDataSourceKit
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Network
import Security
import Testing

@testable import BerryDriverMongo

/// "Prefer" against a server that does not speak TLS: the connection is made
/// without it. Every other mode, and every other failure, stays a failure.
@Suite("MongoDB TLS prefer")
struct MongoTLSFallbackTests {
    private func config(_ mode: TLSMode, username: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: "seed0", port: 27017, username: username, password: "secret", tlsMode: mode
        )
    }

    private final class Dials: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [String] = []
        var all: [String] { lock.lock(); defer { lock.unlock() }; return made }
        func record(_ host: String, _ port: Int, _ useTLS: Bool) {
            lock.lock(); made.append("\(host):\(port) \(useTLS ? "tls" : "plain")"); lock.unlock()
        }
    }

    private func failure(of client: MongoWireClient) async -> String? {
        do {
            try await client.connect()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test("Prefer connects without TLS when the server does not speak it")
    func preferFallsBack() async throws {
        let refused = MongoStubTransport(handlers: [helloHandler])
        refused.connectError = ServerWithoutTLS()
        let plain = MongoStubTransport(handlers: [helloHandler])
        let dials = Dials()
        let client = try MongoWireClient(config: config(.prefer), transport: refused, transportFactory: { host, port, useTLS in
            dials.record(host, port, useTLS)
            return plain
        })

        try await client.connect()

        #expect(dials.all == ["seed0:27017 plain"])
        #expect(refused.sentCommands.isEmpty)
        _ = try await client.runCommand(.object([("ping", .int(1))]), database: "admin")
        #expect(plain.sentCommands.count == 2)
    }

    @Test("A mode that requires TLS says that the server does not offer it", arguments: [TLSMode.require, .verifyCA, .verifyFull])
    func requiredTLSDoesNotFallBack(mode: TLSMode) async throws {
        let refused = MongoStubTransport(handlers: [helloHandler])
        refused.connectError = ServerWithoutTLS()
        let dials = Dials()
        let client = try MongoWireClient(config: config(mode), transport: refused, transportFactory: { host, port, useTLS in
            dials.record(host, port, useTLS)
            return MongoStubTransport(handlers: [helloHandler])
        })

        let message = try #require(await failure(of: client))

        #expect(dials.all.isEmpty)
        #expect(message.contains("does not offer TLS"), "\(message)")
        #expect(!message.contains("primary"), "\(message)")
    }

    @Test("Prefer does not fall back after a certificate error")
    func certificateErrorIsFinal() async throws {
        let rejected = MongoStubTransport(handlers: [helloHandler])
        rejected.connectError = NWError.tls(errSSLXCertChainInvalid)
        let dials = Dials()
        let client = try MongoWireClient(config: config(.prefer), transport: rejected, transportFactory: { host, port, useTLS in
            dials.record(host, port, useTLS)
            return MongoStubTransport(handlers: [helloHandler])
        })

        #expect(await failure(of: client) != nil)
        #expect(dials.all.isEmpty)
    }

    @Test("Prefer does not fall back after a login error")
    func loginErrorIsFinal() async throws {
        let overTLS = MongoStubTransport(handlers: [
            helloHandler, { _ in throw DataSourceError.queryFailed("Authentication failed.") },
        ])
        let dials = Dials()
        let client = try MongoWireClient(
            config: config(.prefer, username: "app"), transport: overTLS,
            transportFactory: { host, port, useTLS in
                dials.record(host, port, useTLS)
                return MongoStubTransport(handlers: [helloHandler])
            }
        )

        #expect(await failure(of: client) != nil)
        #expect(dials.all.isEmpty)
    }

    @Test("When the try without TLS fails too, both failures are named")
    func bothFailuresAreNamed() async throws {
        let refused = MongoStubTransport(handlers: [helloHandler])
        refused.connectError = ServerWithoutTLS()
        let plain = MongoStubTransport(handlers: [helloHandler])
        plain.connectError = DataSourceError.connectionFailed("reset by peer")
        let client = try MongoWireClient(config: config(.prefer), transport: refused, transportFactory: { _, _, _ in plain })

        let message = try #require(await failure(of: client))

        #expect(message.contains("TLS"), "\(message)")
        #expect(message.contains("reset by peer"), "\(message)")
    }

    // MARK: - What the socket reports

    /// A listener that reads the first bytes and closes, as mongod does with
    /// a TLS ClientHello when it runs without TLS.
    private func closingListener() async throws -> (listener: NWListener, port: Int) {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
                connection.cancel()
            }
        }
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield()
            case .failed, .cancelled: ready.continuation.finish()
            default: break
            }
        }
        listener.start(queue: .global())
        let isReady = try await within { await ready.stream.first { _ in true } != nil }
        try #require(isReady)
        return (listener, Int(try #require(listener.port?.rawValue)))
    }

    @Test("A server that closes on the ClientHello is one without TLS, known at once")
    func closedHandshakeIsAServerWithoutTLS() async throws {
        let (listener, port) = try await closingListener()
        defer { listener.cancel() }
        let transport = MongoSocketTransport(host: "127.0.0.1", port: port, useTLS: true)
        let started = ContinuousClock.now

        let failure: (any Error)? = try await within(.seconds(8)) {
            do {
                try await transport.connect()
                return nil
            } catch {
                return error
            }
        }
        await transport.close()

        #expect(failure is ServerWithoutTLS, "\(String(describing: failure))")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("A certificate that is not trusted is not a server without TLS")
    func untrustedCertificateIsNotAServerWithoutTLS() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "IP:127.0.0.1")
        let server = try await TestTLSServer(certPath: leaf.certPath, keyPath: leaf.keyPath)
        defer { server.stop() }
        // No CA file: the system roots do not know this authority.
        let transport = MongoSocketTransport(host: "127.0.0.1", port: server.port, useTLS: true)

        let failure: (any Error)? = try await within(.seconds(8)) {
            do {
                try await transport.connect()
                return nil
            } catch {
                return error
            }
        }
        await transport.close()

        #expect(failure != nil)
        #expect(!(failure is ServerWithoutTLS), "\(String(describing: failure))")
    }
}
