import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// An administrator's session on a test server, and accounts made for one
/// test. Their names hold what a server allows and a careless statement
/// breaks on, and end in a part of their own, since servers are shared
/// between suites.
struct AccountServer {
    let session: Session
    let connections = MetadataConnections(purpose: .monitor)
    let manager = ConnectionManager()
    let suffix = UUID().uuidString.prefix(8).lowercased()
    let server: TestServer

    static func driver(of server: TestServer) -> DriverID {
        if TestServer.mysqlFamily.contains(where: { $0.label == server.label }) { return .mysql }
        return TestServer.postgresFamily.contains { $0.label == server.label } ? .postgres : .sqlserver
    }

    init(_ server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        self.server = server
        session = try await manager.open(Self.config(server, username: server.username, password: server.password))
    }

    static func config(_ server: TestServer, username: String, password: String, database: String? = nil) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver(of: server), name: server.label, host: server.host, port: server.port,
            username: username, password: password, database: database ?? server.database
        )
    }

    var isMariaDB: Bool { server.label.contains("MARIADB") }
    var directory: AccountDirectory { AccountDirectory(connections: connections) }
    var dialect: any SQLDialect { session.dialect }

    func name(_ text: String) -> String { "\(text)_\(suffix)" }
    func quoted(_ name: String) -> String { dialect.quoteIdentifier(name) }

    /// Long enough for every engine, with the kinds of characters that SQL
    /// Server's password policy wants
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/password-policy).
    static func password() -> String { "Berry-\(UUID().uuidString)" }

    @discardableResult
    func run(_ statements: String...) async throws -> [[BerryValue]] {
        var found: [[BerryValue]] = []
        for sql in statements { found = try await rows(sql, on: session.connection) }
        return found
    }

    /// Cleaning up goes on past what is not there.
    func clean(_ statements: String...) async {
        for sql in statements { _ = try? await rows(sql, on: session.connection) }
    }

    func close() async {
        await connections.closeAll()
        await manager.close(session.id)
    }

    func access(of name: AccountName, on session: Session? = nil) async throws -> AccountAccess {
        let session = session ?? self.session
        let listing = try await directory.accounts(on: session)
        let account = try #require(listing.accounts.first { $0.name == name }, "\(name) is not listed")
        return try await directory.access(of: account, in: listing, on: session)
    }

    func reach(_ name: AccountName, _ table: TableRef, on session: Session? = nil) async throws -> TableAccess? {
        let session = session ?? self.session
        let listing = try await directory.accounts(on: session)
        return try await directory.access(to: table, in: listing, on: session).first { $0.account.name == name }
    }

    /// Whether `username` can sign in, and a query as it.
    func signIn(_ username: String, _ password: String, database: String? = nil, run sql: String = "SELECT 1") async throws {
        let session = try await manager.open(Self.config(server, username: username, password: password, database: database))
        do {
            _ = try await rows(sql, on: session.connection)
        } catch {
            await manager.close(session.id)
            throw error
        }
        await manager.close(session.id)
    }
}
