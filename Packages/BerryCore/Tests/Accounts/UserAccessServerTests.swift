import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Reads accounts and their access on real servers.
@Suite(
    "User access on real servers", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty || !TestServer.mysqlFamily.isEmpty)
)
struct UserAccessServerTests {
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
            var found = try #require(try await server.access(of: AccountName(user)).objects.first { $0.object == object })
            #expect(found.effective == ["SELECT"])
            #expect(found.entries.map(\.path) == [[AccountName(staff), AccountName(readers)]])
            #expect(found.missingGate?.privilege == "USAGE")

            let ref = TableRef(database: schema, name: table)
            #expect(try await server.reach(AccountName(user), ref)?.verbs == [])
            try await server.run("GRANT USAGE ON SCHEMA \(server.quoted(schema)) TO PUBLIC")
            let all = try await server.access(of: AccountName(user))
            found = try #require(all.objects.first { $0.object == object })
            #expect(found.missingGate == nil)
            #expect(all.objects.contains { $0.object.level == .schema && $0.entries.contains(where: \.isEveryone) })
            let row = try #require(try await server.reach(AccountName(user), ref))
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
            #expect(try await server.access(of: AccountName(user)).objects.first { $0.object == object }?.effective == ["SELECT"])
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
            var one = try await server.access(of: here)
            let object = AccessObject(.database, database: database)
            // A role counts once it is a default role.
            #expect(one.objects.first { $0.object == object }?.entries.map(\.isActive) == [false])
            let asDefault = server.isMariaDB
                ? "SET DEFAULT ROLE \(roleText) FOR \(try text(here))" : "SET DEFAULT ROLE \(roleText) TO \(try text(here))"
            try await server.run(asDefault)
            one = try await server.access(of: here)
            let found = try #require(one.objects.first { $0.object == object })
            #expect(found.effective == ["SELECT"])
            #expect(found.entries.map(\.path) == [[role]])

            // The same name from another host is another account.
            let other = try await server.access(of: there)
            #expect(!other.objects.contains { $0.object == object })
            #expect(other.objects.first { $0.object.level == .table }?.effective == ["INSERT"])

            let ref = TableRef(database: database, name: "orders")
            #expect(try await server.reach(here, ref)?.verbs == [.read])
            let row = try #require(try await server.reach(there, ref))
            #expect(row.verbs == [.insert])
            #expect(row.columnVerbs == [.update])
            for sql in one.statements(dialect: dialect) + other.statements(dialect: dialect) { try await server.run(sql) }

            // The role can be told from a user, and shows who is in it.
            let ofRole = try await server.access(of: role)
            #expect(ofRole.account.kind == .role)
            // MariaDB makes the creator of a role its administrator, and so a
            // member (https://mariadb.com/docs/server/reference/sql-statements/account-management-sql-statements/create-role).
            let creator = AccountName(server.server.username, host: "%")
            #expect(Set(ofRole.members.map(\.name)) == (server.isMariaDB ? [here, creator] : [here]))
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

    /// SUPER is for the server's settings and connections, and a table can
    /// be out of reach of an account that has it.
    @Test(arguments: TestServer.mysqlFamily)
    func superAloneReadsNoTable(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name("monitor"), database = server.name("shop")
        let name = AccountName(user, host: "%"), db = server.quoted(database), text = "\(server.dialect.stringLiteral(user))@'%'"
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE TABLE \(db).orders (id int)",
                "CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(AccountServer.password()))", "GRANT SUPER ON *.* TO \(text)"
            )
            let found = try await server.access(of: name)
            #expect(!found.account.isAdministrator)
            #expect(found.administrator == nil)
            #expect(try await server.reach(name, TableRef(database: database, name: "orders")) == nil)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(text)", "DROP DATABASE \(db)")
        await server.close()
    }

    /// The statement the view builds drops the role and leaves an account of
    /// the same name at the host `%`.
    @Test(arguments: TestServer.mysqlFamily.filter { $0.label.contains("MARIADB") })
    func droppingAMariaDBRoleLeavesTheAccountOfItsName(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let dialect = try #require(server.dialect as? any AccountReading)
        let name = server.name("staff"), account = "\(server.dialect.stringLiteral(name))@'%'"
        do {
            try await server.run(
                "CREATE USER \(account) IDENTIFIED BY \(server.dialect.stringLiteral(AccountServer.password()))",
                "CREATE ROLE \(server.quoted(name))"
            )
            let role = try await server.access(of: AccountName(name, host: "")).account
            try await server.run(try #require(dialect.dropStatement(for: role)))
            let left = try await server.directory.accounts(on: server.session).accounts.map(\.name)
            #expect(left.contains(AccountName(name, host: "%")))
            #expect(!left.contains(AccountName(name, host: "")))
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP ROLE \(server.quoted(name))", "DROP USER \(account)")
        await server.close()
    }
}
