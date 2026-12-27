import BerryDriverTestKit
import Foundation
import Security
import Testing

@testable import BerryDriverKit

/// The certificate check of the drivers on Apple's TLS stack: URLSession
/// for Elasticsearch, Qdrant and DynamoDB, Network.framework for MongoDB.
@Suite("Server trust for Apple TLS drivers")
struct ServerTrustTests {
    private func config(
        host: String = "db.example.test", tlsMode: TLSMode, caCertPath: String? = nil
    ) -> ConnectionConfig {
        ConnectionConfig(driver: .elasticsearch, name: "es", host: host, port: 9200, tlsMode: tlsMode, caCertPath: caCertPath)
    }

    @Test("verify-full with a CA file accepts only that CA's certificate for the host")
    func verifyFullUsesOnlyTheCAFile() throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let trust = try #require(try ServerTrust.custom(for: config(tlsMode: .verifyFull, caCertPath: ca.caPath), dialedHost: "db.example.test"))
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:db.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:db.example.test")
        let misnamed = try ca.issue("misnamed", subjectAltName: "DNS:other.example.test")
        #expect(trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: leaf.certPath, dialedHost: "db.example.test")))
        #expect(!trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: foreign.certPath, dialedHost: "db.example.test")))
        #expect(!trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: misnamed.certPath, dialedHost: "db.example.test")))
    }

    @Test("verify-ca skips the name check but still checks the chain")
    func verifyCASkipsOnlyTheName() throws {
        let ca = try TestCertificateAuthority()
        let other = try TestCertificateAuthority()
        defer { ca.remove(); other.remove() }
        let trust = try #require(try ServerTrust.custom(for: config(tlsMode: .verifyCA, caCertPath: ca.caPath), dialedHost: "db.example.test"))
        #expect(trust.serverName == nil)
        let misnamed = try ca.issue("misnamed", subjectAltName: "DNS:other.example.test")
        let foreign = try other.issue("leaf", subjectAltName: "DNS:db.example.test")
        #expect(trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: misnamed.certPath, dialedHost: "db.example.test")))
        #expect(!trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: foreign.certPath, dialedHost: "db.example.test")))
    }

    @Test("Through an SSH tunnel a certificate for 127.0.0.1 does not pass for the profile's host")
    func tunnelRefusesLoopbackCertificate() throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let tunneled = config(tlsMode: .verifyFull, caCertPath: ca.caPath).replacingEndpoint(host: "127.0.0.1", port: 6000)
        let trust = try #require(try ServerTrust.custom(for: tunneled, dialedHost: "127.0.0.1"))
        #expect(trust.serverName == "db.example.test")
        let loopback = try ca.issue("loopback", subjectAltName: "IP:127.0.0.1")
        #expect(!trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: loopback.certPath, dialedHost: "127.0.0.1")))
    }

    /// `replacingEndpoint` keeps no name for an empty profile host, and
    /// the dialed 127.0.0.1 would then be the name a certificate must list.
    @Test("Through an SSH tunnel without the profile's host the name check fails instead of checking 127.0.0.1")
    func tunnelWithoutHostNameFails() throws {
        let tunneled = config(host: "", tlsMode: .verifyFull).replacingEndpoint(host: "127.0.0.1", port: 6000)
        #expect(throws: DriverError.self) { try ServerTrust.custom(for: tunneled, dialedHost: "127.0.0.1") }
        let verifyCA = config(host: "", tlsMode: .verifyCA).replacingEndpoint(host: "127.0.0.1", port: 6000)
        #expect(try ServerTrust.custom(for: verifyCA, dialedHost: "127.0.0.1")?.serverName == nil)
    }

    /// The other drivers get a port on 127.0.0.1, and these none.
    @Test("The drivers on SwiftNIO SSL reach an SSH tunnel through its Unix socket")
    func tunnelSocketDrivers() {
        func dials(_ tlsMode: TLSMode) -> [DriverID] {
            DriverID.allCases.filter { ConnectionConfig(driver: $0, name: "db", tlsMode: tlsMode).dialsTunnelSocket }
        }
        #expect(dials(.disable) == [.postgres, .mysql])
        #expect(dials(.verifyFull) == [.postgres, .mysql, .redis])
    }

    /// The tunnel is open before it shows whether the server has TLS.
    @Test("In the Automatic setting a tunnel to Redis has a port as well")
    func tunnelPortWhileTheServerIsNotKnown() {
        func needsPort(_ driver: DriverID, _ recognition: ServerRecognition?) -> Bool {
            var config = ConnectionConfig(driver: driver, name: "db", tlsMode: .verifyFull)
            config.recognition = recognition
            return config.needsTunnelPort
        }
        #expect(needsPort(.redis, .new) && !needsPort(.redis, nil))
        #expect(!needsPort(.postgres, .new) && !needsPort(.mysql, .new))
        #expect(needsPort(.sqlserver, .new) && needsPort(.sqlserver, nil))
    }

    @Test("The default evaluation stays where it already fits")
    func defaultWhereItFits() throws {
        #expect(try ServerTrust.custom(for: config(tlsMode: .verifyFull), dialedHost: "db.example.test") == nil)
        #expect(try ServerTrust.custom(for: config(tlsMode: .disable, caCertPath: "/nonexistent"), dialedHost: "db.example.test") == nil)
        // Like the SQL drivers, the modes that do not verify ignore the CA file.
        #expect(try ServerTrust.custom(for: config(tlsMode: .require, caCertPath: "/nonexistent"), dialedHost: "db.example.test") == nil)
        let verifyCA = try #require(try ServerTrust.custom(for: config(tlsMode: .verifyCA), dialedHost: "db.example.test"))
        #expect(verifyCA.serverName == nil)
        #expect(verifyCA.anchors == nil)
    }

    @Test("A CA file that cannot be read or holds no certificate fails the connection")
    func unusableCAFileFails() throws {
        #expect(throws: DriverError.self) {
            try ServerTrust.custom(for: config(tlsMode: .verifyFull, caCertPath: "/nonexistent/ca.pem"), dialedHost: "db.example.test")
        }
        let path = NSTemporaryDirectory() + "berry_empty_ca_\(UUID().uuidString).pem"
        try "not a certificate\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(throws: DriverError.self) {
            try ServerTrust.custom(for: config(tlsMode: .verifyFull, caCertPath: path), dialedHost: "db.example.test")
        }
    }

    @Test("Every certificate of a CA bundle is an anchor")
    func bundleLoadsEveryCertificate() throws {
        let first = try TestCertificateAuthority()
        let second = try TestCertificateAuthority()
        defer { first.remove(); second.remove() }
        let bundle = first.directory + "/bundle.pem"
        try (String(contentsOfFile: first.caPath, encoding: .utf8) + String(contentsOfFile: second.caPath, encoding: .utf8))
            .write(toFile: bundle, atomically: true, encoding: .utf8)
        let trust = try #require(try ServerTrust.custom(for: config(tlsMode: .verifyFull, caCertPath: bundle), dialedHost: "db.example.test"))
        #expect(trust.anchors?.count == 2)
        let leaf = try second.issue("leaf", subjectAltName: "DNS:db.example.test")
        #expect(trust.evaluate(try TestCertificateAuthority.serverTrust(leafPath: leaf.certPath, dialedHost: "db.example.test")))
    }
}
