import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// The sign-in to a server that is known by its certificate. Whether the
/// handshake completed is read on the server: nothing about the account is
/// sent before that.
@Suite("PostgreSQL known server")
struct PostgresKnownServerTests {
    private func config(_ server: TLSStubServer, _ known: [Data]) throws -> ConnectionConfig {
        let host = "db.example.test"
        let shown = try #require(ServerCertificate(chain: known, host: host))
        return ConnectionConfig(driver: .postgres, name: "pg", host: host, port: 5432, username: "berry", password: "secret")
            .replacingEndpoint(host: "127.0.0.1", port: server.port, socketPath: server.socketPath)
            .recognised(as: .trusted([shown.trusted]))
    }

    private func handshakeCompletes(showing shown: String, key: String, known: [Data]) async throws -> Bool {
        let server = try await TLSStubServer(certPath: shown, keyPath: key, prelude: .postgres)
        let config = try config(server, known)
        let connecting = Task { _ = try? await PostgresDriverConnection(config: config) }
        let completed = try await server.nextHandshakeCompleted()
        await server.stop()
        try await within { await connecting.value }
        return completed
    }

    @Test("The remembered certificate is accepted, though no authority vouches for it")
    func sameCertificate() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        // No name, and the authority is not shown.
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:other.example.test")
        let known = try TestCertificateAuthority.chain(leaf.certPath)

        // The driver gives a handshake ten seconds, which a machine that runs
        // thousands of tests at once can take. A refusal is one at each try.
        var completed = false
        for _ in 0..<3 where !completed {
            completed = try await handshakeCompletes(showing: leaf.certPath, key: leaf.keyPath, known: known)
        }
        #expect(completed)
    }

    @Test("Another certificate ends the handshake")
    func otherCertificate() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("leaf", subjectAltName: "DNS:db.example.test")
        let other = try ca.issue("other", subjectAltName: "DNS:db.example.test")
        let known = try TestCertificateAuthority.chain(leaf.certPath)

        #expect(try await !handshakeCompletes(showing: other.certPath, key: other.keyPath, known: known))
    }

    @Test("A server that no longer offers TLS hears nothing about the account")
    func withoutTLS() async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let shown = try #require(ServerCertificate(chain: try TestCertificateAuthority.chain(ca.caPath), host: "127.0.0.1"))
        for answer in ["N", "Sx"] {
            let server = try await PlainStubServer(answer: answer)
            defer { server.stop() }
            let config = ConnectionConfig(
                driver: .postgres, name: "pg", host: "127.0.0.1", port: server.port, username: "berry", password: "secret"
            ).recognised(as: .trusted([shown.trusted]))

            await #expect(throws: DriverError.self) {
                try await within { _ = try await PostgresDriverConnection(config: config) }
            }
            #expect(server.received.count == 8, "after \(answer)")
        }
    }
}
