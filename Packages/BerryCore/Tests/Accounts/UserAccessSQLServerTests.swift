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
        let name = server.name("reader"), other = server.name("other"), database = server.name("seen"), password = AccountServer.password()
        let (r, o, db) = (server.quoted(name), server.quoted(other), server.quoted(database))
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "CREATE LOGIN \(r) WITH PASSWORD = N'\(password)'", "CREATE LOGIN \(o) WITH PASSWORD = N'\(password)'",
                "EXEC \(db).sys.sp_executesql N'CREATE USER \(r) FOR LOGIN \(r); GRANT VIEW DEFINITION TO \(r)'",
                "EXEC \(db).sys.sp_executesql N'CREATE USER \(o) FOR LOGIN \(o); CREATE USER made WITHOUT LOGIN'"
            )
            let session = try await server.manager.open(AccountServer.config(server.server, username: name, password: password, database: "master"))
            let listing = try await server.directory.accounts(on: session)
            #expect(listing.scope.missingPrivilege == "VIEW ANY DEFINITION")
            #expect(listing.scope.reader == AccountName(name))
            // The user of a login that it does not see is no user without one.
            let users = try await server.directory.accounts(on: session.requiring(database: database)).accounts
                .filter { $0.name.database == database }
            let hidden = try #require(users.first { $0.name.name == other }), made = try #require(users.first { $0.name.name == "made" })
            #expect(hidden.hasHiddenLogin && hidden.canSignIn && hidden.kind == .databaseUser(orphaned: false))
            #expect(!made.hasHiddenLogin && !made.canSignIn && made.kind == .databaseUser(orphaned: false))
            #expect(!users.contains { $0.name.name == name })
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "ALTER DATABASE \(db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(db)", "DROP LOGIN \(r)", "DROP LOGIN \(o)"
        )
        await server.close()
    }

    /// What everybody holds by installation is no finding, in the databases of
    /// the server and in a new one.
    @Test(arguments: TestServer.sqlServerFamily)
    func sqlServerIsNotOpenFromTheStart(server: TestServer) async throws {
        let server = try await AccountServer(server), database = server.name("fresh")
        do {
            try await server.run("CREATE DATABASE \(server.quoted(database))")
            for name in ["master", "msdb", "tempdb", database] {
                let session = try await server.manager.open(AccountServer.config(
                    server.server, username: server.server.username, password: server.server.password, database: name
                ))
                let review = try await server.directory.review(on: session)
                #expect(review.risks.filter { $0.kind == .openToEveryone } == [], "\(name)")
                await server.manager.close(session.id)
            }
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "USE [master]", "ALTER DATABASE \(server.quoted(database)) SET SINGLE_USER WITH ROLLBACK IMMEDIATE",
            "DROP DATABASE \(server.quoted(database))"
        )
        await server.close()
    }

    /// An administrator is shown every part. The holder of the grants asks for
    /// the same and is told what it does not see.
    @Test(arguments: TestServer.sqlServerFamily)
    func sqlServerReviewsAllLogins(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let login = server.name("runner"), user = server.name("us]er"), database = server.name("trusted"), password = AccountServer.password()
        let role = server.name("team")
        let (l, u, r, db) = (server.quoted(login), server.quoted(user), server.quoted(role), server.quoted(database))
        func held(_ session: Session, in database: String) async throws -> HeldAccess {
            try await server.directory.reading(session) { dialect, querying in
                let reviewing = try #require(dialect as? any AccessReviewing)
                return try await reviewing.heldAccess(querying, scope: dialect.accessScope(querying, database: database))
            }
        }
        do {
            try await server.run(
                "CREATE DATABASE \(db)", "ALTER DATABASE \(db) SET TRUSTWORTHY ON", "CREATE TABLE \(db).dbo.orders (id int)",
                "CREATE LOGIN \(l) WITH PASSWORD = N'\(password)'",
                "EXEC \(db).sys.sp_executesql N'CREATE USER \(u) FOR LOGIN \(l); GRANT SELECT ON dbo.orders TO \(u)'",
                "EXEC \(db).sys.sp_executesql N'CREATE ROLE readers AUTHORIZATION \(u)'",
                "CREATE SERVER ROLE \(r) AUTHORIZATION \(l)",
                "USE [master]", "CREATE USER \(u) FOR LOGIN \(l)", "GRANT EXECUTE ON xp_cmdshell TO \(u)"
            )
            let all = try await held(server.session, in: database)
            // The images are Linux, which does not have the programs.
            #expect(all.gaps.filter { $0.cause != .notChosen } == [
                AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead), AccessGap(.programs, .reason(.engineHasNone)),
            ])
            #expect(all.version?.contains(".") == true)
            #expect(all.gaps.contains(AccessGap(.database("master"), .notChosen)))
            #expect(!all.gaps.contains(AccessGap(.database(database), .notChosen)))
            #expect(all.trustedDatabases.contains(TrustedDatabase(database, isOwnerAdministrator: true)))
            #expect(all.signIn.first { $0.account == AccountName(login) }
                == SignInFacts(AccountName(login), expiry: .never, followsPolicy: true))
            #expect(!all.grants.contains { $0.grant.object.database == "master" })
            let team = AccessObject(.principal, name: role, classWord: "SERVER ROLE")
            #expect(all.grants.contains(HeldGrant(AccessGrant(AccountName(login), [], on: team, kind: .owned))))
            let readers = AccessObject(.principal, database: database, name: "readers", classWord: "ROLE")
            #expect(all.grants.contains(HeldGrant(AccessGrant(AccountName(user, database: database), [], on: readers, kind: .owned))))
            let tables = AccessObject(.table, database: database, schema: "dbo")
            let reading = AccessGrant(AccountName(user, database: database), ["SELECT"], on: tables)
            #expect(all.grants.contains(HeldGrant(reading, count: 1, example: "orders")))

            let session = try await server.manager.open(AccountServer.config(server.server, username: login, password: password, database: "master"))
            let some = try await held(session, in: database)
            let missing = AccessGap.Cause.reason(.missingRight("VIEW ANY DEFINITION"))
            for subject in [AccessGap.Subject.accounts, .signIn, .trustedDatabases] {
                #expect(some.gaps.contains(AccessGap(subject, missing)))
            }
            // Everybody is told the version.
            #expect(some.version == all.version)
            #expect(some.trustedDatabases.first { $0.name == database }?.isOwnerAdministrator != false)
            #expect(some.gaps.contains(AccessGap(.programs, .reason(.engineHasNone))))
            #expect(some.gaps.contains(AccessGap(.otherDatabases, .reason(.missingRight("ALTER ANY DATABASE")))))
            await server.manager.close(session.id)
        } catch {
            Issue.record(error)
        }
        await server.connections.closeAll()
        await server.clean(
            "USE [master]", "DROP USER \(u)", "ALTER DATABASE \(db) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE \(db)",
            "DROP SERVER ROLE \(r)", "DROP LOGIN \(l)"
        )
        await server.close()
    }
}
