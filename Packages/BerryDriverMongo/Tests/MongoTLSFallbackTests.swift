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

    /// A listener that reads at most `most` bytes and closes, as a server
    /// without TLS does with a ClientHello. With the whole ClientHello read
    /// the close arrives as an end of the stream; with a part of it left
    /// unread, the kernel resets the connection instead.
    private func closingListener(reading most: Int) async throws -> (listener: NWListener, port: Int) {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: most) { _, _, _, _ in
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

    /// How a TLS connect to a listener that reads at most `most` bytes of
    /// the ClientHello fails. The failure is the listener's answer and not
    /// the connect timeout, which is another error.
    private func handshakeFailure(reading most: Int) async throws -> (any Error)? {
        let (listener, port) = try await closingListener(reading: most)
        defer { listener.cancel() }
        let transport = MongoSocketTransport(host: "127.0.0.1", port: port, useTLS: true)
        let failure: (any Error)? = try await within {
            do {
                try await transport.connect()
                return nil
            } catch {
                return error
            }
        }
        await transport.close()
        return failure
    }

    @Test("A server that closes on the ClientHello is one without TLS")
    func closedHandshakeIsAServerWithoutTLS() async throws {
        let failure = try await handshakeFailure(reading: 16_384)

        #expect(failure is ServerWithoutTLS, "\(String(describing: failure))")
    }

    /// A reset also comes from a firewall in front of a server that speaks
    /// TLS, so it stays the error it is and "prefer" does not fall back.
    @Test("A connection reset during the handshake is not a server without TLS")
    func resetHandshakeIsNotAServerWithoutTLS() async throws {
        let failure = try await handshakeFailure(reading: 16)

        #expect(failure != nil)
        #expect(!(failure is ServerWithoutTLS), "\(String(describing: failure))")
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

        let failure: (any Error)? = try await within {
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
