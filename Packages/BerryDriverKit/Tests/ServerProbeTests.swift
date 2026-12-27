import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverKit

/// The check of a server before the sign-in, against servers that speak only
/// the start of each protocol.
@Suite("Server check before the sign-in", .serialized)
struct ServerProbeTests {
    private func offer(_ driver: DriverID, port: Int) async throws -> ServerOffer {
        let config = ConnectionConfig(
            driver: driver, name: "db", host: "127.0.0.1", port: port, username: "berry", password: "secret", database: "shop",
            throughSSHTunnel: true, tlsServerName: "db.example.test")
        let probe = try #require(ServerProbe(config))
        return try await within { try await probe.offer() }
    }

    @Test("The certificate arrives, and the handshake does not complete", arguments: [
        (DriverID.postgres, TLSStubServer.Prelude.postgres), (.mysql, .mysql), (.mongodb, .none), (.elasticsearch, .none),
        (.qdrant, .none), (.dynamodb, .none),
    ])
    func certificate(driver: DriverID, prelude: TLSStubServer.Prelude) async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.withAuthority(ca.issue("leaf", subjectAltName: "DNS:db.example.test"))
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: prelude)

        let offer = try await offer(driver, port: server.port)
        let completed = try await server.nextHandshakeCompleted()
        await server.stop()

        #expect(offer == .certificate(try TestCertificateAuthority.chain(String(leaf.certPath.dropLast(6)), ca.caPath)))
        #expect(!completed)
    }

    /// The tunnel then has no port on 127.0.0.1.
    @Test("Through an SSH tunnel the check dials the socket where the driver does", arguments: [
        (DriverID.postgres, TLSStubServer.Prelude.postgres), (.mysql, .mysql), (.redis, .none),
    ])
    func tunnelSocket(driver: DriverID, prelude: TLSStubServer.Prelude) async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:db.example.test")
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: prelude)
        var config = ConnectionConfig(driver: driver, name: "db", host: "db.example.test", port: 5432)
        config.recognition = .new
        let dialed = config.replacingEndpoint(host: "127.0.0.1", port: 0, socketPath: server.socketPath)
        let probe = try #require(ServerProbe(dialed))

        let offer = try await within { try await probe.offer() }
        await server.stop()

        #expect(offer == .certificate(try TestCertificateAuthority.chain(leaf.certPath)))
        #expect(probe.checkedName == "db.example.test" && probe.shownPort == 5432)
    }

    @Test("A server without TLS is recognised, and hears nothing about the account", arguments: [
        (DriverID.postgres, "N"), (.redis, "-NOAUTH Authentication required.\r\n"),
        (.elasticsearch, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"), (.mongodb, nil),
    ] as [(DriverID, String?)])
    func withoutTLS(driver: DriverID, answer: String?) async throws {
        let server = try await (driver == .mongodb ? PlainStubServer.mongoDB() : PlainStubServer(answer: answer))
        defer { server.stop() }

        #expect(try await offer(driver, port: server.port) == .withoutTLS)

        let sent = String(decoding: server.received, as: UTF8.self)
        for secret in ["berry", "secret", "shop"] { #expect(!sent.contains(secret)) }
    }

    /// The end of an SSH tunnel and a load balancer close like that when they
    /// reach no server.
    @Test("A port that only closes is no server without TLS", arguments: [
        DriverID.redis, .mongodb, .elasticsearch, .qdrant, .dynamodb,
    ])
    func onlyCloses(driver: DriverID) async throws {
        let server = try await PlainStubServer(answer: nil)
        defer { server.stop() }

        await #expect(throws: DriverError.self) { try await offer(driver, port: server.port) }
    }

    /// The handshake fails here for a reason of its own.
    @Test("A server that also speaks TLS is not taken for one without it", arguments: [DriverID.redis, .mongodb, .elasticsearch])
    func speaksBoth(driver: DriverID) async throws {
        let plain: [UInt8] = driver == .mongodb
            ? [16, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0, 0, 0xDD, 7, 0, 0]
            : Array((driver == .redis ? "+PONG\r\n" : "HTTP/1.1 200 OK\r\n\r\n").utf8)
        // A handshake_failure alert.
        let alert: [UInt8] = [0x15, 3, 1, 0, 2, 2, 40]
        let server = try await PlainStubServer(greeting: "") { $0.first == 0x16 ? alert : plain }
        defer { server.stop() }

        await #expect(throws: DriverError.self) { try await offer(driver, port: server.port) }
    }

    @Test("A web server that refuses a plain request counts by its answer to TLS", arguments: [true, false])
    func webServerRefusesPlain(speaksTLS: Bool) async throws {
        let refusal = Array("HTTP/1.1 400 Bad Request\r\n\r\n".utf8)
        let alert: [UInt8] = [0x15, 3, 1, 0, 2, 2, 40]
        let server = try await PlainStubServer(greeting: "") { $0.first == 0x16 && speaksTLS ? alert : refusal }
        defer { server.stop() }

        let offer = try? await offer(.elasticsearch, port: server.port)
        let expected: ServerOffer? = speaksTLS ? nil : .withoutTLS
        #expect(offer == expected)
    }

    @Test("The hello and its padding have the lengths they name")
    func clientHello() {
        let hello = Array(ServerProbe.clientHello)
        #expect(hello.count == 5 + 0x010A)
        #expect(Array(hello.prefix(9)) == [0x16, 3, 1, 1, 0x0A, 1, 0, 1, 6])
        #expect(ServerProbe.mongoHello.first == UInt8(ServerProbe.mongoHello.count))
    }

    @Test("An address in brackets is dialed and checked without them")
    func brackets() throws {
        let config = ConnectionConfig(driver: .postgres, name: "db", host: "[::1]", port: 5432)
        let probe = try #require(ServerProbe(config))
        #expect(probe.checkedName == "::1")
        #expect(config.isNearServer)
    }

    @Test("What was found lets go of the connection")
    func releases() {
        final class Held: Sendable {}
        let found = ServerProbe.Found()
        weak var held: Held?
        do {
            let object = Held()
            held = object
            found.whenSet { _ = object }
        }
        #expect(held != nil)
        found.set(.withoutTLS)
        #expect(held == nil)
    }

    @Test("A MySQL server whose greeting offers no TLS gets no answer")
    func mysqlWithoutTLS() async throws {
        let server = try await MySQLLoginStubServer()
        let offer = try await offer(.mysql, port: server.port)
        let logins = server.loginsReceived
        await server.stop()

        #expect(offer == .withoutTLS)
        #expect(logins == 0)
    }

    @Test("Another program behind the port is no server without TLS", arguments: [DriverID.postgres, .mysql, .sqlserver])
    func otherProgram(driver: DriverID) async throws {
        let text = "SSH-2.0-OpenSSH_9.9\r\nSSH-2.0-OpenSSH_9.9\r\n"
        let server = try await PlainStubServer(greeting: driver == .mysql ? text : "", answer: text)
        defer { server.stop() }

        await #expect(throws: DriverError.self) { try await offer(driver, port: server.port) }
    }

    @Test("A server that never answers ends the check")
    func silence() async throws {
        let server = try await PlainStubServer(answer: "")
        defer { server.stop() }
        let probe = ServerProbe(engine: .mysql, host: "127.0.0.1", port: server.port, name: "127.0.0.1", limit: .milliseconds(200))

        await #expect(throws: DriverError.self) { try await within { try await probe.offer() } }
    }
}
