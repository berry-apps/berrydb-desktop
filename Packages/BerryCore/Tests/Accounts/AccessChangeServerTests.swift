import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Gives access to a throwaway account, takes it back, and asks the server
/// by signing in with it.
@Suite(
    "Access change on real servers", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty || !TestServer.mysqlFamily.isEmpty)
)
struct AccessChangeServerTests {
    static func planner(_ name: AccountName, on session: Session, _ server: AccountServer) async throws -> AccessChangePlanner {
        let listing = try await server.directory.accounts(on: session)
        let account = try #require(listing.accounts.first { $0.name == name }, "\(name) is not listed")
        return try #require(try await server.directory.accessChanges(of: account, in: listing, on: session))
    }

    /// Makes the change and returns what the server has afterwards.
    static func set(
        _ preset: AccessPreset, of name: AccountName, in place: AccessObject, includesLater: Bool = false, on session: Session,
        _ server: AccountServer
    ) async throws -> PlaceAccess {
        let change = try await planner(name, on: session, server).change(preset, in: place, includesLater: includesLater)
        #expect(change.canApply, "\(change.proposal.missing)")
        #expect(try await change.apply(on: session, presenter: nil))
        let found = try await planner(name, on: session, server).access(to: place)
        // The forecast is what the server then has.
        #expect(verbs(found) == verbs(change.after))
        #expect(change.difference(from: found) == nil)
        return found
    }

    static func verbs(_ access: PlaceAccess) -> Set<AccessVerb> {
        access.sources.reduce(into: []) { $0.formUnion($1.verbs) }
    }

