import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let userServers = TestServer.mysqlFamily + TestServer.postgresFamily + TestServer.sqlServerFamily

/// What history receives when a user is created on a real server, and when
/// the server refuses the statement with an error that quotes the password.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("User passwords in history on real servers", .serialized, .enabled(if: !userServers.isEmpty))
struct UserPasswordHistoryServerTests {
    /// Meets SQL Server's password policy, which wants three kinds of
    /// characters
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/password-policy).
    private static let password = "Hunter2-long's-secret"

    private static func driver(of server: TestServer) -> DriverID {
        if TestServer.mysqlFamily.contains(where: { $0.label == server.label }) { return .mysql }
        return TestServer.postgresFamily.contains { $0.label == server.label } ? .postgres : .sqlserver
    }

    /// Statements the server cannot parse, whose error quotes the password
    /// or its start.
    private static func refused(by driver: DriverID, user: String) -> [String] {
        switch driver {
        case .mysql:
            ["CREATE USER \(user) IDENTIFIED 'Hunter2-secret'",
             "CREATE USER \(user) BOGUS IDENTIFIED BY 'Hunter2-secret\(String(repeating: "-long", count: 20))'"]
        case .postgres:
            ["CREATE ROLE \(user) PASSWORD 'x' 'Hunter2-secret'", "CREATE ROLE \(user) PASSWORD 'Hunter2-secret"]
        default:
            ["CREATE LOGIN \(user) WITH PASSWORD 'Hunter2-secret'", "CREATE LOGIN \(user) WITH PASSWORD = 'Hunter2-secret"]
        }
    }

    @Test(arguments: userServers)
    func historyHoldsNoPassword(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let driver = Self.driver(of: server)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ), profileID: UUID())
        let user = "berry_history_\(UUID().uuidString.prefix(8).lowercased())"
        let design = UserDesign(username: user, password: Self.password, host: "%")
        let drop = try #require(session.dialect.dropUserSQL(username: user, host: "%"))
        var failure: (any Error)?
        do {
            let created = try await RecordedHistory.statements(of: session) {
                try await design.apply(on: session)
                // `RecordedHistory` can run this again.
                for try await _ in session.connection.execute(drop) {}
            }
            #expect(created.contains { $0.sql.contains("CREATE") && $0.sql.contains(SQLSecretRedactor.mask) && $0.status == .success })
            #expect(created.allSatisfy { !$0.sql.contains("Hunter2") }, "\(created.map(\.sql))")

            for sql in Self.refused(by: driver, user: user) {
                var raw = ""
                let recorded = try await RecordedHistory.statements(of: session) {
                    do {
                        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
                    } catch {
                        raw = error.localizedDescription
                    }
                }
                #expect(raw.contains("Hunter2"), "the server no longer quotes the password: \(raw)")
                let entry = try #require(recorded.last)
                #expect(!entry.sql.contains("Hunter2"), "\(entry.sql)")
                let message = try #require(entry.errorMessage)
                #expect(!message.contains("Hunter2") && !message.contains("secret"), "\(message)")
            }
        } catch {
            failure = error
        }
        // Fails unless an expectation above ended the test early.
        do { for try await _ in session.connection.execute(drop) {} } catch {}
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
