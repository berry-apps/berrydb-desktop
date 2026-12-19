import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// A server whose greeting does not offer TLS. MySQLNIO 1.9.1 then logs in
/// over plaintext and reports success (MySQLConnectionHandler.swift,
/// `handleHandshake`). With `enforceTLS` set, MySQLNIO 1.10.0 fails the
/// handshake and closes the connection with a COM_QUIT, which carries no
/// credentials, so in every mode that requires TLS the server must never
/// see a login packet.
@Suite("MySQL modes that require TLS refuse a server without it")
struct MySQLRequiredTLSTests {
    private func connect(_ server: MySQLLoginStubServer, mode: TLSMode, caPath: String? = nil) async throws -> Result<Void, Error> {
        let config = ConnectionConfig(
            driver: .mysql, name: "mysql", host: "127.0.0.1", port: server.port,
            username: "berry", password: "secret", database: "berry", tlsMode: mode, caCertPath: caPath
        )
        return try await within { () -> Result<Void, Error> in
            do {
                let connection = try await MySQLDriverConnection(config: config)
                await connection.close()
                return .success(())
            } catch {
                return .failure(error)
            }
        }
    }

    @Test("Require, verify-ca and verify-full fail before the login when the server does not offer TLS",
          arguments: [TLSMode.require, .verifyCA, .verifyFull])
    func requiredModesFail(mode: TLSMode) async throws {
        let server = try await MySQLLoginStubServer()
        let outcome = try await connect(server, mode: mode)
        let logins = server.loginsReceived
        await server.stop()
        #expect(logins == 0, "\(mode) sent a login packet over plaintext")
        guard case .failure(let error) = outcome else {
            Issue.record("\(mode) connected to a server without TLS")
            return
        }
        guard case DriverError.connectionFailed(let message) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(message.contains("did not offer TLS"), "\(message)")
    }

    @Test("Prefer falls back to plaintext when the server does not offer TLS")
    func preferFallsBack() async throws {
        let server = try await MySQLLoginStubServer()
        let outcome = try await connect(server, mode: .prefer)
        let logins = server.loginsReceived
        await server.stop()
        if case .failure(let error) = outcome {
            Issue.record("prefer failed: \(error)")
        }
        #expect(logins == 1)
    }

    @Test("Require and verify-ca connect when the login went over TLS", arguments: [TLSMode.require, .verifyCA])
    func tlsLoginAccepted(mode: TLSMode) async throws {
        let ca = try TestCertificateAuthority()
        defer { ca.remove() }
        let leaf = try ca.issue("server", subjectAltName: "IP:127.0.0.1")
        let server = try await MySQLLoginStubServer(certPath: leaf.certPath, keyPath: leaf.keyPath)
        let outcome = try await connect(server, mode: mode, caPath: ca.caPath)
        if case .failure(let error) = outcome {
            await server.stop()
            Issue.record("\(mode) over TLS failed: \(error)")
            return
        }
        try await server.nextLogin()
        await server.stop()
    }
}
