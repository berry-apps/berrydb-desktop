import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Changes the password of a throwaway account and signs in with it.
@Suite(
    "Password change on real servers", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty || !TestServer.mysqlFamily.isEmpty)
)
struct PasswordChangeServerTests {
    /// Signs in as `name`, and expects `old` to be refused by then.
    static func expectOnly(_ new: String, insteadOf old: String, as name: String, database: String? = nil, on server: AccountServer) async {
        await #expect(throws: Never.self) { try await server.signIn(name, new, database: database) }
        await #expect(throws: (any Error).self) { try await server.signIn(name, old, database: database) }
    }

    static func change(_ name: AccountName, to password: String, on session: Session, _ server: AccountServer) async throws -> PasswordChange {
        let listing = try await server.directory.accounts(on: session)
        let account = try #require(listing.accounts.first { $0.name == name })
        let change = try #require(try await server.directory.passwordChange(of: account, in: listing, on: session))
        #expect(try await change.apply(password, on: session, presenter: nil))
        return change
    }

    /// The password is one that SASLprep changes, so a verifier made without
    /// it, or with another key derivation, does not sign in.
    @Test(arguments: TestServer.postgresFamily)
    func postgresTakesTheVerifier(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name(#"o'dd "us`er]\é"#), quoted = server.quoted(name)
        let old = AccountServer.password(), new = AccountServer.password() + "\u{2163} mật'khẩu\\"
        do {
            try await server.run("CREATE ROLE \(quoted) LOGIN PASSWORD \(server.dialect.stringLiteral(old))")
            let change = try await Self.change(AccountName(name), to: new, on: server.session, server)
            #expect(change.method.value != .plain)
            #expect(!change.isOwn)
            await Self.expectOnly(new, insteadOf: old, as: name, on: server)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP ROLE \(quoted)")
        await server.close()
    }

    /// One's own password: the session goes on, and what is opened from it
    /// afterwards signs in with the new one.
    @Test(arguments: TestServer.postgresFamily)
    func theConnectionOfTheAccountGoesOn(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("own"), quoted = server.quoted(name)
        let old = AccountServer.password(), new = AccountServer.password()
        do {
            try await server.run("CREATE ROLE \(quoted) LOGIN PASSWORD \(server.dialect.stringLiteral(old))")
            let own = try await server.manager.open(AccountServer.config(server.server, username: name, password: old))
            let change = try await Self.change(AccountName(name), to: new, on: own, server)
            #expect(change.isOwn)
            #expect(try await rows("SELECT 1", on: own.connection).count == 1)
            let second = try await server.manager.open(own.config)
            #expect(try await rows("SELECT 1", on: second.connection).count == 1)
            await server.manager.close(second.id)
            await server.manager.close(own.id)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP ROLE \(quoted)")
        await server.close()
    }

    /// Two accounts have one name. The one at another host keeps its
    /// password, and the plugin stays the one the account had.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlChangesTheAccountOfOneHost(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("o'd@d`é"), old = AccountServer.password(), new = AccountServer.password() + "'\"é"
        let here = AccountName(name, host: "%"), there = AccountName(name, host: "10.1.2.3")
        func text(_ account: AccountName) throws -> String {
            let sql = try #require(server.dialect.dropUserSQL(username: account.name, host: account.host))
            return String(sql.dropFirst("DROP USER ".count))
        }
        func stored(_ host: String) async throws -> [[BerryValue]] {
            try await server.run("""
                SELECT plugin, HEX(authentication_string) FROM mysql.user
                WHERE User = \(server.dialect.stringLiteral(name)) AND Host = '\(host)'
                """)
        }
        do {
            for account in [here, there] { try await server.run("CREATE USER \(try text(account)) IDENTIFIED BY '\(old)'") }
            let (before, other) = (try await stored("%"), try await stored("10.1.2.3"))
            let change = try await Self.change(here, to: new, on: server.session, server)
            #expect(server.isMariaDB == (change.method.value == .nativeHash))
            // The one database an account without privileges can open.
            await Self.expectOnly(new, insteadOf: old, as: name, database: "information_schema", on: server)
            let after = try await stored("%")
            #expect(after.first?.first == before.first?.first)
            #expect(after != before)
            #expect(try await stored("10.1.2.3") == other)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP USER \(try text(here))", "DROP USER \(try text(there))")
        await server.close()
    }
}

/// Apart from the other engines for the reason `UserAccessSQLServerTests`
/// gives.
@Suite("Password change on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct PasswordChangeSQLServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginSignsInWithTheNewPassword(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("o'd]d é"), quoted = server.quoted(name)
        let old = AccountServer.password(), new = AccountServer.password() + "'é"
        do {
            try await server.run("CREATE LOGIN \(quoted) WITH PASSWORD = N'\(old)'")
            let change = try await PasswordChangeServerTests.change(AccountName(name), to: new, on: server.session, server)
            #expect(change.method == PasswordMethod(.plain))
            await PasswordChangeServerTests.expectOnly(new, insteadOf: old, as: name, database: "master", on: server)

            // The policy's refusal is the server's own, without the password.
            await #expect(throws: DriverError.self) {
                _ = try await PasswordChangeServerTests.change(AccountName(name), to: "short", on: server.session, server)
            }
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP LOGIN \(quoted)")
        await server.close()
    }

    /// A login without a right over others gives its old password, which the
    /// session has.
    @Test(arguments: TestServer.sqlServerFamily)
    func aLoginChangesItsOwn(server: TestServer) async throws {
        let server = try await AccountServer(server)
        let name = server.name("own"), quoted = server.quoted(name)
        let old = AccountServer.password(), new = AccountServer.password()
        do {
            try await server.run("CREATE LOGIN \(quoted) WITH PASSWORD = N'\(old)'")
            let own = try await server.manager.open(
                AccountServer.config(server.server, username: name, password: old, database: "master")
            )
            let change = try await PasswordChangeServerTests.change(AccountName(name), to: new, on: own, server)
            #expect(change.isOwn)
            #expect(change.method == PasswordMethod(.plain, needsCurrent: true))
            #expect(own.config.password == new)
            await PasswordChangeServerTests.expectOnly(new, insteadOf: old, as: name, database: "master", on: server)
            await server.manager.close(own.id)
        } catch {
            Issue.record(error)
        }
        await server.clean("DROP LOGIN \(quoted)")
        await server.close()
    }
}
