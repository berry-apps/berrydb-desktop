import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// The statements that read accounts, on all engines.
@Suite("User access: statements")
struct UserAccessStatementTests {
    /// Answers with prepared rows and keeps what it was asked.
    private actor Catalog: ActivityQuerying {
        private(set) var statements: [String] = []
        private let answers: [(String, ActivityRows)]

        init(_ answers: [(String, ActivityRows)] = []) { self.answers = answers }

        func rows(_ statement: String) async throws -> ActivityRows {
            statements.append(statement)
            return answers.first { statement.contains($0.0) }?.1 ?? ActivityRows(columns: [], rows: [])
        }
    }

    static let odd = #"o'dd"`na]me\@ é"#
    static let products: [AccessScope.Product] = [
        .postgres(version: 150_000), .postgres(version: 160_000), .mysql(matchesWildcards: true), .mysql(matchesWildcards: false),
        .mariadb, .sqlServer, .azureSQLDatabase,
    ]

    private static func dialect(_ product: AccessScope.Product) -> (any AccountReading, DriverID) {
        switch product {
        case .postgres: (PostgresDialect(), .postgres)
        case .mysql, .mariadb: (MySQLDialect(), .mysql)
        case .sqlServer, .azureSQLDatabase: (SQLServerDialect(), .sqlserver)
        }
    }

    /// Nothing the view sends may change the server, whatever a name holds,
    /// and on a production connection none of it may stop to ask.
    @Test(arguments: products)
    func everyStatementOnlyReads(product: AccessScope.Product) async throws {
        let (dialect, driver) = Self.dialect(product)
        let rolesExist = ActivityRows(columns: ["found"], rows: [[.int(1)]])
        let catalog = Catalog([("AS found", rolesExist)])
        let scope = AccessScope(reader: AccountName("me"), database: Self.odd, product: product)
        let holders = [AccountName(Self.odd, host: "%"), AccountName(Self.odd, database: Self.odd)]
        _ = try await dialect.accessScope(catalog, database: Self.odd)
        _ = try await dialect.accounts(catalog, scope: scope)
        _ = try await dialect.memberships(catalog, scope: scope)
        _ = try await dialect.grants(to: holders, catalog, scope: scope)
        _ = try await dialect.grants(on: TableRef(database: Self.odd, name: Self.odd), catalog, scope: scope)

        let sent = await catalog.statements
        #expect(sent.count >= 5)
        for sql in sent {
            let level = DangerGuard.classify(
                sql, isProduction: true, driver: driver, target: WriteTarget(sessionID: UUID(), connectionName: "Shop", databaseName: "shop", driver: driver)
            )
            #expect(level == .safe, "\(sql)")
        }
    }

    @Test func aRefusedGrantTableNamesThePrivilege() async throws {
        struct Refusing: ActivityQuerying {
            func rows(_ statement: String) async throws -> ActivityRows {
                throw DriverError.queryFailed(message: "SELECT command denied to user 'app'@'%' for table 'user'", code: 1142)
            }
        }
        let scope = AccessScope(reader: AccountName("app", host: "%"), product: .mariadb)
        let expected = AccessReadRefused(reader: "app@%", privilege: "SELECT ON mysql.*")
        await #expect(throws: expected) { _ = try await MySQLDialect().accounts(Refusing(), scope: scope) }
        await #expect(throws: expected) { _ = try await MySQLDialect().memberships(Refusing(), scope: scope) }
    }

    // MARK: MySQL

    @Test func theDatabaseOfAMySQLGrantIsAPattern() {
        let scope = AccessScope(reader: AccountName("me"), product: .mysql(matchesWildcards: true))
        func covers(_ pattern: String, _ database: String) -> Bool { MySQLDialect.covers(pattern, database: database, scope: scope) }
        #expect(covers("shop", "shop"))
        #expect(!covers("shop", "shop2"))
        #expect(covers("shop%", "shop2"))
        #expect(covers("%", ""))
        #expect(covers("s_op", "shop"))
        #expect(covers(#"s\_op"#, "s_op"))
        #expect(!covers(#"s\_op"#, "shop"))
        #expect(covers("a%b%c", "axxbyyc"))
        #expect(!covers("a%b%c", "axxbyy"))
        #expect(!MySQLDialect.covers("shop%", database: "shop2", scope: AccessScope(reader: AccountName("me"), product: .mysql(matchesWildcards: false))))
    }

