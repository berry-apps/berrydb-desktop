import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Reads logins, users and their access on SQL Server. Apart from the other
/// engines because FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers: `scripts/test-docker.sh` runs what
/// has `SQLServer` in its name one test at a time.
@Suite("User access on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct UserAccessSQLServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func sqlServerShowsDenialsAndUsers(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let login = server.name("o'd]d é"), staff = server.name("staff"), database = server.name("sh]o'p"), password = AccountServer.password()
        let (l, s, db) = (server.quoted(login), server.quoted(staff), server.quoted(database))
        let bound = server.session.requiring(database: database)
        func inside(_ sql: String) async throws {
            try await server.run("EXEC \(db).sys.sp_executesql N'\(sql.replacingOccurrences(of: "'", with: "''"))'")
        }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE LOGIN \(l) WITH PASSWORD = N'\(password)'", "CREATE TABLE \(db).dbo.orders (id int)"
            )
            for sql in [
                "CREATE USER \(l) FOR LOGIN \(l)", "CREATE ROLE \(s)", "ALTER ROLE \(s) ADD MEMBER \(l)",
                "ALTER ROLE db_datareader ADD MEMBER \(l)", "GRANT INSERT ON SCHEMA::dbo TO \(s)", "DENY SELECT ON dbo.orders TO \(s)",
                "CREATE USER contained WITHOUT LOGIN",
            ] { try await inside(sql) }

            let listing = try await server.directory.accounts(on: bound)
            #expect(listing.scope.database == database)
            #expect(listing.scope.missingPrivilege == nil)
            let account = try #require(listing.accounts.first { $0.name == AccountName(login) })
            #expect(account.kind == .password)
            #expect(listing.accounts.first { $0.name.text == "contained" }?.kind == .databaseUser(orphaned: false))
            #expect(listing.accounts.first { $0.name.text == server.server.username }?.isAdministrator == true)

            let found = try await server.directory.access(of: account, in: listing, on: bound)
            let user = AccountName(login, database: database), role = AccountName(staff, database: database)
            #expect(found.databaseUser == user)
            let table = try #require(found.objects.first { $0.object.name == "orders" })
            #expect(table.effective == ["INSERT"])
            #expect(table.fromAbove.map(\.grant.object.level) == [.schema])
            #expect(table.entries.map(\.grant.kind) == [.denied])
            #expect(table.entries.map(\.path) == [[user, role]])

            let rows = try await server.directory.access(to: TableRef(database: "dbo", name: "orders"), in: listing, on: bound)
            #expect(rows.first { $0.account.name == AccountName(login) }?.verbs == [.insert])

            // The copied statements make the same access again. Each `USE`
            // is for the statements behind it, and the session has to come
            // back from it.
            let dialect = try #require(server.dialect as? any AccountReading)
            let statements = found.statements(dialect: dialect)
            #expect(statements.first == "USE [master]")
            #expect(statements.contains("USE \(db)"))
            try await inside("DROP USER \(l)")
            for sql in statements { try await server.run(sql) }
            try await server.run("USE [master]")
            let again = try await server.access(of: AccountName(login), on: bound)
            #expect(again.objects.first { $0.object.name == "orders" }?.effective == ["INSERT"])
            #expect(Set(again.roles.map(\.name)) == Set(found.roles.map(\.name)))

            // A user whose login is gone.
            try await server.run("DROP LOGIN \(l)")
            let later = try await server.directory.accounts(on: bound)
            #expect(later.accounts.first { $0.name == user }?.kind == .databaseUser(orphaned: true))
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "ALTER DATABASE \(db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(db)", "DROP LOGIN \(l)"
        )
        await server.close()
    }

    /// IMPERSONATE on a login gives all it has, and a server role of one's
    /// own can be dropped where a fixed one cannot.
    @Test(arguments: TestServer.sqlServerFamily)
    func sqlServerShowsRightsOnLoginsAndDropsItsRoles(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try #require(server.dialect as? any AccountReading)
        let login = server.name("app"), role = server.name("sta]ff"), sa = server.server.username
        do {
            try await server.run(
                "CREATE LOGIN \(server.quoted(login)) WITH PASSWORD = N'\(AccountServer.password())'",
                "CREATE SERVER ROLE \(server.quoted(role))", "USE [master]",
                "GRANT IMPERSONATE ON LOGIN::\(server.quoted(sa)) TO \(server.quoted(login))"
            )
            let found = try await server.access(of: AccountName(login))
            let target = try #require(found.objects.first { $0.object.level == .principal })
            #expect(target.object.name == sa)
            #expect(target.effective == ["IMPERSONATE"])

            let accounts = try await server.directory.accounts(on: server.session).accounts
            let made = try #require(accounts.first { $0.name == AccountName(role) })
            try await server.run(try #require(dialect.dropStatement(for: made)))
            let sysadmin = try #require(accounts.first { $0.name == AccountName("sysadmin") })
            #expect(dialect.dropStatement(for: sysadmin) == nil)
            #expect(try await server.directory.accounts(on: server.session).accounts.allSatisfy { $0.name != AccountName(role) })
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP LOGIN \(server.quoted(login))", "DROP SERVER ROLE \(server.quoted(role))")
        await server.close()
    }

    /// A login sees itself and the administrators. The list says so.
    @Test(arguments: TestServer.sqlServerFamily)
    func sqlServerNamesWhatTheReaderLacks(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("reader"), password = AccountServer.password()
        do {
            try await server.run("CREATE LOGIN \(server.quoted(name)) WITH PASSWORD = N'\(password)'")
            let session = try await server.manager.open(AccountServer.config(server.server, username: name, password: password, database: "master"))
            let listing = try await server.directory.accounts(on: session)
            #expect(listing.scope.missingPrivilege == "VIEW ANY DEFINITION")
            #expect(listing.scope.reader == AccountName(name))
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean("DROP LOGIN \(server.quoted(name))")
        await server.close()
    }
}
