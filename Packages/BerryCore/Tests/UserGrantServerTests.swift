import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let grantServers = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Creates a user with each choice of the designer's picker on a real
/// server, so a choice the engine refuses fails here instead of in front of
/// a user. MySQL and MariaDB share one dialect and one list, and every
/// release of the test matrix runs it.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("User grants on real servers", .serialized, .enabled(if: !grantServers.isEmpty))
struct UserGrantServerTests {
    private static func driver(of server: TestServer) -> DriverID {
        if TestServer.mysqlFamily.contains(where: { $0.label == server.label }) { return .mysql }
        return TestServer.postgresFamily.contains { $0.label == server.label } ? .postgres : .sqlserver
    }

    @Test(arguments: grantServers)
    func everyOfferedGrantIsAccepted(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: Self.driver(of: server), name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let options = session.dialect.grantOptions()
        #expect(!options.isEmpty)
        for option in options {
            // A name of its own per choice, so what one grant left behind
            // cannot stand in for the next.
            let user = "berry_grant_\(UUID().uuidString.prefix(8).lowercased())"
            do {
                try await Self.create(user, granted: option, on: session, database: try #require(server.database))
            } catch {
                Issue.record("\(server.label) refused \(option.id): \(error.localizedDescription)")
            }
            await Self.drop(user, granted: option, on: session, database: server.database ?? "")
        }
        await manager.close(session.id)
    }

    private static func create(
        _ user: String, granted option: GrantOption, on session: Session, database: String
    ) async throws {
        // Three kinds of characters, which SQL Server's password policy wants
        // (https://learn.microsoft.com/en-us/sql/relational-databases/security/password-policy).
        let design = UserDesign(
            username: user, password: "Berry-\(UUID().uuidString)", host: "%",
            grants: [UserGrantDesign(privilege: option.id, database: option.scope == .database ? database : "")]
        )
        let ran = try await design.apply(on: session, presenter: nil)
        #expect(ran == 2, "\(option.id)")

        let listed = try await rows(try #require(session.dialect.listGrantsSQL(for: user, host: "%")), on: session)
        // SQL Server lists the role as the target of the membership.
        let granted = Set(listed.compactMap { ($0[option.scope == .serverRole ? 0 : 1].displayString)?.uppercased() })
        if option.id == "ALL PRIVILEGES" {
            // The catalogs list what ALL stands for, not the word.
            let single = session.dialect.grantOptions().map(\.id).filter { $0 != option.id }
            #expect(granted.isSuperset(of: single), "\(option.id): \(granted)")
        } else {
            #expect(granted == [option.id.uppercased()], "\(option.id): \(granted)")
        }
    }

    /// PostgreSQL drops no role that still holds a privilege on a database
    /// (https://www.postgresql.org/docs/current/sql-droprole.html).
    private static func drop(_ user: String, granted option: GrantOption, on session: Session, database: String) async {
        if session.config.driver == .postgres,
           let revoke = session.dialect.revokeSQL(privilege: option.id, on: database, from: user, host: nil) {
            _ = try? await rows(revoke, on: session)
        }
        if let drop = session.dialect.dropUserSQL(username: user, host: "%") { _ = try? await rows(drop, on: session) }
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
