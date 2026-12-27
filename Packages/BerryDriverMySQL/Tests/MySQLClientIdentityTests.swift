import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOCore
import NIOSSL
import Testing

@testable import BerryDriverMySQL

/// A client certificate and key set on the profile either load or fail the
/// connection with the file and the reason. Pure config, no server needed.
@Suite("MySQL client identity")
struct MySQLClientIdentityTests {
    static let tlsModes: [TLSMode] = [.prefer, .require, .verifyCA, .verifyFull]

    private func config(_ mode: TLSMode, cert: String?, key: String?) -> ConnectionConfig {
        ConnectionConfig(
            driver: .mysql, name: "my", host: "db.example.test", tlsMode: mode,
            clientCertPath: cert, clientKeyPath: key
        )
    }

    /// The `connectionFailed` detail the TLS setup throws, or nil when it
    /// throws nothing.
    private func failure(_ config: ConnectionConfig) throws -> String? {
        do {
            _ = try MySQLDriverConnection.tlsConfiguration(for: config)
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

    @Test("A readable client certificate and key load into every TLS mode", arguments: tlsModes)
    func validIdentityLoads(mode: TLSMode) throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let identity = try ca.issue("client", subjectAltName: "DNS:client.example.test")
        let tls = try #require(try MySQLDriverConnection.tlsConfiguration(
            for: config(mode, cert: identity.certPath, key: identity.keyPath)
        ))
        #expect(tls.certificateChain.count == 1)
        #expect(tls.privateKey != nil)
    }

    @Test("Without a client identity TLS carries no certificate", arguments: tlsModes)
    func noIdentity(mode: TLSMode) throws {
        let tls = try #require(try MySQLDriverConnection.tlsConfiguration(for: config(mode, cert: nil, key: nil)))
        #expect(tls.certificateChain.isEmpty)
        #expect(tls.privateKey == nil)
    }

    /// A server that is still sending a row does not answer a close.
    @Test("A connection that takes no long message does not wait long for the end of TLS", arguments: tlsModes)
    func closeOfALimitedConnectionIsShort(mode: TLSMode) throws {
        var limited = config(mode, cert: nil, key: nil)
        let ordinary = try #require(try MySQLDriverConnection.tlsConfiguration(for: limited))
        limited.longestMessage = 1_000
        let short = try #require(try MySQLDriverConnection.tlsConfiguration(for: limited))

        #expect(ordinary.shutdownTimeout == TLSConfiguration.makeClientConfiguration().shutdownTimeout)
        #expect(short.shutdownTimeout > .zero && short.shutdownTimeout <= .milliseconds(100))
    }

    @Test("With TLS off the client identity files are not read")
    func disabledIgnoresFiles() throws {
        let tls = try MySQLDriverConnection.tlsConfiguration(
            for: config(.disable, cert: "/nonexistent/client.pem", key: "/nonexistent/client.key")
        )
        #expect(tls == nil)
    }

    @Test("Opening a connection with a missing client certificate fails before dialing")
    func connectFailsBeforeDialing() async throws {
        let missing = NSTemporaryDirectory() + "berry_missing_\(UUID().uuidString).pem"
        do {
            _ = try await MySQLDriverConnection(config: config(.require, cert: missing, key: missing))
            Issue.record("the connection should fail")
        } catch DriverError.connectionFailed(let detail) {
            #expect(detail.hasPrefix("Could not read the client certificate file \(missing)"))
        }
    }
}
