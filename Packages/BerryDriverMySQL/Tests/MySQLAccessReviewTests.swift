import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("What all accounts of MySQL and MariaDB hold")
struct MySQLAccessReviewTests {
    /// Texts that only one statement of the review has.
    private static let accounts = "AS superuser", wide = "information_schema.USER_PRIVILEGES", proxies = "mysql.proxies_priv"
    private static let counted = "information_schema.TABLE_PRIVILEGES", routines = "mysql.procs_priv", signIn = "AS is_empty"
    private static let settings = "SHOW GLOBAL VARIABLES", restrictions = "$.Restrictions", tables = "AS found"

    private static let app = AccountName("app", host: "%"), never = AccessGap(.otherKinds, .notRead)

    private static func scope(_ product: AccessScope.Product, everyone: [AccountName] = []) -> AccessScope {
        AccessScope(reader: AccountName("root", host: "localhost"), database: "shop", everyone: everyone, product: product)
    }

    /// Accounts as the server lists them. `plugin` nil is a role of MariaDB.
    private static func listing(_ accounts: (name: String, host: String, plugin: String?, isLocked: Bool)...) -> (String, ActivityRows) {
        let rows = accounts.map { account -> [BerryValue] in
            let isLocked = account.isLocked ? "Y" : "N", isRole = account.plugin == nil ? "Y" : "N"
            return [.text(account.name), .text(account.host), .text(account.plugin ?? ""), .int(0), .text(isLocked), .text(isRole)]
        }
        return (Self.accounts, ActivityRows(columns: ["name", "host", "plugin", "superuser", "locked", "is_role"], rows: rows))
    }

    private static let twoHosts = listing(("app", "%", "caching_sha2_password", false), ("app", "10.0.0.1", "caching_sha2_password", false))
    private static let hasTables = (tables, ActivityRows(columns: ["found"], rows: [[.int(1)]]))

    private static func read(
        _ catalog: ScriptedCatalog, _ scope: AccessScope = Self.scope(.mysql(matchesWildcards: true))
    ) async throws -> HeldAccess {
        try await MySQLDialect().heldAccess(catalog, scope: scope)
    }

    private static func failed(_ code: Int32, isRefusal: Bool = false) -> DriverError {
        var fields = ServerErrorFields()
        fields.isRefusal = isRefusal
        return .queryFailed(message: "secret", code: code, fields: fields)
    }

    // MARK: Statements

