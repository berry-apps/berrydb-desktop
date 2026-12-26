import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let accessServers = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Reads accounts and their access on real servers.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("User access on real servers", .serialized, .enabled(if: !accessServers.isEmpty))
struct UserAccessServerTests {
    private func access(_ name: AccountName, _ server: AccountServer) async throws -> AccountAccess {
        let listing = try await server.directory.accounts(on: server.session)
        let account = try #require(listing.accounts.first { $0.name == name }, "\(name) is not listed")
        return try await server.directory.access(of: account, in: listing, on: server.session)
    }

    private func reach(_ name: AccountName, _ table: TableRef, _ server: AccountServer) async throws -> TableAccess? {
        let listing = try await server.directory.accounts(on: server.session)
        return try await server.directory.access(to: table, in: listing, on: server.session).first { $0.account.name == name }
    }

    @Test(arguments: TestServer.postgresFamily)
    func postgresAccessComesWithItsPath(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name(#"o'dd "us`er]\é"#), staff = server.name("staff"), readers = server.name("read ers")
        let schema = server.name("Sa'les"), table = server.name(#"or"ders"#)
        let (u, s, r) = (server.quoted(user), server.quoted(staff), server.quoted(readers))
        let place = "\(server.quoted(schema)).\(server.quoted(table))"
        do {
            try await server.run(
                "CREATE ROLE \(u) LOGIN", "CREATE ROLE \(s)", "CREATE ROLE \(r)", "GRANT \(s) TO \(u)", "GRANT \(r) TO \(s)",
                "CREATE SCHEMA \(server.quoted(schema))", "CREATE TABLE \(place) (id int, total int)",
                "GRANT SELECT ON \(place) TO \(r)", "GRANT UPDATE (total) ON \(place) TO \(u)"
            )
            let object = AccessObject(.table, database: server.session.config.database, schema: schema, name: table)
            var found = try #require(try await access(AccountName(user), server).objects.first { $0.object == object })
            #expect(found.effective == ["SELECT"])
            #expect(found.entries.map(\.path) == [[AccountName(staff), AccountName(readers)]])
            #expect(found.missingGate?.privilege == "USAGE")

            let ref = TableRef(database: schema, name: table)
            #expect(try await reach(AccountName(user), ref, server)?.verbs == [])
            try await server.run("GRANT USAGE ON SCHEMA \(server.quoted(schema)) TO PUBLIC")
            let all = try await access(AccountName(user), server)
            found = try #require(all.objects.first { $0.object == object })
            #expect(found.missingGate == nil)
            #expect(all.objects.contains { $0.object.level == .schema && $0.entries.contains(where: \.isEveryone) })
            let row = try #require(try await reach(AccountName(user), ref, server))
            #expect(row.verbs == [.read])
            #expect(row.columnVerbs == [.update])

            // The server's own answer for the same questions.
            let name = server.dialect.stringLiteral(user), target = server.dialect.stringLiteral(place)
            let said = try await server.run("""
                SELECT has_table_privilege(\(name), \(target), 'SELECT'), has_table_privilege(\(name), \(target), 'INSERT'),
                       has_table_privilege(\(name), \(target), 'UPDATE'), has_column_privilege(\(name), \(target), 'total', 'UPDATE')
                """)
            #expect(said == [[.bool(true), .bool(false), .bool(false), .bool(true)]])

            // The copied statements run, and leave the same access.
            let dialect = try #require(server.dialect as? any AccountReading)
            for sql in all.statements(dialect: dialect) { try await server.run(sql) }
            #expect(try await access(AccountName(user), server).objects.first { $0.object == object }?.effective == ["SELECT"])
        } catch {
            Issue.record(error)
        }
        await server.clean(
            "DROP SCHEMA \(server.quoted(schema)) CASCADE", "DROP OWNED BY \(u), \(s), \(r)", "DROP ROLE \(u), \(s), \(r)"
        )
        await server.close()
    }

    @Test(arguments: TestServer.mysqlFamily)
    func mysqlAccessComesWithItsPath(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try #require(server.dialect as? any AccountReading)
        let user = server.name("o'd@d`é"), database = server.name("shop"), staff = server.name("staff")
        let here = AccountName(user, host: "%"), there = AccountName(user, host: "10.1.2.3")
        let role = AccountName(staff, host: server.isMariaDB ? "" : "%")
        func text(_ account: AccountName) throws -> String {
            let sql = try #require(dialect.dropUserSQL(username: account.name, host: account.host))
            return String(sql.dropFirst("DROP USER ".count))
        }
        let roleText = server.isMariaDB ? server.quoted(staff) : try text(role)
        let db = server.quoted(database), password = server.dialect.stringLiteral(AccountServer.password())
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE TABLE \(db).orders (id int, total int)",
                "CREATE USER \(try text(here)) IDENTIFIED BY \(password)", "CREATE USER \(try text(there)) IDENTIFIED BY \(password)",
                "CREATE ROLE \(roleText)", "GRANT SELECT ON \(db).* TO \(roleText)", "GRANT \(roleText) TO \(try text(here))",
                "GRANT INSERT ON \(db).orders TO \(try text(there))", "GRANT UPDATE (total) ON \(db).orders TO \(try text(there))"
            )
            var one = try await access(here, server)
            let object = AccessObject(.database, database: database)
            // A role counts once it is a default role.
            #expect(one.objects.first { $0.object == object }?.entries.map(\.isActive) == [false])
            let asDefault = server.isMariaDB
                ? "SET DEFAULT ROLE \(roleText) FOR \(try text(here))" : "SET DEFAULT ROLE \(roleText) TO \(try text(here))"
            try await server.run(asDefault)
            one = try await access(here, server)
            let found = try #require(one.objects.first { $0.object == object })
            #expect(found.effective == ["SELECT"])
            #expect(found.entries.map(\.path) == [[role]])

            // The same name from another host is another account.
            let other = try await access(there, server)
            #expect(!other.objects.contains { $0.object == object })
            #expect(other.objects.first { $0.object.level == .table }?.effective == ["INSERT"])

            let ref = TableRef(database: database, name: "orders")
            #expect(try await reach(here, ref, server)?.verbs == [.read])
            let row = try #require(try await reach(there, ref, server))
            #expect(row.verbs == [.insert])
            #expect(row.columnVerbs == [.update])
            for sql in one.statements(dialect: dialect) + other.statements(dialect: dialect) { try await server.run(sql) }
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(try text(here))", "DROP USER \(try text(there))", "DROP ROLE \(roleText)", "DROP DATABASE \(db)")
        await server.close()
    }

    /// Without a right to the grant tables the server lists nobody, which
    /// must not look like a server without accounts.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlNamesWhatTheReaderLacks(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("reader"), password = AccountServer.password()
        let text = "\(server.dialect.stringLiteral(name))@'%'"
        do {
            try await server.run("CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(password))")
            let session = try await server.manager.open(AccountServer.config(server.server, username: name, password: password, database: ""))
            await #expect(throws: AccessReadRefused(reader: "\(name)@%", privilege: "SELECT ON mysql.*")) {
                _ = try await server.directory.accounts(on: session)
            }
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(text)")
        await server.close()
    }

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
            #expect(table.effective.isEmpty)
            #expect(table.entries.map(\.grant.kind) == [.denied])
            #expect(table.entries.map(\.path) == [[user, role]])

            let rows = try await server.directory.access(to: TableRef(database: "dbo", name: "orders"), in: listing, on: bound)
            #expect(rows.first { $0.account.name == AccountName(login) }?.verbs == [.insert])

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
