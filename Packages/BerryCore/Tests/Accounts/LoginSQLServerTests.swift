import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Makes logins with their database users on a server, signs in with them,
/// and drops them again.
@Suite("Logins on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct LoginSQLServerTests {
    private static func dialect(_ server: AccountServer) throws -> any LoginMapping {
        try #require(server.dialect as? any LoginMapping)
    }

    private static func content(
        of database: String, for login: String, on session: Session? = nil, _ server: AccountServer
    ) async throws -> LoginDatabaseContent {
        let session = session ?? server.session
        let listing = try await server.directory.accounts(on: session)
        return try await server.directory.content(of: database, for: AccountName(login), in: listing, on: session)
    }

    private static func cleanUp(_ server: AccountServer, databases: [String], logins: [String]) async {
        await server.connections.closeAll()
        for database in databases {
            await server.clean("ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(database)")
        }
        for login in logins { await server.clean("DROP LOGIN \(login)") }
        await server.close()
    }

    /// Signs in and opens the database with no further step, and the session
    /// of the administrator stays in its own database.
    @Test(arguments: TestServer.sqlServerFamily)
    func aNewLoginOpensItsDatabase(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try Self.dialect(server)
        let login = server.name("o'd]d é"), database = server.name("sh]o'p"), other = server.name("audit"), password = AccountServer.password()
        let (l, db, second) = (server.quoted(login), server.quoted(database), server.quoted(other))
        func can(_ sql: String, in database: String) async -> Bool {
            (try? await server.signIn(login, password, database: database, run: sql)) != nil
        }
        do {
            try await server.run("CREATE DATABASE \(db)", "CREATE DATABASE \(second)", "CREATE TABLE \(db).dbo.orders (id int)")
            let before = try await server.run("SELECT DB_NAME()")
            let scope = try await server.directory.accounts(on: server.session).scope
            // The second name is taken, so that user cannot be made.
            try await server.run("EXEC \(second).sys.sp_executesql N'CREATE ROLE \(l.replacingOccurrences(of: "'", with: "''"))'")
            let design = UserDesign(username: login, password: password)
            let plan = design.loginPlan(opening: [
                DatabaseUserDesign(database: database, roles: ["db_datareader"]), DatabaseUserDesign(database: other),
            ], dialect: dialect, scope: scope)
            let outcome = try #require(try await plan.apply(on: server.session, presenter: nil))
            #expect(outcome.done == [.account, .database(database)])
            #expect(outcome.failures.map(\.database) == [other])
            #expect(await can("SELECT * FROM dbo.orders", in: database))
            #expect(await !can("INSERT INTO dbo.orders VALUES (1)", in: database))
            #expect(await !can("SELECT 1", in: other))
            #expect(try await server.run("SELECT DB_NAME()") == before)

            // The missing part alone, once the name is free.
            try await server.run("EXEC \(second).sys.sp_executesql N'DROP ROLE \(l.replacingOccurrences(of: "'", with: "''"))'")
            let rest = LoginPlan.opening([DatabaseUserDesign(database: other)], for: AccountName(login), dialect: dialect)
            #expect(try await rest.apply(on: server.session, presenter: nil)?.isComplete == true)
            #expect(await can("SELECT 1", in: other))

            // Other roles later, for the user that is there.
            let found = try await Self.content(of: database, for: login, server)
            #expect(found.user == DatabaseUser(database: database, name: login, roles: ["db_datareader"]))
            #expect(found.roles.contains("db_datawriter") && found.missingPrivilege == nil)
            let change = DatabaseUserDesign(database: database, user: found.user, roles: ["db_datawriter"])
            let changed = LoginPlan.opening([change], for: AccountName(login), dialect: dialect)
            #expect(try await changed.apply(on: server.session, presenter: nil)?.isComplete == true)
            #expect(try await Self.content(of: database, for: login, server).user?.roles == ["db_datawriter"])
            #expect(await can("INSERT INTO dbo.orders VALUES (1)", in: database))
        } catch {
            Issue.record(error)
        }
        await Self.cleanUp(server, databases: [db, second], logins: [l])
    }

    /// A user left behind keeps its privileges when it gets another login.
    @Test(arguments: TestServer.sqlServerFamily)
    func anOrphanedUserIsConnectedAgain(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try Self.dialect(server)
        let login = server.name("ann"), later = server.name("be]n"), database = server.name("shop"), password = AccountServer.password()
        let (l, n, db) = (server.quoted(login), server.quoted(later), server.quoted(database))
        let bound = server.session.requiring(database: database)
        do {
            try await server.run("CREATE DATABASE \(db)", "CREATE TABLE \(db).dbo.orders (id int)", "CREATE TABLE \(db).dbo.bills (id int)")
            let scope = try await server.directory.accounts(on: bound).scope
            let plan = UserDesign(username: login, password: password)
                .loginPlan(opening: [DatabaseUserDesign(database: database)], dialect: dialect, scope: scope)
            #expect(try await plan.apply(on: server.session, presenter: nil)?.isComplete == true)
            try await server.run("EXEC \(db).sys.sp_executesql N'GRANT SELECT ON dbo.orders TO \(l)'")

            // Without its users the login leaves one behind.
            let drop = try #require(LoginPlan.dropping(AccountInfo(AccountName(login)), users: [], dialect: dialect))
            #expect(try await drop.apply(on: server.session, presenter: nil)?.isComplete == true)
            let user = AccountName(login, database: database)
            let listed = try await server.directory.accounts(on: bound).accounts
            #expect(listed.first { $0.name == user }?.kind == .databaseUser(orphaned: true))

            try await server.run("CREATE LOGIN \(n) WITH PASSWORD = N'\(password)'")
            let connect = try #require(LoginPlan.reconnecting(user, to: AccountName(later), dialect: dialect))
            #expect(try await connect.apply(on: server.session, presenter: nil)?.isComplete == true)
            try await server.signIn(later, password, database: database, run: "SELECT * FROM dbo.orders")
            await #expect(throws: (any Error).self) {
                try await server.signIn(later, password, database: database, run: "SELECT * FROM dbo.bills")
            }
            #expect(try await Self.content(of: database, for: later, server).user?.name == login)

            // With its users nothing stays.
            let left = try #require(try await Self.content(of: database, for: later, server).user)
            let all = try #require(LoginPlan.dropping(AccountInfo(AccountName(later)), users: [left], dialect: dialect))
            #expect(try await all.apply(on: server.session, presenter: nil)?.isComplete == true)
            let remaining = try await server.directory.accounts(on: bound).accounts
            #expect(!remaining.contains { $0.name == user || $0.name == AccountName(later) })
        } catch {
            Issue.record(error)
        }
        await Self.cleanUp(server, databases: [db], logins: [l, n])
    }

    /// What the reader cannot open or see is said to be so.
    @Test(arguments: TestServer.sqlServerFamily)
    func whatTheReaderCannotSeeIsNamed(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try Self.dialect(server)
        let reader = server.name("reader"), open = server.name("open"), closed = server.name("closed"), password = AccountServer.password()
        let (r, o, c) = (server.quoted(reader), server.quoted(open), server.quoted(closed))
        do {
            try await server.run("CREATE DATABASE \(o)", "CREATE DATABASE \(c)")
            let scope = try await server.directory.accounts(on: server.session).scope
            let plan = UserDesign(username: reader, password: password)
                .loginPlan(opening: [DatabaseUserDesign(database: open)], dialect: dialect, scope: scope)
            #expect(try await plan.apply(on: server.session, presenter: nil)?.isComplete == true)

            let session = try await server.manager.open(AccountServer.config(server.server, username: reader, password: password, database: open))
            let listing = try await server.directory.accounts(on: session)
            let databases = try await server.directory.databases(of: AccountName(reader), in: listing, on: session)
            #expect(databases.first { $0.name == closed }?.obstacle == .closed)
            #expect(databases.first { $0.name == open } == LoginDatabase(open))
            #expect(databases.first { $0.name == "master" }?.isSystem == true)
            // Everybody sees itself, and nobody else without the privilege.
            let own = try await Self.content(of: open, for: reader, on: session, server)
            #expect(own.user?.name == reader && own.missingPrivilege == "VIEW DEFINITION")
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await Self.cleanUp(server, databases: [o, c], logins: [r])
    }
}