    @Test(arguments: TestServer.postgresFamily)
    func postgresReadsAndDoesNotWrite(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name(#"o'dd "us`er]\é"#), schema = server.name("Sa'les"), staff = server.name("staff")
        let (u, s, r) = (server.quoted(user), server.quoted(schema), server.quoted(staff))
        let password = AccountServer.password(), account = AccountName(user)
        let database = server.session.config.database ?? "", orders = "\(s).orders", later = "\(s).later"
        func can(_ sql: String) async -> Bool { (try? await server.signIn(user, password, run: sql)) != nil }
        do {
            try await server.run(
                "CREATE ROLE \(u) LOGIN PASSWORD \(server.dialect.stringLiteral(password))", "CREATE ROLE \(r)", "CREATE SCHEMA \(s)",
                "CREATE TABLE \(orders) (id serial PRIMARY KEY, total int)", "GRANT INSERT, TRUNCATE ON \(orders) TO \(u)"
            )
            let place = AccessObject(.schema, database: database, schema: schema)
            var found = try await Self.set(.readOnly, of: account, in: place, includesLater: true, on: server.session, server)
            #expect(Self.verbs(found) == [.read])
            #expect(await can("SELECT * FROM \(orders)"))
            #expect(await !can("INSERT INTO \(orders) (total) VALUES (1)"))
            // A table made afterwards can be read as well.
            try await server.run("CREATE TABLE \(later) (id int)")
            #expect(await can("SELECT * FROM \(later)"))

            _ = try await Self.set(.readWrite, of: account, in: place, on: server.session, server)
            #expect(await can("INSERT INTO \(orders) (total) VALUES (1)"))
            #expect(await can("DELETE FROM \(orders)"))

            // What a role gives stays, and is named.
            try await server.run("GRANT USAGE ON SCHEMA \(s) TO \(r)", "GRANT SELECT ON \(orders) TO \(r)", "GRANT \(r) TO \(u)")
            found = try await Self.set(.noAccess, of: account, in: place, on: server.session, server)
            #expect(found.sources.map(\.entry.roles) == [[AccountName(staff)]])
            #expect(await can("SELECT * FROM \(orders)"))
            #expect(await !can("SELECT * FROM \(later)"))
            try await server.run("CREATE TABLE \(s).last (id int)", "REVOKE \(r) FROM \(u)", "GRANT USAGE ON SCHEMA \(s) TO \(u)")
            #expect(await !can("SELECT * FROM \(s).last"))
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP SCHEMA \(s) CASCADE", "DROP OWNED BY \(u), \(r)", "DROP ROLE \(u), \(r)")
        await server.close()
    }

    /// What another role granted outlives a REVOKE as the owner, and that is
    /// said before it is sent.
    @Test(arguments: TestServer.postgresFamily)
    func postgresKeepsWhatAnotherRoleGranted(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let lead = server.name("lead"), user = server.name("user"), schema = server.name("sales"), password = AccountServer.password()
        let (l, u, s) = (server.quoted(lead), server.quoted(user), server.quoted(schema))
        do {
            try await server.run(
                "CREATE ROLE \(l) LOGIN PASSWORD \(server.dialect.stringLiteral(password))", "CREATE ROLE \(u) LOGIN", "CREATE SCHEMA \(s)",
                "CREATE TABLE \(s).orders (id int)", "GRANT USAGE ON SCHEMA \(s) TO \(l), \(u)",
                "GRANT SELECT ON \(s).orders TO \(l) WITH GRANT OPTION", "GRANT INSERT ON \(s).orders TO \(u)"
            )
            try await server.signIn(lead, password, run: "GRANT SELECT ON \(s).orders TO \(u)")
            let place = AccessObject(.schema, database: server.session.config.database, schema: schema)
            let found = try await Self.set(.noAccess, of: AccountName(user), in: place, on: server.session, server)
            #expect(found.sources.map(\.entry.grant.grantor) == [AccountName(lead)])
            #expect(found.sources.map(\.verbs) == [[.read]])
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP SCHEMA \(s) CASCADE", "DROP ROLE \(u), \(l)")
        await server.close()
    }

    /// A role that may not grant is told before anything is sent. The server
    /// itself would answer some of these with a warning alone.
    @Test(arguments: TestServer.postgresFamily)
    func postgresNamesTheMissingRight(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let reader = server.name("reader"), user = server.name("user"), schema = server.name("sales"), password = AccountServer.password()
        let (r, u, s) = (server.quoted(reader), server.quoted(user), server.quoted(schema))
        do {
            try await server.run(
                "CREATE ROLE \(r) LOGIN PASSWORD \(server.dialect.stringLiteral(password))", "CREATE ROLE \(u) LOGIN", "CREATE SCHEMA \(s)",
                "CREATE TABLE \(s).orders (id int)"
            )
            let session = try await server.manager.open(AccountServer.config(server.server, username: reader, password: password))
            let place = AccessObject(.schema, database: server.session.config.database, schema: schema)
            let change = try await Self.planner(AccountName(user), on: session, server).change(.readOnly, in: place)
            #expect(change.proposal.missing == [
                "USAGE ON SCHEMA \(s) WITH GRANT OPTION", "SELECT ON ALL TABLES IN SCHEMA \(s) WITH GRANT OPTION",
            ])
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean("DROP SCHEMA \(s) CASCADE", "DROP ROLE \(u), \(r)")
        await server.close()
    }

    /// `_` in the name of a database is a wildcard in a grant: the database
    /// beside it must stay closed.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlOpensOneDatabase(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name("o'd@d`é"), database = server.name("my_shop"), beside = database.replacingOccurrences(of: "_", with: "x")
        let account = AccountName(user, host: "%"), password = AccountServer.password()
        let text = String(try #require(server.dialect.dropUserSQL(username: user, host: "%")).dropFirst("DROP USER ".count))
        let (db, other) = (server.quoted(database), server.quoted(beside))
        func can(_ sql: String) async -> Bool { (try? await server.signIn(user, password, database: "", run: sql)) != nil }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE DATABASE \(other)", "CREATE TABLE \(db).orders (id int, total int)",
                "CREATE TABLE \(other).orders (id int)", "CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(password))",
                "GRANT UPDATE (total) ON \(db).orders TO \(text)"
            )
            let place = AccessObject(.database, database: database)
            var found = try await Self.set(.readOnly, of: account, in: place, on: server.session, server)
            #expect(Self.verbs(found) == [.read])
            #expect(await can("SELECT * FROM \(db).orders"))
            #expect(await !can("UPDATE \(db).orders SET total = 1"))
            #expect(await !can("SELECT * FROM \(other).orders"))

            _ = try await Self.set(.readWrite, of: account, in: place, on: server.session, server)
            #expect(await can("INSERT INTO \(db).orders VALUES (1, 1)"))
            found = try await Self.set(.noAccess, of: account, in: place, on: server.session, server)
            #expect(found.sources.isEmpty)
            #expect(await !can("SELECT * FROM \(db).orders"))
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(text)", "DROP DATABASE \(db)", "DROP DATABASE \(other)")
        await server.close()
    }

    /// A grant on a pattern beside the new one for the database: what it gave
    /// there still works.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlKeepsWhatAPatternGave(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name("app"), database = server.name("wide"), password = AccountServer.password()
        let text = String(try #require(server.dialect.dropUserSQL(username: user, host: "%")).dropFirst("DROP USER ".count))
        let db = server.quoted(database), pattern = server.quoted(database.replacingOccurrences(of: "_", with: #"\_"#) + "%")
        func can(_ sql: String) async -> Bool { (try? await server.signIn(user, password, database: "", run: sql)) != nil }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE TABLE \(db).orders (id int)",
                "CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(password))", "GRANT SELECT, CREATE ON \(pattern).* TO \(text)"
            )
            #expect(await can("CREATE TABLE \(db).before_change (id int)"))
            let place = AccessObject(.database, database: database)
            _ = try await Self.set(.readWrite, of: AccountName(user, host: "%"), in: place, on: server.session, server)
            #expect(await can("INSERT INTO \(db).orders VALUES (1)"))
            #expect(await can("CREATE TABLE \(db).after_change (id int)"))
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(text)", "DROP DATABASE \(db)")
        await server.close()
    }

    /// Of a grant for the database and one on a wider pattern the server uses
    /// the first alone, and the second once the first is gone.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlUsesAWiderGrantOnceTheNarrowOneIsGone(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = server.name("app"), database = server.name("my_shop"), password = AccountServer.password()
        let account = AccountName(user, host: "%"), place = AccessObject(.database, database: database)
        let text = String(try #require(server.dialect.dropUserSQL(username: user, host: "%")).dropFirst("DROP USER ".count))
        let escaped = database.replacingOccurrences(of: "_", with: #"\_"#), wide = #"my%\_"# + server.suffix
        let db = server.quoted(database)
        func can(_ sql: String) async -> Bool { (try? await server.signIn(user, password, database: "", run: sql)) != nil }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE TABLE \(db).orders (id int)",
                "CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(password))",
                "GRANT SELECT ON \(server.quoted(escaped)).* TO \(text)", "GRANT SELECT, INSERT, DROP ON \(server.quoted(wide)).* TO \(text)"
            )
            #expect(await can("SELECT * FROM \(db).orders"))
            #expect(await !can("INSERT INTO \(db).orders VALUES (1)"))
            let planned = try await Self.planner(account, on: server.session, server).change(.noAccess, in: place)
            #expect(planned.proposal.uncovered.map(\.object.database) == [wide])
            _ = try await Self.set(.noAccess, of: account, in: place, on: server.session, server)
            #expect(await can("INSERT INTO \(db).orders VALUES (1)"))
            // A new grant for the database puts the wider one out of use.
            _ = try await Self.set(.readOnly, of: account, in: place, on: server.session, server)
            #expect(await can("SELECT * FROM \(db).orders"))
            #expect(await !can("INSERT INTO \(db).orders VALUES (2)"))
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(text)", "DROP DATABASE \(db)")
        await server.close()
    }
}

/// Apart from the other engines for the reason `UserAccessSQLServerTests`
/// gives.
@Suite("Access change on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct AccessChangeSQLServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginGetsAUserAndReads(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let login = server.name("o'd]d é"), database = server.name("sh]o'p"), password = AccountServer.password()
        let (l, db) = (server.quoted(login), server.quoted(database))
        let bound = server.session.requiring(database: database), account = AccountName(login)
        func can(_ sql: String) async -> Bool { (try? await server.signIn(login, password, database: database, run: sql)) != nil }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE LOGIN \(l) WITH PASSWORD = N'\(password)'", "CREATE TABLE \(db).dbo.orders (id int)",
                "USE \(db)"
            )
            let whole = AccessObject(.database, database: database), schema = AccessObject(.schema, database: database, schema: "dbo")
            var found = try await AccessChangeServerTests.set(.readOnly, of: account, in: whole, on: bound, server)
            #expect(found.sources.map(\.entry.roles) == [[AccountName("db_datareader", database: database)]])
            #expect(await can("SELECT * FROM dbo.orders"))
            #expect(await !can("INSERT INTO dbo.orders VALUES (1)"))

            _ = try await AccessChangeServerTests.set(.readWrite, of: account, in: schema, on: bound, server)
            #expect(await can("INSERT INTO dbo.orders VALUES (1)"))
            // The role on the whole database is left, and named.
            found = try await AccessChangeServerTests.set(.noAccess, of: account, in: schema, on: bound, server)
            #expect(found.sources.map(\.entry.roles) == [[AccountName("db_datareader", database: database)]])
            #expect(await can("SELECT * FROM dbo.orders"))
            found = try await AccessChangeServerTests.set(.noAccess, of: account, in: whole, on: bound, server)
            #expect(found.sources.isEmpty)
            #expect(await !can("SELECT * FROM dbo.orders"))
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "USE [master]", "ALTER DATABASE \(db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(db)", "DROP LOGIN \(l)"
        )
        await server.close()
    }

    /// What another user granted. The sheet says that it may stay, because the
    /// documentation does not settle which grantor a REVOKE without AS takes.
    /// Here it is expected to stay; when it does not, the forecast can be firm.
    @Test(arguments: TestServer.sqlServerFamily)
    func whatAnotherUserGrantedMayStay(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let lead = server.name("lead"), login = server.name("app"), database = server.name("grantors"), password = AccountServer.password()
        let (g, l, db) = (server.quoted(lead), server.quoted(login), server.quoted(database))
        let bound = server.session.requiring(database: database)
        func can(_ sql: String) async -> Bool { (try? await server.signIn(login, password, database: database, run: sql)) != nil }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE TABLE \(db).dbo.orders (id int)", "CREATE LOGIN \(g) WITH PASSWORD = N'\(password)'",
                "CREATE LOGIN \(l) WITH PASSWORD = N'\(password)'",
                "EXEC \(db).sys.sp_executesql N'CREATE USER \(g) FOR LOGIN \(g); CREATE USER \(l) FOR LOGIN \(l)'",
                "EXEC \(db).sys.sp_executesql N'GRANT SELECT ON dbo.orders TO \(g) WITH GRANT OPTION'", "USE \(db)"
            )
            try await server.signIn(lead, password, database: database, run: "GRANT SELECT ON dbo.orders TO \(l)")
            #expect(await can("SELECT * FROM dbo.orders"))
            let place = AccessObject(.schema, database: database, schema: "dbo")
            let planner = try await AccessChangeServerTests.planner(AccountName(login), on: bound, server)
            let change = planner.change(.noAccess, in: place)
            #expect(change.staying.doubtful.map(\.entry.grant.grantor?.name) == [lead])
            #expect(try await change.apply(on: bound, presenter: nil))
            let found = try await AccessChangeServerTests.planner(AccountName(login), on: bound, server).access(to: place)
            let canRead = await can("SELECT * FROM dbo.orders")
            #expect(canRead)
            #expect((change.difference(from: found) != nil) == canRead)
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "USE [master]", "ALTER DATABASE \(db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(db)", "DROP LOGIN \(l)",
            "DROP LOGIN \(g)"
        )
        await server.close()
    }
}
