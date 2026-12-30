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
        let schema = server.name("Sa'les"), table = server.name(#"or"ders"#), template = server.name("template")
        let (u, s, r) = (server.quoted(user), server.quoted(staff), server.quoted(readers))
        let place = "\(server.quoted(schema)).\(server.quoted(table))"
        do {
            try await server.run(
                "CREATE ROLE \(u) LOGIN VALID UNTIL '-infinity'", "CREATE ROLE \(s)", "CREATE ROLE \(r)", "GRANT \(s) TO \(u)", "GRANT \(r) TO \(s)",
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

            // The review counts the same grants, and reads every part. What
            // opens files, settings, roles and the tables of the system are
            // not in the lists of a user.
            let routine = "\(server.quoted(schema)).one", password = AccountServer.password()
            try await server.run(
                "GRANT EXECUTE ON FUNCTION pg_read_file(text) TO \(s)", "GRANT ALTER SYSTEM ON PARAMETER archive_command TO \(s)",
                "GRANT \(r) TO \(u) WITH ADMIN TRUE, INHERIT FALSE, SET FALSE", "GRANT SELECT ON pg_authid TO \(s)",
                "CREATE FUNCTION \(routine)() RETURNS int LANGUAGE sql AS 'SELECT 1'", "CREATE DATABASE \(server.quoted(template)) IS_TEMPLATE true"
            )
            func review(_ session: Session) async throws -> HeldAccess {
                try await server.directory.reading(session) { dialect, querying in
                    let reviewing = try #require(dialect as? any AccessReviewing)
                    return try await reviewing.heldAccess(querying, scope: dialect.accessScope(querying, database: nil))
                }
            }
            let held = try await review(server.session)
            let others = held.gaps.filter { if case .database = $0.subject { false } else { true } }
            #expect(others == [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)])
            #expect(held.gaps.contains(AccessGap(.database(template), .notChosen)))
            #expect(held.signIn.first { $0.account == AccountName(user) }?.expiry == .on(Date(timeIntervalSince1970: 0)))
            let setting = AccessObject(.server, name: "archive_command", classWord: "PARAMETER")
            #expect(held.grants.contains { $0.grant.holder == AccountName(staff) && $0.grant.object.name == "pg_read_file" })
            #expect(held.grants.contains(HeldGrant(AccessGrant(AccountName(staff), ["ALTER SYSTEM"], on: setting))))
            #expect(held.grantableRoles.contains { $0.member == AccountName(user) && $0.role == AccountName(readers) })
            let hashes = AccessObject(.table, database: object.database, schema: "pg_catalog", name: "pg_authid")
            #expect(held.grants.filter { $0.grant.object == hashes } == [HeldGrant(AccessGrant(AccountName(staff), ["SELECT"], on: hashes))])
            var counted = object
            counted.name = nil
            #expect(held.grants.contains(HeldGrant(AccessGrant(AccountName(readers), ["SELECT"], on: counted), count: 1, example: table)))
            counted.level = .column
            #expect(held.grants.contains(HeldGrant(AccessGrant(AccountName(user), ["UPDATE"], on: counted), count: 1, example: table)))
            // Nobody changed the routine, so PUBLIC may run it.
            counted.level = .routine
            let everyone = AccountName("PUBLIC", isEveryone: true)
            #expect(held.grants.contains(HeldGrant(AccessGrant(everyone, ["EXECUTE"], on: counted), count: 1, example: "one")))

            // An ordinary login sees the same.
            try await server.run("ALTER ROLE \(u) PASSWORD \(server.dialect.stringLiteral(password)) VALID UNTIL 'infinity'")
            let ordinary = try await server.manager.open(AccountServer.config(server.server, username: user, password: password))
            let seen = try await review(ordinary)
            await server.manager.close(ordinary.id)
            let holders = [user, staff, readers].map { AccountName($0) }
            #expect(seen.grants.filter { holders.contains($0.grant.holder) } == held.grants.filter { holders.contains($0.grant.holder) })
            #expect(seen.gaps.contains(AccessGap(.database(template), .notChosen)))
            #expect(!seen.gaps.contains { if case .reason = $0.cause { true } else { false } })
            #expect(seen.signIn.first { $0.account == AccountName(user) }?.expiry == .never)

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
            "ALTER DATABASE \(server.quoted(template)) IS_TEMPLATE false", "DROP DATABASE \(server.quoted(template))",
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

            // The review counts the same grants, and reads every part.
            try await server.run("ALTER USER \(try text(there)) IDENTIFIED BY '' PASSWORD EXPIRE NEVER")
            let held = try await server.directory.reading(server.session) { dialect, querying in
                let reviewing = try #require(dialect as? any AccessReviewing)
                return try await reviewing.heldAccess(querying, scope: dialect.accessScope(querying, database: nil))
            }
            #expect(held.gaps == [AccessGap(.otherKinds, .notRead)])
            #expect(MySQLVersion(held.version).isMariaDB == server.isMariaDB && held.version?.isEmpty == false)
            #expect(held.grants.contains(HeldGrant(AccessGrant(role, ["SELECT"], on: object))))
            let orders = AccessObject(.table, database: database)
            #expect(held.grants.contains(HeldGrant(AccessGrant(there, ["INSERT"], on: orders), count: 1, example: "orders")))
            #expect(held.signIn.first { $0.account == here }?.hasEmptyPassword == false)
            #expect(held.signIn.first { $0.account == there } == SignInFacts(there, hasEmptyPassword: true, expiry: .never))
            #expect(!held.signIn.contains { $0.account == role })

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

    /// `information_schema` of MariaDB has no row for it.
    @Test(arguments: TestServer.mysqlFamily.filter { $0.label.contains("MARIADB") })
    func aRoleOfMariaDBGivesWhatItHoldsOnTheServer(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = AccountName(server.name("app"), host: "%"), role = AccountName(server.name("ops"), host: "")
        let userText = "\(server.quoted(user.name))@'%'", roleText = server.quoted(role.name)
        do {
            try await server.run(
                "CREATE USER \(userText)", "CREATE ROLE \(roleText)", "GRANT FILE, CREATE USER ON *.* TO \(roleText)",
                "GRANT \(roleText) TO \(userText)", "SET DEFAULT ROLE \(roleText) FOR \(userText)"
            )
            let found = try #require(try await server.access(of: user).objects.first { $0.object == .server })
            #expect(Set(found.effective) == ["CREATE USER", "FILE"])
            #expect(Set(found.entries.map(\.path)) == [[role]])
            let review = try await server.directory.review(on: server.session)
            let ofUser = review.risks.filter { $0.account == user }
            #expect(ofUser.contains { $0.kind == .reachesFiles && $0.path == [role] && $0.isActive })
            #expect(ofUser.contains { $0.kind == .changesAccounts && $0.path == [role] })
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(userText)", "DROP ROLE \(roleText)")
        await server.close()
    }

    /// The server lists the grant as before. DENY is new in 13.1, and before
    /// that the account has its grant and no gap.
    @Test(arguments: TestServer.mysqlFamily.filter { $0.label.contains("MARIADB") })
    func aDenialOfMariaDBIsRead(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let user = AccountName(server.name("app"), host: "%"), userText = "\(server.quoted(user.name))@'%'"
        do {
            let version = MySQLVersion(try await server.run("SELECT VERSION()").first?.first?.displayString)
            let canDeny = (version.major, version.minor) >= (13, 1)
            try await server.run("CREATE USER \(userText)", "GRANT FILE, PROCESS ON *.* TO \(userText)")
            if canDeny { try await server.run("DENY FILE ON *.* TO \(userText)") }
            let held = try await server.directory.reading(server.session) { dialect, querying in
                let reviewing = try #require(dialect as? any AccessReviewing)
                return try await reviewing.heldAccess(querying, scope: dialect.accessScope(querying, database: nil))
            }
            let ofUser = held.grants.map(\.grant).filter { $0.holder == user }
            #expect(ofUser.filter { $0.kind == .granted }.map { Set($0.privileges) } == [["FILE", "PROCESS"]])
            #expect(ofUser.filter { $0.kind == .denied } == (canDeny ? [AccessGrant(user, ["FILE"], on: .server, kind: .denied)] : []))
            #expect(held.gaps == [AccessGap(.otherKinds, .notRead)])
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(userText)")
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

    /// With some of the grant tables the list of accounts is whole, and of
    /// the grants there are only the reader's own.
    @Test(arguments: TestServer.mysqlFamily)
    func aReaderOfSomeGrantTablesIsNotToldThatNothingWasFound(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("audit"), password = AccountServer.password()
        let text = "\(server.dialect.stringLiteral(name))@'%'"
        do {
            try await server.run(
                "CREATE USER \(text) IDENTIFIED BY \(server.dialect.stringLiteral(password))", "GRANT SELECT ON mysql.user TO \(text)",
                "GRANT SELECT ON mysql.proxies_priv TO \(text)", "GRANT SELECT ON mysql.procs_priv TO \(text)"
            )
            let session = try await server.manager.open(AccountServer.config(server.server, username: name, password: password, database: ""))
            let review = try await server.directory.review(on: session)
            await server.manager.close(session.id)
            #expect(review.listing.accounts.contains { $0.name == AccountName(name, host: "%") } && review.listing.accounts.count > 1)
            let gap = AccessGap.Cause.reason(.missingRight("SELECT ON mysql.*"))
            for kind in [AccessRisk.Kind.reachesFiles, .changesAccounts, .openToEveryone] where !review.risks.contains(where: { $0.kind == kind }) {
                #expect(review.outcomes[kind] == .notChecked(gap), "\(kind)")
            }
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
