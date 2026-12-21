import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// A login with a password longer than 20 bytes and TLS off, against the
/// MySQL server from `BERRYDB_TEST_MYSQL`, whose default authentication
/// plugin is caching_sha2_password.
///
/// The server checks a password it has not cached with full
/// authentication; without TLS the client XORs the password with the
/// greeting's 20-byte nonce and encrypts it with the server's RSA key.
/// MySQLNIO before 1.9.3 kept the NUL that ends the nonce as a 21st byte, so
/// the XOR went wrong past the 20th byte of the password and the server
/// refused the login (https://github.com/vapor/mysql-nio/pull/127). The
/// second connection takes the cached path with the same password.
@Suite("MySQL login with a password longer than the nonce", .serialized, .enabled(if: TestServer.mysql != nil))
struct MySQLLongPasswordTests {
    private static func execute(_ sql: String, on connection: MySQLDriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    @Test func plaintextLoginWithALongPassword() async throws {
        let server = try #require(TestServer.mysql)
        let admin = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "admin", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let user = "berry_long_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let password = String(repeating: "berry-password-", count: 3)
        var failure: (any Error)?
        do {
            try await Self.execute(
                "CREATE USER '\(user)'@'%' IDENTIFIED WITH caching_sha2_password BY '\(password)'", on: admin
            )
            for attempt in ["full", "cached"] {
                let connection = try await MySQLDriverConnection(config: ConnectionConfig(
                    driver: .mysql, name: "long-password", host: server.host, port: server.port,
                    username: user, password: password, tlsMode: .disable
                ))
                var rows: [[BerryValue]] = []
                do {
                    for try await event in connection.execute("SELECT CURRENT_USER()") {
                        if case .rows(let batch) = event { rows += batch }
                    }
                } catch {
                    // MySQLNIO asserts on deinit that its channel is closed.
                    await connection.close()
                    throw error
                }
                await connection.close()
                #expect(rows.first?.first?.displayString == "\(user)@%", "\(attempt) authentication")
            }
        } catch {
            failure = error
        }
        try? await Self.execute("DROP USER IF EXISTS '\(user)'@'%'", on: admin)
        await admin.close()
        if let failure { throw failure }
    }
}
