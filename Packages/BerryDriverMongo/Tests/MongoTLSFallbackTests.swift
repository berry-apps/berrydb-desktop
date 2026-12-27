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
    private func config(
        _ mode: TLSMode, host: String = "seed0", username: String? = nil, moreSeeds: [String]? = nil,
        throughSSHTunnel: Bool = false
    ) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mongodb, name: "test", host: host, port: 27017, username: username, password: "secret",
            tlsMode: mode, additionalHosts: moreSeeds, throughSSHTunnel: throughSSHTunnel
        )
    }

    /// A transport whose connect fails the way `failure` says.
    private func failing(_ failure: any Error) -> MongoStubTransport {
        let transport = MongoStubTransport(handlers: [helloHandler])
        transport.connectError = failure
        return transport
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
        #expect(refused.closeCount == 1)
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

    // MARK: - With an account

    @Test("With an account, nothing is sent to a server on the network that does not speak TLS")
    func noSignInWithoutTLS() async throws {
        let refused = failing(ServerWithoutTLS())
        let dials = Dials()
        let client = try MongoWireClient(
            config: config(.prefer, username: "app"), transport: refused,
            transportFactory: { host, port, useTLS in
                dials.record(host, port, useTLS)
                return MongoStubTransport(handlers: [helloHandler])
            }
        )

        let message = try #require(await failure(of: client))

        #expect(dials.all.isEmpty)
        #expect(refused.sentCommands.isEmpty)
        #expect(message.contains("did not sign in"), "\(message)")
        #expect(message.contains("“Off”"), "\(message)")
    }

    @Test("A connection saved before servers were remembered still signs in without TLS")
    func savedBefore() async throws {
        let plain = MongoStubTransport(handlers: [
            helloHandler, { _ in throw DataSourceError.queryFailed("Authentication failed.") },
        ])
        var config = config(.prefer, username: "app")
        config.recognition = .earlier
        let client = try MongoWireClient(
            config: config, transport: failing(ServerWithoutTLS()), transportFactory: { _, _, _ in plain })

        let message = try #require(await failure(of: client))

        #expect(message.contains("Authentication failed."), "\(message)")
    }

    /// The seed speaks TLS and names a primary that does not.
    @Test("With an account, nothing is sent to a named primary that does not speak TLS")
    func noSignInAtAPrimaryWithoutTLS() async throws {
        let seed = MongoStubTransport(handlers: [{ _ in
            okReply([("isWritablePrimary", .bool(false)), ("primary", .string("primary0:27018"))])
        }])
        let dials = Dials()
        let client = try MongoWireClient(
            config: config(.prefer, username: "app"), transport: seed,
            transportFactory: { host, port, useTLS in
                dials.record(host, port, useTLS)
                return self.failing(ServerWithoutTLS())
            }
        )

        #expect(await failure(of: client) != nil)
        #expect(dials.all == ["primary0:27018 tls"])
    }

    /// The second command is the first of the sign-in; the stub ends it.
    @Test("On this Mac and through an SSH tunnel the sign-in goes on without TLS", arguments: [
        ("localhost", false), ("127.0.0.1", false), ("::1", false), ("127.0.0.1", true),
    ])
    func signInWithoutANetwork(host: String, throughSSHTunnel: Bool) async throws {
        let plain = MongoStubTransport(handlers: [
            helloHandler, { _ in throw DataSourceError.queryFailed("Authentication failed.") },
        ])
        let client = try MongoWireClient(
            config: config(.prefer, host: host, username: "app", throughSSHTunnel: throughSSHTunnel),
            transport: failing(ServerWithoutTLS()), transportFactory: { _, _, _ in plain }
        )

        let message = try #require(await failure(of: client))

        #expect(message.contains("Authentication failed."), "\(message)")
        #expect(plain.sentCommands.count == 2)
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
        #expect(plain.closeCount == 1)
    }

    // MARK: - More than one host

    /// A replica set gets TLS member by member, so a seed without it says
    /// nothing about the primary it names.
    @Test("The primary a seed without TLS names is asked for TLS first")
    func theNamedPrimaryIsAskedForTLS() async throws {
        let dials = Dials()
        let client = try MongoWireClient(
            config: config(.prefer), transport: failing(ServerWithoutTLS()),
            transportFactory: { host, port, useTLS in
                dials.record(host, port, useTLS)
                return MongoStubTransport(handlers: [{ _ in
                    host == "seed0"
                        ? okReply([("isWritablePrimary", .bool(false)), ("primary", .string("primary0:27018"))])
                        : okReply([("isWritablePrimary", .bool(true))])
                }])
            }
        )

        try await client.connect()

        #expect(dials.all == ["seed0:27017 plain", "primary0:27018 tls"])
    }

    @Test("The next seed is asked for TLS first")
    func theNextSeedIsAskedForTLS() async throws {
        let dials = Dials()
        let client = try MongoWireClient(
            config: config(.prefer, moreSeeds: ["seed1:27017"]), transport: failing(ServerWithoutTLS()),
            transportFactory: { host, port, useTLS in
                dials.record(host, port, useTLS)
                return host == "seed0"
                    ? self.failing(DataSourceError.connectionFailed("reset by peer"))
                    : MongoStubTransport(handlers: [helloHandler])
            }
        )

        try await client.connect()

        #expect(dials.all == ["seed0:27017 plain", "seed1:27017 tls"])
    }

    /// The sentence advises to change the TLS mode, which is wrong advice
    /// when another seed failed for a reason of its own.
    @Test("One seed without TLS does not hide what the other seed failed with", arguments: [true, false])
    func anotherSeedsFailureIsKept(withoutTLSFirst: Bool) async throws {
        let withoutTLS = failing(ServerWithoutTLS())
        let other = failing(DataSourceError.connectionFailed("certificate refused"))
        let client = try MongoWireClient(
            config: config(.require, moreSeeds: ["seed1:27017"]), transport: withoutTLSFirst ? withoutTLS : other,
            transportFactory: { _, _, _ in withoutTLSFirst ? other : withoutTLS }
        )

        let message = try #require(await failure(of: client))

        #expect(!message.contains("change the TLS mode"), "\(message)")
        #expect(message.contains("primary among seed hosts"), "\(message)")
        #expect(message.contains(withoutTLSFirst ? "certificate refused" : "seed1:27017 closed the TLS handshake"), "\(message)")
    }

    @Test("A host that is down does not hide that another one has no TLS", arguments: [true, false])
    func theRefusedSignInIsNamed(withoutTLSFirst: Bool) async throws {
        let withoutTLS = failing(ServerWithoutTLS())
        let down = failing(DataSourceError.connectionFailed("timed out"))
        let client = try MongoWireClient(
            config: config(.prefer, username: "app", moreSeeds: ["seed1:27017"]),
            transport: withoutTLSFirst ? withoutTLS : down,
            transportFactory: { _, _, _ in withoutTLSFirst ? down : withoutTLS }
        )

        let message = try #require(await failure(of: client))

        #expect(message.contains("“Off”"), "\(message)")
    }

    /// The local end of an SSH tunnel accepts before the tunnel has reached
    /// its target, and closes when it cannot: the same end of the stream as
    /// from a server without TLS.
    @Test("Through an SSH tunnel a closed handshake is not put down to the server alone")
    func throughATunnelTheClosedHandshakeHasTwoReasons() async throws {
        let client = try MongoWireClient(
            config: config(.require, throughSSHTunnel: true), transport: failing(ServerWithoutTLS())
        )

        let message = try #require(await failure(of: client))

        #expect(!message.contains("change the TLS mode"), "\(message)")
        #expect(message.contains("SSH server could not reach it"), "\(message)")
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
