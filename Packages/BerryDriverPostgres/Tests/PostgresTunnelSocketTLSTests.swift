import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// Through an SSH tunnel the certificate must name the profile's host. A
/// stub server presents a certificate from the profile's CA. Acceptance is
/// read on the server side: the handshake completed, before any
/// credentials were sent. A refusal is read on the client side, because
/// SwiftNIO SSL checks the name only after BoringSSL has finished its part
/// of the handshake (NIOSSLHandler.swift, `doHandshakeStep`), so the server
/// may see a completed handshake either way.
@Suite("Postgres TLS through the SSH tunnel's socket")
struct PostgresTunnelSocketTLSTests {
    /// Whether the server completed the handshake, and with `clientError`
    /// the client's error. A client that accepted may not return soon: the
    /// stub closes the connection without answering the login.
    private func connect(subjectAltName: String, clientError: Bool = false) async throws -> (completed: Bool, error: String?) {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: subjectAltName)
        let server = try await TLSStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath, prelude: .postgres)
        let config = ConnectionConfig(
            driver: .postgres, name: "pg", host: "pg.example.test", port: 5432,
            username: "berry", password: "secret", database: "berry",
            tlsMode: .verifyFull, caCertPath: ca.caPath
        ).replacingEndpoint(host: "127.0.0.1", port: server.port, socketPath: server.socketPath)
        let failure = Task { () -> String? in
            do {
                _ = try await PostgresDriverConnection(config: config)
                return nil
            } catch {
                return String(describing: error)
            }
        }
        let completed = try await server.nextHandshakeCompleted()
        let error = clientError ? try? await within(.seconds(10)) { await failure.value } : nil
        await server.stop()
        return (completed, error ?? nil)
    }

    @Test("A certificate for 127.0.0.1 is refused for a profile host that is a DNS name")
    func loopbackCertificateRefused() async throws {
        let outcome = try await connect(subjectAltName: "IP:127.0.0.1", clientError: true)
        #expect(outcome.error?.contains("failedToValidateHostname") == true, "\(outcome)")
    }

    @Test("A certificate for the profile's host is accepted")
    func profileHostAccepted() async throws {
        #expect(try await connect(subjectAltName: "DNS:pg.example.test").completed)
    }
}
