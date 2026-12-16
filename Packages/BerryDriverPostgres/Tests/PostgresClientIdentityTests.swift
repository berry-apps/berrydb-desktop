import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOSSL
import Testing

@testable import BerryDriverPostgres

/// A client certificate and key set on the profile either load or fail the
/// connection with the file and the reason. Pure config, no server needed.
@Suite("Postgres client identity")
struct PostgresClientIdentityTests {
    static let tlsModes: [TLSMode] = [.prefer, .require, .verifyCA, .verifyFull]

    private func config(_ mode: TLSMode, cert: String?, key: String?) -> ConnectionConfig {
        ConnectionConfig(
            driver: .postgres, name: "pg", host: "db.example.test", tlsMode: mode,
            clientCertPath: cert, clientKeyPath: key
        )
    }

    /// The `connectionFailed` detail the TLS setup throws, or nil when it
    /// throws nothing.
    private func failure(_ config: ConnectionConfig) throws -> String? {
        do {
            _ = try PostgresDriverConnection.connectionConfiguration(for: config)
            return nil
        } catch DriverError.connectionFailed(let detail) {
            return detail
        }
    }

    @Test("A missing client certificate fails and names the file", arguments: tlsModes)
    func missingCertificate(mode: TLSMode) throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let missing = ca.directory + "/missing.pem"
        let detail = try #require(try failure(config(mode, cert: missing, key: identity.keyPath)))
        #expect(detail.contains("client certificate"))
        #expect(detail.contains(missing))
    }

    @Test("A client certificate file with no PEM certificate fails and names the file",
          arguments: ["not a certificate\n", ""])
    func unparsableCertificate(contents: String) throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let bogus = ca.directory + "/bogus.pem"
        try contents.write(toFile: bogus, atomically: true, encoding: .utf8)
        let detail = try #require(try failure(config(.verifyFull, cert: bogus, key: identity.keyPath)))
        #expect(detail.contains("client certificate"))
        #expect(detail.contains(bogus))
    }

    @Test("A missing client key fails and names the file", arguments: tlsModes)
    func missingKey(mode: TLSMode) throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let missing = ca.directory + "/missing.key"
        let detail = try #require(try failure(config(mode, cert: identity.certPath, key: missing)))
        #expect(detail.contains("client key"))
        #expect(detail.contains(missing))
    }

    @Test("A client key file with no usable PEM key fails and names the file")
    func unparsableKey() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let bogus = ca.directory + "/bogus.key"
        try "not a key\n".write(toFile: bogus, atomically: true, encoding: .utf8)
        let detail = try #require(try failure(config(.require, cert: identity.certPath, key: bogus)))
        #expect(detail.contains("client key"))
        #expect(detail.contains(bogus))
    }

    @Test("A passphrase-protected client key fails and names the file")
    func encryptedKey() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let encrypted = ca.directory + "/encrypted.key"
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = ["pkey", "-in", identity.keyPath, "-out", encrypted, "-aes256", "-passout", "pass:secret"]
        openssl.standardOutput = FileHandle.nullDevice
        openssl.standardError = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        try #require(openssl.terminationStatus == 0)
        let detail = try #require(try failure(config(.require, cert: identity.certPath, key: encrypted)))
        #expect(detail.contains("client key"))
        #expect(detail.contains(encrypted))
        #expect(detail.contains("passphrase"))
    }

    @Test("A readable client certificate and key attach, and every TLS mode builds a configuration", arguments: tlsModes)
    func validIdentityLoads(mode: TLSMode) throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let config = config(mode, cert: identity.certPath, key: identity.keyPath)
        _ = try PostgresDriverConnection.connectionConfiguration(for: config)
        var tls = TLSConfiguration.makeClientConfiguration()
        try PostgresDriverConnection.applyClientIdentity(&tls, config: config)
        #expect(tls.certificateChain.count == 1)
        #expect(tls.privateKey != nil)
    }

    @Test("Without a client identity nothing attaches, and every TLS mode builds a configuration", arguments: tlsModes)
    func noIdentity(mode: TLSMode) throws {
        let config = config(mode, cert: nil, key: nil)
        _ = try PostgresDriverConnection.connectionConfiguration(for: config)
        var tls = TLSConfiguration.makeClientConfiguration()
        try PostgresDriverConnection.applyClientIdentity(&tls, config: config)
        #expect(tls.certificateChain.isEmpty)
        #expect(tls.privateKey == nil)
    }

    @Test("With TLS off the client identity files are not read")
    func disabledIgnoresFiles() throws {
        _ = try PostgresDriverConnection.connectionConfiguration(
            for: config(.disable, cert: "/nonexistent/client.pem", key: "/nonexistent/client.key")
        )
    }

    @Test("Opening a connection with a missing client certificate fails before dialing")
    func connectFailsBeforeDialing() async throws {
        let missing = NSTemporaryDirectory() + "berry_missing_\(UUID().uuidString).pem"
        do {
            _ = try await PostgresDriverConnection(config: config(.require, cert: missing, key: missing))
            Issue.record("the connection should fail")
        } catch DriverError.connectionFailed(let detail) {
            #expect(detail.hasPrefix("Could not read the client certificate file \(missing)"))
        }
    }
}
