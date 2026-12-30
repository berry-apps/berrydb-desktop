import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// The statements that read accounts, on all engines.
@Suite("User access: statements")
struct UserAccessStatementTests {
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
        let catalog = ScriptedCatalog([("AS found", rolesExist)])
        let scope = AccessScope(reader: AccountName("me"), database: Self.odd, product: product)
        let holders = [AccountName(Self.odd, host: "%"), AccountName(Self.odd, database: Self.odd)]
        _ = try await dialect.accessScope(catalog, database: Self.odd)
        _ = try await dialect.accounts(catalog, scope: scope)
        _ = try await dialect.memberships(catalog, scope: scope)
        _ = try await dialect.grants(to: holders, catalog, scope: scope)
        _ = try await dialect.grants(on: TableRef(database: Self.odd, name: Self.odd), catalog, scope: scope)
        let changing = try #require(dialect as? any AccessChanging)
        _ = try await changing.changeFacts(catalog, readerHolders: holders, scope: scope)
        if let reviewing = dialect as? any AccessReviewing { _ = try await reviewing.heldAccess(catalog, scope: scope) }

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
        func covers(_ pattern: String, _ database: String) -> Bool { scope.covers(pattern, database: database) }
        #expect(covers("shop", "shop"))
        #expect(!covers("shop", "shop2"))
        #expect(covers("shop%", "shop2"))
        #expect(covers("%", ""))
        #expect(covers("s_op", "shop"))
        #expect(covers(#"s\_op"#, "s_op"))
        #expect(!covers(#"s\_op"#, "shop"))
        #expect(covers("a%b%c", "axxbyyc"))
        #expect(!covers("a%b%c", "axxbyy"))
        let literal = AccessScope(reader: AccountName("me"), product: .mysql(matchesWildcards: false))
        #expect(!literal.covers("shop%", database: "shop2"))
        let sqlServer = AccessScope(reader: AccountName("me"), product: .sqlServer)
        #expect(!sqlServer.covers("s_op", database: "shop"))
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

    /// A reader of `mysql.user` alone gets the list without what is in the
    /// other tables. A review is told that the memberships were refused.
    @Test(arguments: [("8.4.11", true), ("5.7.44", false), ("8.0.11-TiDB-v7.5.0", false)] as [(String, Bool)])
    func theVersionTellsWhetherAServerHasRoles(version: String, hasRoles: Bool) async throws {
        let accounts = ActivityRows(columns: ["name", "host", "plugin", "superuser", "locked", "is_role"], rows: [
            [.text("app"), .text("%"), .text("caching_sha2_password"), .int(0), .text("N"), .null],
        ])
        let catalog = ScriptedCatalog(
            [("AS superuser", accounts), ("AS found", ActivityRows(columns: ["version", "found"], rows: [[.text(version), .int(0)]]))],
            failing: [("mysql.role_edges", DriverError.queryFailed(message: "denied", code: 1142))]
        )
        let scope = AccessScope(reader: AccountName("audit", host: "%"), missingPrivilege: "SELECT ON mysql.*", product: .mysql(matchesWildcards: true))
        #expect(try await MySQLDialect().accounts(catalog, scope: scope).map(\.name) == [AccountName("app", host: "%")])
        #expect(try await MySQLDialect().memberships(catalog, scope: scope).isEmpty)
        let refusal = AccessReadRefused(reader: "audit@%", privilege: "SELECT ON mysql.*")
        if hasRoles {
            await #expect(throws: refusal) { _ = try await MySQLDialect().reviewedMemberships(catalog, scope: scope) }
        } else {
            #expect(try await MySQLDialect().reviewedMemberships(catalog, scope: scope).isEmpty)
        }

        // Without the accounts there is nothing to show.
        let nothing = ScriptedCatalog([], failing: [("mysql.", DriverError.queryFailed(message: "denied", code: 1142))])
        await #expect(throws: refusal) { _ = try await MySQLDialect().memberships(nothing, scope: scope) }
    }

