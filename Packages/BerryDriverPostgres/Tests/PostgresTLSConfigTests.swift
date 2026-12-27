import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOSSL
import Testing

@testable import BerryDriverPostgres

/// TLS verification modes — pure config, no server needed.
@Suite("Postgres TLS config")
struct PostgresTLSConfigTests {
    @Test func verifyFullChecksTheHostname() {
        let tls = PostgresDriverConnection.verifyingTLS(mode: .verifyFull, caCertPath: nil)
        #expect(tls.certificateVerification == .fullVerification)
    }

    @Test func verifyCASkipsTheHostname() {
        let tls = PostgresDriverConnection.verifyingTLS(mode: .verifyCA, caCertPath: nil)
        #expect(tls.certificateVerification == .noHostnameVerification)
    }

    @Test func customCASetsAFileTrustRoot() {
        let custom = PostgresDriverConnection.verifyingTLS(mode: .verifyFull, caCertPath: "/tmp/ca.pem")
        if case .file(let path)? = custom.trustRoots {
            #expect(path == "/tmp/ca.pem")
        } else {
            Issue.record("a custom CA path should set a .file trust root")
        }
    }

 // mutual TLS: a real (openssl-generated) client cert + key load into
    // the certificate chain and private key.
    @Test func clientIdentityLoadsFromPEM() throws {
        let dir = NSTemporaryDirectory() + "berry_mtls_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        gen.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
            "-keyout", dir + "/client.key", "-out", dir + "/client.pem",
            "-subj", "/CN=berry-test",
        ]
        gen.standardOutput = FileHandle.nullDevice
        gen.standardError = FileHandle.nullDevice
        try gen.run()
        gen.waitUntilExit()
        try #require(gen.terminationStatus == 0)

        var tls = PostgresDriverConnection.verifyingTLS(mode: .verifyFull, caCertPath: nil)
        let config = ConnectionConfig(
            driver: .postgres, name: "t", host: "db",
            clientCertPath: dir + "/client.pem", clientKeyPath: dir + "/client.key"
        )
        try PostgresDriverConnection.applyClientIdentity(&tls, config: config)
        #expect(!tls.certificateChain.isEmpty)
        #expect(tls.privateKey != nil)
    }

    /// A server that is still sending a row does not answer a close.
    @Test("A connection that takes no long message does not wait long for the end of TLS", arguments: [TLSMode.prefer, .require, .verifyCA, .verifyFull])
    func closeOfALimitedConnectionIsShort(mode: TLSMode) throws {
        func timeouts(_ config: ConnectionConfig) throws -> [TimeAmount] {
            let opened = try PostgresDriverConnection.connectionConfiguration(for: config).tls.sslContext
            return [try #require(opened).configuration.shutdownTimeout, try PostgresKnownServer.tlsConfiguration(for: config).shutdownTimeout]
        }
        var config = ConnectionConfig(driver: .postgres, name: "pg", host: "db.example.test", port: 5432, tlsMode: mode)
        let usual = TLSConfiguration.makeClientConfiguration().shutdownTimeout
        #expect(try timeouts(config) == [usual, usual])

        config.longestMessage = 1_000

        #expect(try timeouts(config).allSatisfy { $0 > .zero && $0 <= .milliseconds(100) })
    }
}

/// The server name PostgresNIO sends and checks: through an SSH tunnel the
/// driver dials 127.0.0.1, and the certificate names the profile's host.
@Suite("Postgres TLS server name")
struct PostgresTLSServerNameTests {
    private func tunneled(host: String, tls: TLSMode) -> ConnectionConfig {
        ConnectionConfig(driver: .postgres, name: "pg", host: host, port: 5432, tlsMode: tls)
            .replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
    }

    @Test("Through a tunnel every TLS mode dials its socket and names the profile's host", arguments: [TLSMode.prefer, .require, .verifyCA, .verifyFull])
    func tunneledUsesProfileHost(mode: TLSMode) throws {
        let configuration = try PostgresDriverConnection.connectionConfiguration(for: tunneled(host: "db.example.test", tls: mode))
        #expect(configuration.options.tlsServerName == "db.example.test")
        #expect(configuration.unixSocketPath == "/tmp/bt/s")
    }

    @Test("Verify full through a tunnel without its socket fails before dialing")
    func tunneledWithoutSocketFails() {
        let config = ConnectionConfig(driver: .postgres, name: "pg", host: "db.example.test", port: 5432, tlsMode: .verifyFull)
            .replacingEndpoint(host: "127.0.0.1", port: 6000)
        #expect(throws: DriverError.self) { try PostgresDriverConnection.connectionConfiguration(for: config) }
    }

    @Test("Without TLS no server name is set")
    func disableHasNone() throws {
        let configuration = try PostgresDriverConnection.connectionConfiguration(for: tunneled(host: "db.example.test", tls: .disable))
        #expect(configuration.options.tlsServerName == nil)
    }

    @Test("A direct DNS host is its own server name")
    func directHost() throws {
        let config = ConnectionConfig(driver: .postgres, name: "pg", host: "db.example.test", tlsMode: .verifyFull)
        #expect(try PostgresDriverConnection.connectionConfiguration(for: config).options.tlsServerName == "db.example.test")
    }

    @Test("An IP host sends no server name")
    func ipHost() throws {
        let direct = ConnectionConfig(driver: .postgres, name: "pg", host: "10.0.0.5", tlsMode: .verifyFull)
        #expect(try PostgresDriverConnection.connectionConfiguration(for: direct).options.tlsServerName == nil)
        let viaTunnel = tunneled(host: "10.0.0.5", tls: .verifyCA)
        #expect(try PostgresDriverConnection.connectionConfiguration(for: viaTunnel).options.tlsServerName == nil)
    }

    @Test("Verify certificate for an IP host through a tunnel fails before dialing")
    func tunneledIPVerifyFullFails() {
        #expect(throws: DriverError.self) {
            try PostgresDriverConnection.connectionConfiguration(for: tunneled(host: "10.0.0.5", tls: .verifyFull))
        }
    }
}

/// Switching the database opens a new connection from the stored config.
/// Runs against a real PostgreSQL from `BERRYDB_TEST_POSTGRES`; skipped when
/// it is unset.
@Suite("Postgres database switch", .enabled(if: TestServer.postgres != nil))
struct PostgresSetDatabaseTests {
    @Test("Switching the database keeps the TLS settings and the tunnel's server name")
    func keepsTLSSettings() async throws {
        let server = try #require(TestServer.postgres)
        // Disable instead of the default Prefer, and a CA file that only a
        // verifying mode reads, so the test server needs no TLS.
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.example.test", port: 5432,
            username: server.username, password: server.password, database: server.database,
            tlsMode: .disable, caCertPath: "/nonexistent/ca.pem"
        ).replacingEndpoint(host: server.host, port: server.port)
        let connection = try await PostgresDriverConnection(config: config)
        try await connection.setDatabase(server.database ?? "postgres")
        let switched = await connection.config
        await connection.close()
        #expect(switched.tlsMode == .disable)
        #expect(switched.caCertPath == "/nonexistent/ca.pem")
        #expect(switched.tlsServerName == "db.example.test")
        #expect(switched.host == server.host)
        #expect(switched.port == server.port)
    }
}
