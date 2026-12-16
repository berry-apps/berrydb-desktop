import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// Through an SSH tunnel the certificate must name the profile's host. A
/// stub server presents a certificate from the profile's CA and reports
/// whether the driver completed the TLS handshake with it, which happens
/// before any credentials are sent.
@Suite("Postgres TLS through the SSH tunnel's socket")
struct PostgresTunnelSocketTLSTests {
    private func handshakeCompleted(subjectAltName: String) async throws -> Bool {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: subjectAltName)
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .postgres)
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "pg.example.test", port: 5432,
            username: "berry", password: "secret", database: "berry",
            tlsMode: .verifyFull, caCertPath: ca.caPath
        ).replacingEndpoint(host: "127.0.0.1", port: server.port, socketPath: server.socketPath)
        let connecting = Task { _ = try? await PostgresDriverConnection(config: config) }
        let completed = try await server.nextHandshakeCompleted()
        connecting.cancel()
        await server.stop()
        return completed
    }

    @Test("A certificate for 127.0.0.1 is refused for a profile host that is a DNS name")
    func loopbackCertificateRefused() async throws {
        #expect(try await !handshakeCompleted(subjectAltName: "IP:127.0.0.1"))
    }

    @Test("A certificate for the profile's host is accepted")
    func profileHostAccepted() async throws {
        #expect(try await handshakeCompleted(subjectAltName: "DNS:pg.example.test"))
    }
}