    /// A DENY can hide one table from a reader who sees all the others.
    @Test(arguments: ["SELECT ON mysql.*", nil])
    func aRefusalIsTakenForNoneOnlyWhereThePageSaysSo(missing: String?) async throws {
        let accounts = ActivityRows(columns: ["name", "host", "plugin", "superuser", "locked", "is_role"], rows: [
            [.text("app"), .text("%"), .text("mysql_native_password"), .int(0), .text("N"), .text("N")],
        ])
        let catalog = ScriptedCatalog(
            [("AS superuser", accounts), ("AS found", ActivityRows(columns: ["version", "found"], rows: [[.text("13.1.2-MariaDB"), .int(0)]]))],
            failing: [("mysql.global_priv", DriverError.queryFailed(message: "denied", code: 1142))]
        )
        let app = AccountName("app", host: "%"), scope = AccessScope(reader: AccountName("audit", host: "%"), missingPrivilege: missing, product: .mariadb)
        let dialect = MySQLDialect()
        if missing != nil {
            #expect(try await dialect.accounts(catalog, scope: scope).map(\.name) == [app])
            #expect(try await dialect.grants(to: [app], catalog, scope: scope).isEmpty)
        } else {
            await #expect(throws: AccessReadRefused.self) { _ = try await dialect.accounts(catalog, scope: scope) }
            await #expect(throws: AccessReadRefused.self) { _ = try await dialect.grants(to: [app], catalog, scope: scope) }
        }
    }

    /// A server that was not upgraded has the version and not the table. The
    /// roles are then in the columns of `mysql.user`.
    @Test func aTableThatIsNotThereIsDoneWithout() async throws {
        let app = AccountName("app", host: "%"), staff = AccountName("staff", host: "")
        func catalog(_ version: String) -> ScriptedCatalog {
            ScriptedCatalog(
                [
                    ("AS superuser", ActivityRows(columns: ["name", "host", "plugin", "superuser", "locked", "is_role"], rows: [
                        [.text("app"), .text("%"), .text("mysql_native_password"), .int(0), .text("N"), .text("N")],
                    ])),
                    ("AS found", ActivityRows(columns: ["version", "found"], rows: [[.text(version), .int(0)]])),
                    ("is_role = 'Y'", ActivityRows(columns: ["name", "host", "access", "entry_version", "version"], rows: [
                        [.text("staff"), .text(""), .int(512), .null, .text(version)],
                    ])),
                ],
                failing: ["mysql.global_priv", "mysql.role_edges"].map { ($0, DriverError.queryFailed(message: "no such table", code: 1146)) }
            )
        }
        let dialect = MySQLDialect(), old = catalog("11.8.10-MariaDB"), reader = AccountName("root", host: "localhost")
        let scope = AccessScope(reader: reader, product: .mariadb)
        #expect(try await dialect.accounts(old, scope: scope).map(\.name) == [app])
        #expect(try await dialect.grants(to: [staff], old, scope: scope) == [AccessGrant(staff, ["FILE"], on: .server)])

        let withoutRoles = catalog("8.4.11"), ofMySQL = AccessScope(reader: reader, product: .mysql(matchesWildcards: true))
        #expect(try await dialect.accounts(withoutRoles, scope: ofMySQL).map(\.name) == [app])
        #expect(try await dialect.memberships(withoutRoles, scope: ofMySQL).isEmpty)
    }

