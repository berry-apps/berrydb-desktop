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
            let session = try #require(victim.serverSessionID)
            #expect(try await Self.isListed(session, by: observer))
            _ = try await SQLServerRepro.run(observer, "KILL \(session)")
            try await Self.expectLost(victim, session: session, observer: observer, "KILL on \(server.label)")
        } catch {
            failure = error
        }
        #expect(await observer.ping())
        await observer.close()
        if let failure { throw failure }
    }

    /// The server ends the answer with error 596, of severity 21, before it
    /// ends the connection. The transaction ends with the session, so the
    /// error must not look like that of a statement the server refused, and
    /// the rows that arrived must not look like all of them.
    @Test(arguments: TestServer.sqlServerFamily, [
        "WAITFOR DELAY '00:01:00'",
        "SELECT a.object_id FROM sys.all_objects a CROSS JOIN sys.all_objects b CROSS JOIN sys.all_objects c",
    ])
    func aSessionKilledDuringAStatementIsALostConnection(server: TestServer, statement: String) async throws {
        let observer = try await Self.connect(to: server)
        var failure: (any Error)?
        do {
            let victim = try await Self.connect(to: server)
            let session = try #require(victim.serverSessionID)
            #expect(try await Self.isListed(session, by: observer))
            _ = try await SQLServerRepro.run(victim, "BEGIN TRANSACTION")
            let running = Task { for try await _ in victim.execute(statement) {} }
            try await within(.seconds(60)) {
                let sql = "SELECT COUNT(*) FROM sys.dm_exec_requests WHERE session_id = \(session)"
                while try await SQLServerRepro.run(observer, sql).rows != [[.int(1)]] {
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            _ = try await SQLServerRepro.run(observer, "KILL \(session)")
            do {
                _ = try await within(.seconds(60)) { try await running.value }
                Issue.record("the statement of a killed session succeeded")
            } catch DriverError.connectionLost(let reason) {
                print("SQLServerLostConnectionServerTests KILL during \(statement.prefix(6)) on \(server.label): \(reason)")
                #expect(!reason.isEmpty && !reason.hasPrefix("Unknown"))
            }
            await #expect {
                _ = try await SQLServerRepro.run(victim, "SELECT 1")
            } throws: { error in
                if case DriverError.notConnected = error { true } else { false }
            }
            await victim.close()
        } catch {
            failure = error
        }
        await observer.close()
        if let failure { throw failure }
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
            let session = try #require(victim.serverSessionID)
            #expect(try await Self.isListed(session, by: observer))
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

    /// The server gives a free number to the next session, which can be one of
    /// its own that stays for minutes, so the process counts as well.
    private static func isListed(_ session: ServerSessionID, by observer: SQLServerConnection) async throws -> Bool {
        let sql = """
            SELECT COUNT(*) FROM sys.dm_exec_sessions
            WHERE session_id = \(session) AND host_process_id = \(ProcessInfo.processInfo.processIdentifier)
            """
        return try await SQLServerRepro.run(observer, sql).rows != [[.int(0)]]
    }

    /// Waits until the server no longer lists the session, then expects the
    /// victim's next statement to report the loss and the one after it to be
    /// refused.
    private static func expectLost(
        _ victim: SQLServerConnection, session: ServerSessionID, observer: SQLServerConnection, _ how: String
    ) async throws {
        try await within(.seconds(60)) {
            while try await isListed(session, by: observer) { try await Task.sleep(for: .milliseconds(100)) }
        }
        do {
            _ = try await SQLServerRepro.run(victim, "SELECT 1")
            Issue.record("a statement ran on an ended session")
        } catch DriverError.connectionLost(let reason) {
            print("SQLServerLostConnectionServerTests \(how): \(reason)")
            #expect(!reason.isEmpty && !reason.hasPrefix("Unknown"))
        }
        await #expect {
            _ = try await SQLServerRepro.run(victim, "SELECT 1")
        } throws: { error in
            if case DriverError.notConnected = error { true } else { false }
        }
        #expect(await !victim.ping())
        await victim.close()
    }
}