    @Test func theServerFindsOutWhetherAPasswordIsEmpty() {
        #expect(MySQLDialect.signIn == """
            SELECT u.User AS name, u.Host AS host,
                   CASE WHEN JSON_EXTRACT((SELECT User_attributes FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host), \
            '$.multi_factor_authentication') IS NOT NULL THEN NULL
                        WHEN u.plugin IN ('mysql_native_password', 'caching_sha2_password', 'sha256_password') THEN COALESCE(u.authentication_string, '') = ''
                        WHEN u.plugin IN ('auth_socket', 'unix_socket', 'mysql_no_login') THEN 0 END AS is_empty,
                   u.password_expired AS is_expired, u.password_lifetime AS lifetime
            FROM mysql.user u CROSS JOIN (SELECT CAST(NULL AS CHAR) AS User_attributes) missing
            ORDER BY u.User, u.Host
            LIMIT 50001
            """)
        #expect(MySQLDialect.mariaDBSignIn == """
            SELECT u.User AS name, u.Host AS host,
                   CASE WHEN JSON_EXISTS(p.Priv, '$.auth_or') THEN NULL
                        WHEN u.plugin IN ('', 'mysql_native_password') THEN COALESCE(u.authentication_string, '') = ''
                        WHEN u.plugin IN ('auth_socket', 'unix_socket', 'mysql_no_login') THEN 0 END AS is_empty,
                   u.password_expired AS is_expired, JSON_VALUE(p.Priv, '$.password_lifetime') AS lifetime
            FROM mysql.user u JOIN mysql.global_priv p ON p.User = u.User AND p.Host = u.Host
            ORDER BY u.User, u.Host
            LIMIT 50001
            """)
    }

    @Test func accountsWithoutAPrivilegeDoNotCountTowardsTheLimit() {
        let parts = MySQLDialect.wideGrants.components(separatedBy: "UNION ALL")
        #expect(parts.count == 2)
        for part in parts { #expect(part.contains("WHERE NOT (PRIVILEGE_TYPE = 'USAGE' AND IS_GRANTABLE = 'NO')")) }
        #expect(MySQLDialect.wideGrants.hasSuffix("ORDER BY grantee, level, db, privilege\nLIMIT 50001"))
    }

    @Test func theServerCountsTheGrantsOnTablesAndRoutines() {
        #expect(MySQLDialect.countedGrants == """
            SELECT 'table' AS level, MIN(TABLE_SCHEMA) AS db, MIN(CASE WHEN TABLE_SCHEMA = 'mysql' THEN TABLE_NAME END) AS name, \
            MIN(NULL) AS col, MIN(GRANTEE) AS grantee,
                   PRIVILEGE_TYPE AS privilege, IS_GRANTABLE AS grantable, COUNT(*) AS objects, MIN(TABLE_NAME) AS example
            FROM information_schema.TABLE_PRIVILEGES
            GROUP BY CAST(GRANTEE AS BINARY), CAST(TABLE_SCHEMA AS BINARY), CASE WHEN TABLE_SCHEMA = 'mysql' THEN TABLE_NAME END, \
            PRIVILEGE_TYPE, IS_GRANTABLE
            UNION ALL
            SELECT 'column' AS level, MIN(TABLE_SCHEMA) AS db, MIN(CASE WHEN TABLE_SCHEMA = 'mysql' THEN TABLE_NAME END) AS name, \
            MIN(CASE WHEN TABLE_SCHEMA = 'mysql' THEN COLUMN_NAME END) AS col, MIN(GRANTEE) AS grantee,
                   PRIVILEGE_TYPE AS privilege, IS_GRANTABLE AS grantable, COUNT(*) AS objects, MIN(TABLE_NAME) AS example
            FROM information_schema.COLUMN_PRIVILEGES
            GROUP BY CAST(GRANTEE AS BINARY), CAST(TABLE_SCHEMA AS BINARY), CASE WHEN TABLE_SCHEMA = 'mysql' THEN TABLE_NAME END, CASE WHEN TABLE_SCHEMA = 'mysql' THEN COLUMN_NAME END, \
            PRIVILEGE_TYPE, IS_GRANTABLE
            ORDER BY grantee, level, db, privilege
            LIMIT 50001
            """)
        #expect(MySQLDialect.countedRoutines == """
            SELECT User AS name, Host AS host, Db AS db, Routine_type AS kind, Proc_priv AS privileges,
                   COUNT(*) AS objects, MIN(Routine_name) AS example
            FROM mysql.procs_priv
            GROUP BY User, Host, Db, Routine_type, Proc_priv
            ORDER BY User, Host, Db, Routine_type, Proc_priv
            LIMIT 50001
            """)
    }

    /// Compared inside the server, once, and never among what comes back.
    @Test(arguments: [.mysql(matchesWildcards: true), .mysql(matchesWildcards: false), .mariadb] as [AccessScope.Product])
    func noStatementReturnsAPassword(product: AccessScope.Product) async throws {
        let catalog = ScriptedCatalog([Self.hasTables])
        _ = try await Self.read(catalog, Self.scope(product))
        let sent = await catalog.statements
        #expect(sent.contains { $0.contains(Self.signIn) })
        for sql in sent {
            let rest = sql.replacing("THEN COALESCE(u.authentication_string, '') = ''", with: "")
            #expect(!rest.contains("authentication_string") && !rest.lowercased().contains("password as"), "\(sql)")
            #expect(!sql.contains("*") || sql.contains("COUNT(*)"), "\(sql)")
        }
    }

    // MARK: What the grant tables say

    @Test func theSameNameOnAnotherHostIsAnotherAccount() async throws {
        let signIn = ActivityRows(columns: ["name", "host", "is_empty", "is_expired", "lifetime"], rows: [
            [.text("app"), .text("%"), .int(0), .text("N"), .null], [.text("app"), .text("10.0.0.1"), .int(1), .text("N"), .null],
        ])
        let wide = ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: [
            [.text("server"), .null, .null, .null, .text("'app'@'%'"), .text("USAGE"), .text("NO")],
            [.text("server"), .null, .null, .null, .text("'app'@'10.0.0.1'"), .text("FILE"), .text("NO")],
            [.text("server"), .null, .null, .null, .text("'app'@'10.0.0.1'"), .text("ROLE_ADMIN"), .text("NO")],
            [.text("server"), .null, .null, .null, .text("'APP'@'%'"), .text("SUPER"), .text("NO")],
        ])
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.signIn, signIn), (Self.wide, wide)]))
        let there = AccountName("app", host: "10.0.0.1")
        #expect(held.signIn == [
            SignInFacts(Self.app, hasEmptyPassword: false, expiry: .byServerDefault(days: nil)),
            SignInFacts(there, hasEmptyPassword: true, expiry: .byServerDefault(days: nil)),
        ])
        #expect(held.grants == [HeldGrant(AccessGrant(there, ["FILE", "ROLE_ADMIN"], on: .server))])
        #expect(held.gaps == [Self.never])
    }

    /// The server answers NULL for a method that does not tell, and no for one
    /// that has no password.
    @Test func whatAPasswordIsNotAskedForStaysUnknown() async throws {
        let listing = Self.listing(
            ("app", "%", "ed25519", false), ("batch", "%", "auth_socket", false), ("gone", "%", "mysql_native_password", true),
            ("staff", "", nil, false)
        )
        let signIn = ActivityRows(columns: ["name", "host", "is_empty", "is_expired", "lifetime"], rows: [
            [.text("app"), .text("%"), .null, .text("N"), .text("-1")], [.text("batch"), .text("%"), .int(0), .text("N"), .null],
            [.text("gone"), .text("%"), .int(1), .text("N"), .null], [.text("staff"), .text(""), .int(1), .text("N"), .null],
        ])
        let settings = ActivityRows(columns: ["Variable_name", "Value"], rows: [
            [.text("default_password_lifetime"), .text("0")], [.text("version"), .text("11.8.10-MariaDB")],
        ])
        let catalog = ScriptedCatalog([Self.hasTables, listing, (Self.signIn, signIn), (Self.settings, settings)])
        let held = try await Self.read(catalog, Self.scope(.mariadb))
        #expect(held.signIn == [
            SignInFacts(Self.app, hasEmptyPassword: nil, expiry: .byServerDefault(days: 0)),
            SignInFacts(AccountName("batch", host: "%"), hasEmptyPassword: false, expiry: nil),
        ])
        #expect(held.version == "11.8.10-MariaDB")
    }

    @Test(arguments: [
        ("Y", .int(30), .expired), ("N", .int(30), .after(days: 30)), ("N", .int(0), .never), ("N", .null, .byServerDefault(days: 90)),
        ("N", .text("-1"), .byServerDefault(days: 90)), ("N", .text("30"), .after(days: 30)),
    ] as [(String, BerryValue, SignInFacts.Expiry)])
    func aPasswordExpiresByItsAccountOrByTheServer(isExpired: String, lifetime: BerryValue, expiry: SignInFacts.Expiry) async throws {
        let signIn = ActivityRows(
            columns: ["name", "host", "is_empty", "is_expired", "lifetime"], rows: [[.text("app"), .text("%"), .int(0), .text(isExpired), lifetime]]
        )
        let settings = ActivityRows(columns: ["Variable_name", "Value"], rows: [[.text("default_password_lifetime"), .text("90")]])
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.signIn, signIn), (Self.settings, settings)]))
        #expect(held.signIn == [SignInFacts(Self.app, hasEmptyPassword: false, expiry: expiry)])
    }

    @Test func grantsKeepTheLevelOfWhatTheyAreOn() async throws {
        let counted = ActivityRows(columns: ["level", "db", "grantee", "privilege", "grantable", "objects", "example"], rows: [
            [.text("table"), .text("shop"), .text("'app'@'%'"), .text("SELECT"), .text("YES"), .int(120), .text("bills")],
            [.text("table"), .text("shop"), .text("'app'@'%'"), .text("USAGE"), .text("NO"), .int(1), .text("orders")],
            [.text("column"), .text("shop"), .text("'app'@'%'"), .text("UPDATE"), .text("NO"), .int(2), .text("orders")],
        ])
        let routines = ActivityRows(columns: ["name", "host", "db", "kind", "privileges", "objects", "example"], rows: [
            [.text("app"), .text("%"), .text("shop"), .text("PROCEDURE"), .text("Execute,Alter Routine"), .int(3), .text("close_day")],
        ])
        let proxies = ActivityRows(columns: ["name", "host", "proxied", "proxied_host", "grantable"], rows: [
            [.text("app"), .text("%"), .text("root"), .text("localhost"), .int(0)], [.text("app"), .text("%"), .text(""), .text(""), .int(1)],
            [.text("app"), .text("%"), .text(""), .text("%"), .int(0)],
        ])
        let catalog = ScriptedCatalog([Self.twoHosts, (Self.counted, counted), (Self.routines, routines), (Self.proxies, proxies)])
        #expect(try await Self.read(catalog).grants == [
            HeldGrant(AccessGrant(Self.app, ["PROXY"], on: AccessObject(.principal, name: "root@localhost", classWord: "USER"))),
            HeldGrant(AccessGrant(Self.app, ["PROXY"], on: AccessObject(.principal, name: "", classWord: "USER"), isGrantable: true)),
            HeldGrant(AccessGrant(Self.app, ["PROXY"], on: AccessObject(.principal, name: "", classWord: "USER"))),
            HeldGrant(AccessGrant(Self.app, ["SELECT"], on: AccessObject(.table, database: "shop"), isGrantable: true), count: 120, example: "bills"),
            HeldGrant(AccessGrant(Self.app, ["UPDATE"], on: AccessObject(.column, database: "shop")), count: 2, example: "orders"),
            HeldGrant(
                AccessGrant(Self.app, ["EXECUTE", "ALTER ROUTINE"], on: AccessObject(.routine, database: "shop", classWord: "PROCEDURE")),
                count: 3, example: "close_day"
            ),
        ])
    }

    /// Its row says USAGE, as that of an account without any privilege.
    @Test func theGrantOptionAloneIsKept() async throws {
        let wide = ActivityRows(columns: ["level", "db", "grantee", "privilege", "grantable"], rows: [
            [.text("server"), .null, .text("'app'@'%'"), .text("USAGE"), .text("YES")],
            [.text("server"), .null, .text("'app'@'10.0.0.1'"), .text("USAGE"), .text("NO")],
        ])
        let option = AccessGrant(Self.app, ["GRANT OPTION"], on: .server, isGrantable: true)
        #expect(try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.wide, wide)])).grants == [HeldGrant(option)])
        #expect(MySQLDialect().statement(for: option, scope: Self.scope(.mysql(matchesWildcards: true)))
            == "GRANT GRANT OPTION ON *.* TO `app`@`%` WITH GRANT OPTION")
    }

    /// UPDATE on `mysql.user` would be lost among the grants on others.
    @Test func theTablesOfTheServerAreNamed() async throws {
        let columns = ["level", "db", "name", "col", "grantee", "privilege", "grantable", "objects", "example"]
        let counted = ActivityRows(columns: columns, rows: [
            [.text("table"), .text("mysql"), .text("user"), .null, .text("'app'@'%'"), .text("UPDATE"), .text("NO"), .int(1), .text("user")],
            [.text("column"), .text("mysql"), .text("user"), .text("plugin"), .text("'app'@'%'"), .text("SELECT"), .text("NO"), .int(1), .text("user")],
        ])
        #expect(try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.counted, counted)])).grants == [
            HeldGrant(AccessGrant(Self.app, ["UPDATE"], on: AccessObject(.table, database: "mysql", name: "user"))),
            HeldGrant(AccessGrant(Self.app, ["SELECT"], on: AccessObject(.column, database: "mysql", name: "user", column: "plugin"))),
        ])
    }

    /// What everyone has is marked, and an account without a name is not. A
    /// grant on a database is kept for an empty name without an account.
    @Test func whatEveryoneHasIsMarked() async throws {
        let mandatory = AccountName("staff", host: "%", isEveryone: true)
        let listing = Self.listing(("", "localhost", "caching_sha2_password", false), ("staff", "%", "caching_sha2_password", true))
        let wide = ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: [
            [.text("database"), .text("shop"), .null, .null, .text("'staff'@'%'"), .text("SELECT"), .text("NO")],
            [.text("database"), .text("shop"), .null, .null, .text("''@'localhost'"), .text("INSERT"), .text("NO")],
            [.text("database"), .text("test"), .null, .null, .text("''@'%'"), .text("INSERT"), .text("NO")],
            [.text("database"), .text("test"), .null, .null, .text("'gone'@'%'"), .text("INSERT"), .text("NO")],
        ])
        let held = try await Self.read(
            ScriptedCatalog([listing, (Self.wide, wide)]), Self.scope(.mysql(matchesWildcards: true), everyone: [mandatory])
        )
        let shop = AccessObject(.database, database: "shop")
        #expect(held.grants == [
            HeldGrant(AccessGrant(mandatory, ["SELECT"], on: shop)),
            HeldGrant(AccessGrant(AccountName("", host: "localhost"), ["INSERT"], on: shop)),
            HeldGrant(AccessGrant(AccountName("", host: "%"), ["INSERT"], on: AccessObject(.database, database: "test"))),
        ])
    }

    @Test func aPrivilegeTakenBackForOneDatabaseIsDenied() async throws {
        let rows = ActivityRows(columns: ["name", "host", "restrictions"], rows: [
            [.text("app"), .text("%"), .text(#"[{"Database": "mysql", "Privileges": ["INSERT", "UPDATE"]}]"#)],
        ])
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.restrictions, rows)]), Self.scope(.mysql(matchesWildcards: false)))
        #expect(held.grants == [
            HeldGrant(AccessGrant(Self.app, ["INSERT", "UPDATE"], on: AccessObject(.database, database: "mysql"), kind: .denied)),
        ])
    }

    /// One of the bits has no name on this release.
    @Test func whatARoleOfMariaDBHoldsOnTheServerIsRead() async throws {
        func answer(_ access: String) -> (String, ActivityRows) {
            ("'$.is_role'", ActivityRows(columns: ["name", "host", "access", "entry_version", "version"], rows: [
                [.text("staff"), .text(""), .text(access), .text("110810"), .text("11.8.10-MariaDB")],
                [.text("PUBLIC"), .text(""), .text("512"), .text("110810"), .text("11.8.10-MariaDB")],
            ]))
        }
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true), scope = Self.scope(.mariadb, everyone: [everyone])
        let grants = [
            HeldGrant(AccessGrant(AccountName("staff", host: ""), ["FILE", "CREATE USER"], on: .server)),
            HeldGrant(AccessGrant(everyone, ["FILE"], on: .server)),
        ]
        let held = try await Self.read(ScriptedCatalog([Self.hasTables, Self.twoHosts, answer("33554944")]), scope)
        #expect(held == HeldAccess(grants: grants, gaps: [Self.never]))
        let unknown = try await Self.read(ScriptedCatalog([Self.hasTables, Self.twoHosts, answer("1099545182720")]), scope)
        #expect(unknown == HeldAccess(grants: grants, gaps: [Self.never, AccessGap(.grants, .notRead)]))
    }

    /// Before 10.4 a role has its privileges in columns.
    @Test func whatARoleOfAnOldMariaDBHoldsIsRead() async throws {
        let roles = ActivityRows(columns: ["name", "host", "access", "entry_version", "version"], rows: [
            [.text("staff"), .text(""), .int(1_049_600), .null, .text("10.3.39-MariaDB")],
        ])
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, ("(Create_user_priv = 'Y')", roles)]), Self.scope(.mariadb))
        let staff = AccountName("staff", host: "")
        #expect(held.grants == [HeldGrant(AccessGrant(staff, ["REPLICATION CLIENT"], on: .server, isGrantable: true))])
    }

    /// A denial on a table takes away less than the review could say.
    @Test func whatMariaDBDeniesIsRead() async throws {
        func answer(_ json: String) -> (String, ActivityRows) {
            ("'$.denies'", ActivityRows(columns: ["name", "host", "denials", "version"], rows: [
                [.text("app"), .text("%"), .text(json), .text("13.1.2-MariaDB")],
            ]))
        }
        func read(_ json: String) async throws -> HeldAccess {
            try await Self.read(ScriptedCatalog([Self.hasTables, Self.twoHosts, answer(json)]), Self.scope(.mariadb))
        }
        let held = try await read(
            #"[{"type": "global", "bits": 512}, {"type": "db", "db": "sh\"op", "bits": 3}, {"type": "table", "db": "shop", "table": "t", "bits": 1}]"#
        )
        let onServer = AccessGrant(Self.app, ["FILE"], on: .server, kind: .denied)
        let onDatabase = AccessGrant(Self.app, ["SELECT", "INSERT"], on: AccessObject(.database, database: #"sh"op"#), kind: .denied)
        #expect(held == HeldAccess(grants: [HeldGrant(onServer), HeldGrant(onDatabase)], gaps: [Self.never]))
        #expect(MySQLDialect().statement(for: onServer, scope: Self.scope(.mariadb)) == "DENY FILE ON *.* TO `app`@`%`")
        #expect(MySQLDialect().statement(for: onDatabase, scope: Self.scope(.mariadb)) == "DENY SELECT, INSERT ON `sh\"op`.* TO `app`@`%`")
        for json in ["{", #"[{"type": "global", "bits": 1099511627776}]"#] {
            #expect(try await read(json).gaps == [Self.never, AccessGap(.grants, .notRead)])
        }
    }

    /// The row of PUBLIC can have a denial and no number for its privileges.
    @Test func publicWithoutAPrivilegeIsNoGap() async throws {
        let everyone = AccountName("PUBLIC", host: "", isEveryone: true)
        let roles = ActivityRows(columns: ["name", "host", "access", "entry_version", "version"], rows: [
            [.text("PUBLIC"), .text(""), .null, .null, .text("13.1.2-MariaDB")],
        ])
        let denials = ActivityRows(columns: ["name", "host", "denials", "version"], rows: [
            [.text("PUBLIC"), .text(""), .text(#"[{"type": "global", "bits": 256}]"#), .text("13.1.2-MariaDB")],
        ])
        let catalog = ScriptedCatalog([Self.hasTables, Self.twoHosts, ("'$.is_role'", roles), ("'$.denies'", denials)])
        let held = try await Self.read(catalog, Self.scope(.mariadb, everyone: [everyone]))
        #expect(held == HeldAccess(grants: [HeldGrant(AccessGrant(everyone, ["PROCESS"], on: .server, kind: .denied))], gaps: [Self.never]))
    }

    // MARK: What is not seen

    @Test(arguments: [("{", 1, .notRead), (#"[{"Database": "mysql", "Privileges": ["INSERT"]}]"#, 50_001, .beyond(rows: 50_000))] as [(String, Int, AccessGap.Cause)])
    func partialRevokesThatAreNotReadAreAGap(json: String, count: Int, cause: AccessGap.Cause) async throws {
        let rows = ActivityRows(
            columns: ["name", "host", "restrictions"], rows: Array(repeating: [.text("app"), .text("%"), .text(json)], count: count)
        )
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.restrictions, rows)]), Self.scope(.mysql(matchesWildcards: false)))
        #expect(held.gaps == [Self.never, AccessGap(.grants, cause)])
    }

    @Test func rolesOfMariaDBThatAreNotReadAreAGap() async throws {
        let text = "'$.is_role'", refusal = Self.failed(1142, isRefusal: true)
        let refused = try await Self.read(ScriptedCatalog([Self.hasTables, Self.twoHosts], failing: [(text, refusal)]), Self.scope(.mariadb))
        #expect(refused.gaps == [Self.never, AccessGap(.grants, .reason(.missingRight("SELECT ON mysql.*")))])
        let rows = ActivityRows(columns: ["name"], rows: Array(repeating: [.text("staff")], count: 50_001))
        let many = try await Self.read(ScriptedCatalog([Self.hasTables, Self.twoHosts, (text, rows)]), Self.scope(.mariadb))
        #expect(many.gaps == [Self.never, AccessGap(.grants, .beyond(rows: 50_000))])
    }

    /// The other tables would answer with the reader's own rows.
    @Test func withoutTheAccountsNothingElseIsAsked() async throws {
        let answers: [(DriverError, Evidence.Reason)] = [
            (Self.failed(1142, isRefusal: true), .missingRight("SELECT ON mysql.*")), (Self.failed(1054), .serverError(code: "1054")),
        ]
        for (error, reason) in answers {
            let catalog = ScriptedCatalog(failing: [(Self.accounts, error)])
            let held = try await Self.read(catalog)
            let missing = [AccessGap.Subject.accounts, .grants, .tables, .signIn].map { AccessGap($0, .reason(reason)) }
            #expect(held == HeldAccess(gaps: [Self.never] + missing))
            let sent = await catalog.statements
            #expect(sent.count == 1)
        }
    }

    /// The accounts are all there, and of the grants only the reader's own.
    @Test func ownGrantsAreNotTakenForThoseOfAll() async throws {
        let wide = ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: [
            [.text("server"), .null, .null, .null, .text("'app'@'%'"), .text("PROCESS"), .text("NO")],
        ])
        let right = "SELECT ON mysql.*"
        let scope = AccessScope(reader: Self.app, missingPrivilege: right, product: .mysql(matchesWildcards: true))
        let held = try await Self.read(ScriptedCatalog([Self.twoHosts, (Self.wide, wide)]), scope)
        #expect(held.grants == [HeldGrant(AccessGrant(Self.app, ["PROCESS"], on: .server))])
        let missing = [AccessGap.Subject.accounts, .grants, .tables].map { AccessGap($0, .reason(.missingRight(right))) }
        #expect(Set(held.gaps.map(\.subject)) == [.accounts, .grants, .tables, .otherKinds])
        #expect(missing.allSatisfy { held.gaps.contains($0) })
    }

    /// The name of the first was cut, and the second has blanks up to the
    /// length of its column. A name that is no account is left out.
    @Test func aNameThatFitsNoAccountIsAGapWhereItWasChanged() async throws {
        func gaps(_ grantee: String, isCounted: Bool = false) async throws -> [AccessGap] {
            let rows = ActivityRows(columns: ["level", "db", "name", "col", "grantee", "privilege", "grantable"], rows: ["'app'@'%'", grantee].map { name -> [BerryValue] in
                [.text(isCounted ? "table" : "server"), .null, .null, .null, .text(name), .text("SELECT"), .text("NO")]
            })
            return try await Self.read(ScriptedCatalog([Self.twoHosts, (isCounted ? Self.counted : Self.wide, rows)])).gaps
        }
        #expect(try await gaps("'gone'@'%'") == [Self.never])
        #expect(try await gaps("'app'@'10.0.0") == [Self.never, AccessGap(.grants, .notRead)])
        #expect(try await gaps("'app'@'10.0.0", isCounted: true) == [Self.never, AccessGap(.tables, .notRead)])

        let padded = ActivityRows(columns: ["level", "grantee", "privilege", "grantable"], rows: [
            [.text("server"), .text("'root'@'localhost'"), .text("SELECT"), .text("NO")],
        ])
        let names = Self.listing(("root   ", "localhost   ", "caching_sha2_password", false))
        let held = try await Self.read(ScriptedCatalog([names, (Self.wide, padded)]))
        #expect(held.gaps == [Self.never, AccessGap(.grants, .notRead), AccessGap(.tables, .notRead)])
    }

    /// A partial revoke is in a grant table as well.
    @Test func aRefusedTableIsAGap() async throws {
        let catalog = ScriptedCatalog([Self.twoHosts], failing: [(Self.restrictions, Self.failed(1142, isRefusal: true))])
        let held = try await Self.read(catalog, Self.scope(.mysql(matchesWildcards: false)))
        #expect(held.gaps == [Self.never, AccessGap(.grants, .reason(.missingRight("SELECT ON mysql.*")))])
    }

    /// Whether it has the table is asked twice: for the locked accounts, and
    /// for the roles and how each account signs in.
    @Test func aMariaDBThatDoesNotSayWhatTablesItHasLeavesAGap() async throws {
        let held = try await MySQLDialect().heldAccess(AnswersOnce(Self.tables, then: Self.failed(1054), Self.twoHosts), scope: Self.scope(.mariadb))
        #expect(held.gaps == [Self.never, AccessGap(.signIn, .reason(.serverError(code: "1054"))), AccessGap(.grants, .reason(.serverError(code: "1054")))])
    }

    /// Each has a statement of its own, so that one refusal costs one part.
    @Test(arguments: [
        (wide, .grants, "SELECT ON mysql.*"), (proxies, .grants, "SELECT ON mysql.proxies_priv"), (counted, .tables, "SELECT ON mysql.*"),
        (routines, .tables, "SELECT ON mysql.procs_priv"), (signIn, .signIn, "SELECT ON mysql.*"),
    ] as [(String, AccessGap.Subject, String)])
    func aRefusedStatementIsAGapOfItsPart(text: String, subject: AccessGap.Subject, right: String) async throws {
        let refused = try await Self.read(ScriptedCatalog([Self.twoHosts], failing: [(text, Self.failed(1142, isRefusal: true))]))
        #expect(refused.gaps == [Self.never, AccessGap(subject, .reason(.missingRight(right)))])
        let broken = try await Self.read(ScriptedCatalog([Self.twoHosts], failing: [(text, Self.failed(1054))]))
        #expect(broken.gaps == [Self.never, AccessGap(subject, .reason(.serverError(code: "1054")))])
    }

    /// Without the table the password is in another column.
    @Test func anOldMariaDBDoesNotTellHowAnAccountSignsIn() async throws {
        let catalog = ScriptedCatalog([Self.twoHosts])
        let held = try await Self.read(catalog, Self.scope(.mariadb))
        #expect(held.gaps == [Self.never, AccessGap(.signIn, .notRead)])
        let sent = await catalog.statements
        #expect(!sent.contains { $0.contains(Self.signIn) })
    }

    @Test(arguments: [(wide, .grants), (proxies, .grants), (counted, .tables), (routines, .tables), (signIn, .signIn)] as [(String, AccessGap.Subject)])
    func moreRowsThanAreReadAreAGap(text: String, subject: AccessGap.Subject) async throws {
        func gaps(_ count: Int) async throws -> [AccessGap] {
            let rows = ActivityRows(columns: ["name"], rows: Array(repeating: [.text("app")], count: count))
            return try await Self.read(ScriptedCatalog([Self.twoHosts, (text, rows)])).gaps
        }
        #expect(try await gaps(50_000) == [Self.never])
        #expect(try await gaps(50_001) == [Self.never, AccessGap(subject, .beyond(rows: 50_000))])
    }

    @Test func aCancelEndsTheReview() async throws {
        let catalog = ScriptedCatalog([Self.twoHosts], failing: [(Self.counted, CancellationError())])
        await #expect(throws: CancellationError.self) { try await Self.read(catalog) }
    }
}

/// A `ScriptedCatalog` that answers the statement with `text` once.
private actor AnswersOnce: ActivityQuerying {
    private let text: String
    private let error: DriverError
    private let catalog: ScriptedCatalog
    private var wasAsked = false

    init(_ text: String, then error: DriverError, _ answers: (String, ActivityRows)...) {
        self.text = text
        self.error = error
        catalog = ScriptedCatalog(answers)
    }

    func rows(_ statement: String) async throws -> ActivityRows {
        if statement.contains(text) {
            if wasAsked { throw error }
            wasAsked = true
        }
        return try await catalog.rows(statement)
    }
}
