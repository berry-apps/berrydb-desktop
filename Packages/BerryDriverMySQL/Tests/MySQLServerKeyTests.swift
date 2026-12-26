import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// Without TLS, caching_sha2_password encrypts the password with an RSA key
/// that the server sends as PEM text.
@Suite("MySQL sign-in with a server key that is no RSA key")
struct MySQLServerKeyTests {
    /// A P-256 key: well-formed, and of another kind.
    private static let ellipticKey = """
    -----BEGIN PUBLIC KEY-----
    MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEwSzkf+Vvym10R1Hck6rdmzf6CROs
    U1u4cctOimzCbcpRQhm+ZN6knbWli6wdKs3zr5uH8ylQtiLkZPZgbejsWg==
    -----END PUBLIC KEY-----
    """

    @Test("Ends with an error and leaves the app running", arguments: [ellipticKey, "", "no key"])
    func otherKeys(key: String) async throws {
        let server = try await MySQLLoginStubServer(publicKeyPEM: key)
        let config = ConnectionConfig(
            driver: .mysql, name: "mysql", host: "127.0.0.1", port: server.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        )
        // More than once, so that memory freed too often shows.
        for _ in 0..<20 {
            await #expect(throws: DriverError.self) {
                try await within { await (try MySQLDriverConnection(config: config)).close() }
            }
        }
        #expect(server.loginsReceived == 20)
        await server.stop()
    }
}
