import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// The ways a SQL Server refuses a login or ends a session, on every server
/// of `TestServer.sqlServerFamily`. `SQLServerLostConnectionTests` covers what
/// needs no server.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server lost connection", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerLostConnectionServerTests {
    private static func connect(
        to server: TestServer, password: String? = nil, database: String? = nil
    ) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: password ?? server.password, database: database ?? server.database
        ))
    }

    private static func sessionID(_ connection: SQLServerConnection) async throws -> Int64 {
        let row = try await SQLServerRepro.run(connection, "SELECT CONVERT(INT, @@SPID)").rows.first
        guard case .int(let id)? = row?.first else { throw ConformanceFailure("@@SPID returned \(String(describing: row))") }
        return id
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aWrongPasswordGivesTheServersReason(server: TestServer) async throws {
        do {
            let connection = try await Self.connect(to: server, password: "not the password")
            await connection.close()
            Issue.record("the server accepted a wrong password")
        } catch DriverError.connectionFailed(let reason) {
            // Error 18456, "Login failed for user '%.*ls'.%.*ls".
            #expect(reason.contains("Login failed for user '\(server.username)'"))
        }
        // The process goes on, and so does the driver.
        let connection = try await Self.connect(to: server)
        #expect(await connection.ping())
        await connection.close()
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aKilledSessionIsALostConnection(server: TestServer) async throws {
        let observer = try await Self.connect(to: server)
        var failure: (any Error)?
        do {
            let victim = try await Self.connect(to: server)
            let session = try await Self.sessionID(victim)
            _ = try await SQLServerRepro.run(observer, "KILL \(session)")
            try await Self.expectLost(victim, session: session, observer: observer, "KILL on \(server.label)")
        } catch {
            failure = error
        }
        #expect(await observer.ping())
        await observer.close()
        if let failure { throw failure }
    }

    /// The server ends the answer with the reason, error 596 of severity 21,
    /// and closes the connection after it. The rows that arrived must not look
    /// like all of them. Both connections are open before the long statement
    /// starts, since it can block its thread until it ends.
    @Test(.timeLimit(.minutes(2)), arguments: TestServer.sqlServerFamily, [
        "WAITFOR DELAY '00:00:30'",
        "SELECT a.object_id FROM sys.all_objects a CROSS JOIN sys.all_objects b CROSS JOIN sys.all_objects c",
    ])
    func aSessionKilledDuringAStatementIsALostConnection(server: TestServer, statement: String) async throws {
        let observer = try await Self.connect(to: server)
        let victim = try await Self.connect(to: server)
        let session = try await Self.sessionID(victim)
        let running = Task { for try await _ in victim.execute(statement) {} }
        let requests = "SELECT COUNT(*) FROM sys.dm_exec_requests WHERE session_id = \(session)"
        try await within(.seconds(20)) {
            while try await SQLServerRepro.run(observer, requests).rows != [[.int(1)]] {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        _ = try await SQLServerRepro.run(observer, "KILL \(session)")
        do {
            try await running.value
            Issue.record("the statement of a killed session worked")
        } catch DriverError.connectionLost(let reason) {
            print("SQLServerLostConnectionServerTests KILL during \(statement.prefix(7)) on \(server.label): \(reason)")
            #expect(!reason.isEmpty && !reason.hasPrefix("Unknown"))
        }
        await Self.expectRefused(victim)
        await victim.close()
        #expect(await observer.ping())
        await observer.close()
    }

    /// What an administrator does before a restore: it ends every session
    /// that uses the database.
    @Test(arguments: TestServer.sqlServerFamily)
    func singleUserFromAnotherSessionIsALostConnection(server: TestServer) async throws {
        let observer = try await Self.connect(to: server)
        let database = "berry_single_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            _ = try await SQLServerRepro.run(observer, "CREATE DATABASE \(database)")
            let victim = try await Self.connect(to: server, database: database)
            let session = try await Self.sessionID(victim)
            _ = try await SQLServerRepro.run(
                observer, "ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE"
            )
            try await Self.expectLost(victim, session: session, observer: observer, "SINGLE_USER on \(server.label)")
        } catch {
            failure = error
        }
        _ = try? await SQLServerRepro.run(observer, "DROP DATABASE IF EXISTS \(database)")
        await observer.close()
        if let failure { throw failure }
    }

    /// Waits until the server no longer lists the session, then expects the
    /// victim's next statement to report the loss and the one after it to be
    /// refused.
    private static func expectLost(
        _ victim: SQLServerConnection, session: Int64, observer: SQLServerConnection, _ how: String
    ) async throws {
        try await within(.seconds(60)) {
            let sql = "SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE session_id = \(session)"
            while try await SQLServerRepro.run(observer, sql).rows != [[.int(0)]] {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        do {
            _ = try await SQLServerRepro.run(victim, "SELECT 1")
            Issue.record("a statement ran on an ended session")
        } catch DriverError.connectionLost(let reason) {
            print("SQLServerLostConnectionServerTests \(how): \(reason)")
            #expect(!reason.isEmpty && !reason.hasPrefix("Unknown"))
        }
        await expectRefused(victim)
        await victim.close()
    }

    /// Once the loss is reported, nothing more is sent on the connection.
    private static func expectRefused(_ victim: SQLServerConnection) async {
        await #expect {
            _ = try await SQLServerRepro.run(victim, "SELECT 1")
        } throws: { error in
            if case DriverError.notConnected = error { true } else { false }
        }
        #expect(await !victim.ping())
    }
}