    /// `information_schema` has no row for what a role holds on the whole
    /// server.
    @Test func aRoleOfMariaDBHasItsPrivilegesOnTheServer() async throws {
        let staff = AccountName("staff", host: ""), everyone = AccountName("PUBLIC", host: "", isEveryone: true)
        let roles = ActivityRows(columns: ["name", "host", "access", "entry_version", "version"], rows: [
            // FILE, GRANT OPTION and CREATE USER; SELECT and INSERT; none.
            [.text("staff"), .text(""), .text("33555968"), .text("110810"), .text("11.8.10-MariaDB")],
            [.text("PUBLIC"), .text(""), .text("3"), .text("110810"), .text("11.8.10-MariaDB")],
            [.text("idle"), .text(""), .text("0"), .null, .text("11.8.10-MariaDB")],
        ])
        let catalog = ScriptedCatalog([
            ("AS found", ActivityRows(columns: ["version", "found"], rows: [[.text("11.8.10-MariaDB"), .int(1)]])), ("'$.is_role'", roles),
        ])
        let scope = AccessScope(reader: AccountName("root", host: "localhost"), everyone: [everyone], product: .mariadb)
        let ofStaff = AccessGrant(staff, ["FILE", "CREATE USER"], on: .server, isGrantable: true)
        let dialect = MySQLDialect()
        #expect(try await dialect.grants(to: [staff], catalog, scope: scope) == [ofStaff])
        #expect(dialect.statement(for: ofStaff, scope: scope) == "GRANT FILE, CREATE USER ON *.* TO `staff` WITH GRANT OPTION")
        let onTable = try await dialect.grants(on: TableRef(database: "shop", name: "orders"), catalog, scope: scope)
        #expect(onTable == [AccessGrant(everyone, ["SELECT", "INSERT"], on: .server)])
    }

