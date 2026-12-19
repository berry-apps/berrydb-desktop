import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

/// MySQLNIO 1.10.0 bounds only the TCP connect, through SwiftNIO's
/// `ClientBootstrap`; nothing bounds the wait for the server's greeting or
/// the login after it (`MySQLConnection.connect`). A server that accepts the
/// socket and never greets therefore left the driver waiting forever. These
/// tests run against `MySQLLoginStubServer` with a deadline of 300 ms.
@Suite("MySQL connect deadline")
struct MySQLConnectTimeoutTests {
    private static let deadline = Duration.milliseconds(300)

    private func connect(_ server: MySQLLoginStubServer) async throws -> Result<Void, Error> {
        let config = ConnectionConfig(
            driver: .mysql, name: "mysql", host: "127.0.0.1", port: server.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        )
        // `hangLimit`, not a few seconds: `Deadline.swift` says why shorter
        // waits expired on CI. The message names the limit that ended the
        // connect, which shows the 300 ms deadline did, not the default.
        return try await within { () -> Result<Void, Error> in
            do {
                let connection = try await MySQLDriverConnection(config: config, connectTimeout: Self.deadline)
                // MySQLNIO asserts on deinit that its channel is closed.
                await connection.close()
                return .success(())
            } catch {
                return .failure(error)
            }
        }
    }

    private func expectTimedOut(_ outcome: Result<Void, Error>) {
        guard case .failure(let error) = outcome else {
            Issue.record("connected to a server that never finished the handshake")
            return
        }
        guard case DriverError.connectionFailed(let message) = error else {
            Issue.record("unexpected error: \(error)")
            return
        }
        #expect(message.contains("No answer from the MySQL server within \(Self.deadline)"), "\(message)")
    }

    @Test("A server that accepts the socket and never greets fails the connect at the deadline")
    func silentServerFailsAtTheDeadline() async throws {
        let server = try await MySQLLoginStubServer(greeting: .never)
        let outcome = try await connect(server)
        await server.stop()
        expectTimedOut(outcome)
    }

    /// The greeting comes after the deadline, so the connect goes on and
    /// logs in after the caller was told it failed. That connection must be
    /// closed, or its socket and server session stay open with no owner.
    @Test("A connect that completes after the deadline closes its connection")
    func lateConnectionIsClosed() async throws {
        let server = try await MySQLLoginStubServer(greeting: .after(.seconds(2)))
        let outcome = try await connect(server)
        expectTimedOut(outcome)
        do {
            try await server.nextLogin()
            try await server.nextDisconnect()
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }
}