    @Test func mysqlNamesAreSplitAtTheLastSign() {
        #expect(MySQLDialect.account("a@b@10.0.%") == AccountName("a@b", host: "10.0.%"))
        #expect(MySQLDialect.roles("'role1'@'%',`role2`,role3@localhost") == [
            AccountName("role1", host: "%", isEveryone: true), AccountName("role2", host: "%", isEveryone: true),
            AccountName("role3", host: "localhost", isEveryone: true),
        ])
        #expect(MySQLDialect.roles("").isEmpty)
    }

    @Test func partialRevokesAreDenials() {
        let holder = AccountName("app", host: "%")
        let found = MySQLDialect.restrictions(#"[{"Database": "mysql", "Privileges": ["SELECT", "INSERT"]}]"#, of: holder)
        #expect(found == [
            AccessGrant(holder, ["SELECT", "INSERT"], on: AccessObject(.database, database: "mysql"), kind: .denied),
        ])
    }

    // MARK: Statements to copy

    @Test func copiedStatementsQuoteEveryName() throws {
        let table = AccessObject(.table, database: "shop", schema: "sa]les", name: #"or"ders"#)
        let postgres = PostgresDialect(), sqlServer = SQLServerDialect(), mysql = MySQLDialect()
        let version = AccessScope(reader: AccountName("me"), database: "shop", product: .postgres(version: 170_000))
        let onServer = AccessScope(reader: AccountName("me"), database: "shop", product: .sqlServer)
        let onMySQL = AccessScope(reader: AccountName("me"), product: .mysql(matchesWildcards: true))

        #expect(postgres.statement(for: AccessGrant(AccountName(#"a"b"#), ["SELECT"], on: table, isGrantable: true), scope: version)
            == #"GRANT SELECT ON TABLE "sa]les"."or""ders" TO "a""b" WITH GRANT OPTION"#)
        #expect(sqlServer.statement(for: AccessGrant(AccountName("a]b", database: "shop"), ["SELECT"], on: table, kind: .denied), scope: onServer)
            == #"DENY SELECT ON OBJECT::[sa]]les].[or"ders] TO [a]]b]"#)
        let column = AccessObject(.column, database: "sh`op", name: "orders", column: "to`tal")
        let perColumn = try #require(mysql.statement(for: AccessGrant(AccountName("a'b", host: "%"), ["SELECT"], on: column), scope: onMySQL))
        #expect(perColumn.hasPrefix("GRANT SELECT (`to``tal`) ON `sh``op`.`orders` TO "))
        let routine = AccessObject(.routine, database: "shop", name: "pay", routineKind: "PROCEDURE")
        #expect(mysql.statement(for: AccessGrant(AccountName("r", host: ""), ["EXECUTE"], on: routine), scope: onMySQL)
            == "GRANT EXECUTE ON PROCEDURE `shop`.`pay` TO `r`")
    }

    /// What comes through a role or from everybody is not the account's own.
    @Test func onlyTheOwnPrivilegesAreCopied() {
        let app = AccountInfo(AccountName("app")), user = AccountName("app", database: "shop")
        let staff = AccountName("staff", database: "shop")
        let scope = AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer)
        let orders = AccessObject(.table, database: "shop", schema: "dbo", name: "orders")
        let resolver = AccessResolver(scope: scope, rules: SQLServerDialect().accessRules, accounts: [app], memberships: [
            RoleMembership(app.name, in: user), RoleMembership(user, in: staff),
        ])
        let access = resolver.access(of: app, grants: [
            AccessGrant(user, ["SELECT"], on: orders), AccessGrant(staff, ["DELETE"], on: orders),
        ])
        #expect(access.statements(dialect: SQLServerDialect()) == [
            "USE [shop]", "CREATE USER [app] FOR LOGIN [app]", "ALTER ROLE [staff] ADD MEMBER [app]",
            "GRANT SELECT ON OBJECT::[dbo].[orders] TO [app]",
        ])
    }
}