    /// What the views list is there without the roles. A statement that was
    /// stopped is no answer about them.
    @Test func anErrorAboutTheRolesLeavesTheOtherGrants() async throws {
        let app = AccountName("app", host: "%"), scope = AccessScope(reader: AccountName("root", host: "localhost"), product: .mariadb)
        func grants(_ code: Int32, isStop: Bool = false) async throws -> [AccessGrant] {
            var fields = ServerErrorFields()
            fields.isStop = isStop
            let catalog = ScriptedCatalog(
                [("USER_PRIVILEGES", ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: [
                    [.text("server"), .null, .null, .null, .text("'app'@'%'"), .text("FILE"), .text("NO")],
                ]))],
                failing: [("is_role = 'Y'", DriverError.queryFailed(message: "failed", code: code, fields: fields))]
            )
            return try await MySQLDialect().grants(to: [app], catalog, scope: scope)
        }
        #expect(try await grants(1054) == [AccessGrant(app, ["FILE"], on: .server)])
        await #expect(throws: DriverError.self) { _ = try await grants(1969, isStop: true) }
    }

    /// The word that the table has for it is no privilege in a statement.
    @Test(arguments: [("Execute,Grant", "EXECUTE", " WITH GRANT OPTION"), ("Execute,Alter Routine", "EXECUTE, ALTER ROUTINE", "")])
    func aRoutineIsPassedOnByTheGrantOption(privileges: String, words: String, option: String) async throws {
        let app = AccountName("app", host: "%"), scope = AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: true))
        let catalog = ScriptedCatalog([
            ("mysql.procs_priv", ActivityRows(columns: ["name", "host", "db", "routine", "kind", "privileges"], rows: [
                [.text("app"), .text("%"), .text("shop"), .text("pay"), .text("PROCEDURE"), .text(privileges)],
            ])),
        ])
        let grants = try await MySQLDialect().grants(to: [app], catalog, scope: scope)
        #expect(grants.map { MySQLDialect().statement(for: $0, scope: scope) } == ["GRANT \(words) ON PROCEDURE `shop`.`pay` TO `app`@`%`\(option)"])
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
        let routine = AccessObject(.routine, database: "shop", name: "pay", classWord: "PROCEDURE")
        #expect(mysql.statement(for: AccessGrant(AccountName("r", host: ""), ["EXECUTE"], on: routine), scope: onMySQL)
            == "GRANT EXECUTE ON PROCEDURE `shop`.`pay` TO `r`")
    }

    /// The server takes a grant of its own scope in `master` alone, and
    /// `dbo` is neither made nor given a role.
    @Test func grantsOnTheServerAreCopiedForMaster() {
        let owner = AccountInfo(AccountName("owner")), dbo = AccountName("dbo", database: "shop")
        let scope = AccessScope(reader: AccountName("sa"), database: "shop", product: .sqlServer)
        let resolver = AccessResolver(scope: scope, rules: SQLServerDialect().accessRules, accounts: [owner], memberships: [
            RoleMembership(owner.name, in: AccountName("dbcreator")), RoleMembership(owner.name, in: dbo),
            RoleMembership(dbo, in: AccountName("db_owner", database: "shop")),
        ])
        let login = AccessObject(.principal, name: "audit", classWord: "LOGIN")
        let access = resolver.access(of: owner, grants: [
            AccessGrant(owner.name, ["CONNECT SQL"], on: .server), AccessGrant(dbo, ["CONNECT"], on: AccessObject(.database, database: "shop")),
            AccessGrant(owner.name, ["IMPERSONATE"], on: login),
        ])
        #expect(access.hasStatements)
        #expect(access.statements(dialect: SQLServerDialect()) == [
            "USE [master]", "ALTER SERVER ROLE [dbcreator] ADD MEMBER [owner]", "GRANT CONNECT SQL TO [owner]",
            "GRANT IMPERSONATE ON LOGIN::[audit] TO [owner]",
        ])
    }

    /// A copy that leaves the options out gives more than the original: a
    /// member inherits unless the statement says that it does not.
    @Test func aCopiedMembershipKeepsItsOptions() {
        let app = AccountName("app"), staff = AccountName("staff")
        let since16 = RoleMembership(app, in: staff, isActive: false, isGrantable: true, allowsSetRole: true)
        #expect(PostgresDialect().statements(for: [since16])
            == [#"GRANT "staff" TO "app" WITH ADMIN TRUE, INHERIT FALSE, SET TRUE"#])
        #expect(PostgresDialect().statements(for: [RoleMembership(app, in: staff, isActive: false)]) == [#"GRANT "staff" TO "app""#])

        let user = AccountName("app", host: "%")
        let one = RoleMembership(user, in: AccountName("a", host: "%"), isGrantable: true, isDefault: true)
        let two = RoleMembership(user, in: AccountName("b", host: "%"), isDefault: true)
        let three = RoleMembership(user, in: AccountName("c", host: "%"), isActive: false)
        #expect(MySQLDialect().statements(for: [one, two, three]) == [
            "GRANT `a`@`%` TO `app`@`%` WITH ADMIN OPTION", "GRANT `b`@`%` TO `app`@`%`", "GRANT `c`@`%` TO `app`@`%`",
            "SET DEFAULT ROLE `a`@`%`, `b`@`%` TO `app`@`%`",
        ])
        let ofMariaDB = RoleMembership(user, in: AccountName("staff", host: ""), isDefault: true)
        #expect(MySQLDialect().statements(for: [ofMariaDB]) == ["GRANT `staff` TO `app`@`%`", "SET DEFAULT ROLE `staff` FOR `app`@`%`"])
    }

    // MARK: Dropping

    /// `DROP USER` on a role of MariaDB names the account of that name at
    /// the host `%`, and `DROP LOGIN` on a server role nothing at all.
    @Test func eachKindOfAccountIsDroppedByItsOwnStatement() {
        func role(_ name: AccountName) -> AccountInfo { AccountInfo(name, kind: .role, canSignIn: false) }
        let mysql = MySQLDialect(), sqlServer = SQLServerDialect(), postgres = PostgresDialect()
        #expect(mysql.dropStatement(for: role(AccountName("staff", host: ""))) == "DROP ROLE `staff`")
        #expect(mysql.dropStatement(for: role(AccountName("staff", host: "%"))) == "DROP USER `staff`@`%`")
        #expect(mysql.dropStatement(for: AccountInfo(AccountName("app", host: "10.0.%"))) == "DROP USER `app`@`10.0.%`")
        #expect(sqlServer.dropStatement(for: AccountInfo(AccountName("app"))) == "DROP LOGIN [app]")
        #expect(sqlServer.dropStatement(for: role(AccountName("sta]ff"))) == "DROP SERVER ROLE [sta]]ff]")
        #expect(sqlServer.dropStatement(for: AccountInfo(AccountName("app", database: "shop"))) == nil)
        #expect(postgres.dropStatement(for: role(AccountName("staff"))) == #"DROP ROLE "staff""#)
        for dialect in [mysql, sqlServer, postgres] as [any AccountReading] {
            #expect(dialect.dropStatement(for: AccountInfo(AccountName("own", host: "%"), isPermanent: true)) == nil)
        }
    }

    /// The confirmation asks for the name of the role.
    @Test func droppingAServerRoleIsDroppingAnAccount() {
        let drop = DangerGuard.classify("DROP SERVER ROLE [staff]", driver: .sqlserver)
        #expect(drop.map(\.effect) == [.accountDrop])
        #expect(drop.first?.typedName == "staff")
        #expect(DangerGuard.classify("ALTER SERVER ROLE [staff] ADD MEMBER [app]", driver: .sqlserver).map(\.effect) == [.privilege])
        #expect(DangerGuard.classify("CREATE SERVER ROLE [staff]", driver: .sqlserver).map(\.effect) == [.privilege])
        // SERVER alone is a source of foreign tables.
        #expect(DangerGuard.classify("DROP SERVER remote", driver: .postgres).map(\.effect) == [.schemaDrop(.drop)])
    }

    // MARK: What the catalogs say

    @Test func mysqlAccountsAreToldApart() async throws {
        let columns = ["name", "host", "plugin", "superuser", "locked", "is_role"]
        func row(_ name: String, host: String = "%", locked: String = "N", isRole: String = "N") -> [BerryValue] {
            [.text(name), .text(host), .text("caching_sha2_password"), .int(0), .text(locked), .text(isRole)]
        }
        let accounts = ActivityRows(columns: columns, rows: [
            row("app"), row("asleep", locked: "Y"), row("mysql.sys", locked: "Y"), row("staff", locked: "Y"),
        ])
        let catalog = ScriptedCatalog([
            ("mysql.user", accounts), ("AS found", ActivityRows(columns: ["found"], rows: [[.int(1)]])),
            ("DISTINCT FROM_USER", ActivityRows(columns: ["name", "host"], rows: [[.text("staff"), .text("%")]])),
        ])
        let scope = AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: true))
        let found = try await MySQLDialect().accounts(catalog, scope: scope)
        // A locked account others were granted is a role; a locked one alone
        // is not.
        #expect(found.map(\.kind) == [.password, .password, .password, .role])
        #expect(found.map(\.canSignIn) == [true, false, false, false])
        #expect(found.map(\.isPermanent) == [false, false, true, false])
    }

    /// The type of authentication says that a user comes in by the server, and
    /// a reader without a view of the logins cannot see by which one.
    @Test(arguments: [
        (.sqlServer, "VIEW ANY DEFINITION", true), (.azureSQLDatabase, nil, true), (.sqlServer, nil, false), (.sqlServer, "VIEW DEFINITION", false),
    ] as [(AccessScope.Product, String?, Bool)])
    func aHiddenLoginIsNotAMissingOne(product: AccessScope.Product, missing: String?, isHidden: Bool) async throws {
        func row(_ name: String, _ type: String, _ authentication: Int64) -> [BerryValue] {
            [.text(name), .text(type), .int(type == "R" ? 1 : 0), .int(authentication)]
        }
        let users = ActivityRows(columns: ["name", "type", "fixed", "authentication"], rows: [
            row("web", "S", 1), row("made", "S", 0), row("inside", "S", 2), row("DEV\\svc", "U", 3), row("ann@example.com", "E", 4),
            row("db_owner", "R", 0),
        ])
        let scope = AccessScope(reader: AccountName("app"), database: "shop", missingPrivilege: missing, product: product)
        let found = try await SQLServerDialect().accounts(ScriptedCatalog([("AS authentication", users)]), scope: scope)
        #expect(found.filter(\.hasHiddenLogin).map(\.name.name) == (isHidden ? ["web", "DEV\\svc"] : []))
        #expect(found.map(\.kind) == [
            .databaseUser(orphaned: !isHidden), .databaseUser(orphaned: false), .password, .windowsUser, .entraUser, .role,
        ])
        #expect(found.map(\.canSignIn) == [isHidden, false, true, true, true, false])
    }

    @Test func aLockedMariaDBAccountCannotSignIn() async throws {
        let accounts = ActivityRows(columns: ["name", "host", "plugin", "superuser", "locked", "is_role"], rows: [
            [.text("app"), .text("%"), .text("ed25519"), .int(0), .text("N"), .text("N")],
        ])
        let catalog = ScriptedCatalog([
            ("mysql.user", accounts), ("AS found", ActivityRows(columns: ["found"], rows: [[.int(1)]])),
            ("mysql.global_priv", ActivityRows(columns: ["name", "host"], rows: [[.text("app"), .text("%")]])),
        ])
        let scope = AccessScope(reader: AccountName("root", host: "%"), product: .mariadb)
        #expect(try await MySQLDialect().accounts(catalog, scope: scope).map(\.canSignIn) == [false])
    }

    /// `information_schema` shows a reader without the whole `mysql`
    /// database its own privileges alone, and the list would look complete.
    @Test(arguments: [("1", "SELECT ON mysql.*"), ("5", nil)] as [(String, String?)])
    func aMySQLReaderWhoSeesOnlyItselfIsTold(grantees: String, missing: String?) async throws {
        let catalog = ScriptedCatalog([
            ("CURRENT_USER()", ActivityRows(columns: ["reader", "version", "grantees"], rows: [[.text("app@%"), .text("8.4.0"), .text(grantees)]])),
        ])
        #expect(try await MySQLDialect().accessScope(catalog, database: nil).missingPrivilege == missing)
    }

    /// A mandatory role takes effect once it is activated, as any other.
    @Test(arguments: ["ON", "OFF"])
    func mandatoryRolesWaitForTheirActivation(value: String) async throws {
        let variables = ActivityRows(columns: ["Variable_name", "Value"], rows: [
            [.text("mandatory_roles"), .text("staff@%")], [.text("activate_all_roles_on_login"), .text(value)],
        ])
        let catalog = ScriptedCatalog([
            ("CURRENT_USER()", ActivityRows(columns: ["reader", "version", "grantees"], rows: [[.text("root@%"), .text("8.4.0"), .text("4")]])),
            ("SHOW GLOBAL VARIABLES", variables),
        ])
        let scope = try await MySQLDialect().accessScope(catalog, database: nil)
        #expect(scope.everyoneIsActive == (value == "ON"))
        let app = AccountInfo(AccountName("app", host: "%")), staff = AccountName("staff", host: "%", isEveryone: true)
        let resolver = AccessResolver(scope: scope, rules: MySQLDialect().accessRules, accounts: [app], memberships: [])
        let access = resolver.access(of: app, grants: [AccessGrant(staff, ["SELECT"], on: .server)])
        let expected: [String] = value == "ON" ? ["SELECT"] : []
        #expect(access.objects.map(\.effective) == [expected])
    }

    /// `Orders` and `orders` are two tables where names have a case, and the
    /// catalog answers for both.
    @Test(arguments: ["0", "1"])
    func grantsOfATableWithAnotherCaseAreItsOwnOnlyWhereCaseIsIgnored(mode: String) async throws {
        let accounts = ActivityRows(columns: ["name", "host", "plugin"], rows: [[.text("app"), .text("%"), .text("")]])
        let privileges = ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: [
            [.text("column"), .text("shop"), .text("Orders"), .text("total"), .text("'app'@'%'"), .text("SELECT"), .text("NO")],
        ])
        let catalog = ScriptedCatalog([
            ("AS mode", ActivityRows(columns: ["mode"], rows: [[.text(mode)]])), ("PRIVILEGE_TYPE", privileges), ("mysql.user", accounts),
        ])
        let scope = AccessScope(reader: AccountName("root", host: "%"), product: .mysql(matchesWildcards: true))
        let table = TableRef(database: "shop", name: "orders")
        let grants = try await MySQLDialect().grants(on: table, catalog, scope: scope)
        let expected: [String] = mode == "0" ? [] : ["orders"]
        #expect(grants.compactMap(\.object.name) == expected)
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
