import BerryDriverKit
import BerryDriverTestKit
import Testing

@testable import BerryDriverSQLServer

@Suite("What all logins of SQL Server hold")
struct SQLServerAccessReviewTests {
    private static let ann = AccountName("ann"), everyone = AccountName("public", isEveryone: true)
    private static let shop = AccessObject(.database, database: "shop")
    private static let shell = AccessObject(.routine, database: "master", schema: "sys", name: "xp_cmdshell")

    /// Texts that only one statement of the review has.
    private static let onServer = "p.class = 100 OR", serverRoles = "'SERVER ROLE' AS word", signIn = "sys.sql_logins"
    private static let databases = "AS is_open", trusted = "is_trustworthy_on", programs = "AS has_none"
    private static let containers = "('database', 'schema')", principals = "p.class = 4", counted = "COUNT(*)"
    private static let contained = "authentication_type = 2", hidden = "AS hides_objects", owners = "'schema' AS level"
    /// What no server is asked about.
    private static let never = [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)]

    private static func scope(_ product: AccessScope.Product = .sqlServer, database: String = "shop", missing: String? = nil) -> AccessScope {
        AccessScope(
            reader: AccountName("app"), database: database, missingPrivilege: missing,
            everyone: product == .sqlServer ? [everyone] : [], product: product
        )
    }

    private static func table(_ columns: [String], _ rows: [BerryValue]...) -> ActivityRows { ActivityRows(columns: columns, rows: rows) }

    /// Answers of a server that hides nothing and on which nobody was given
    /// anything. Those in `answers` win.
    private static func open(
        _ answers: [(String, ActivityRows)] = [], failing failures: [(String, any Error)] = [], late: [String] = []
    ) -> ScriptedCatalog {
        ScriptedCatalog(answers + [
            (databases, table(["name", "is_open", "opens", "sees_offline", "sees_all"], [.text("shop"), .int(1), .int(1), .int(1), .int(1)])),
            (trusted, table(["name", "sees_all"], [.null, .int(1)])),
            (programs, table(ofPrograms, [.int(1), .int(1), .int(0), .int(0), .null, .text("dbo"), .text("S"), .text("sa"), .text("CONTROL"), .text("G")])),
        ], failing: failures, late: late)
    }

    private static let ofPrograms = [
        "sees_master", "is_found", "has_none", "is_on", "program", "holder", "type", "login", "privilege", "state",
    ]

    /// A row for a holder, on a server that shows it all.
    private static func program(
        _ name: String?, _ holder: String?, _ type: String?, login: String?, _ privilege: String = "EXECUTE", _ state: String = "G", isOn: Int64 = 0
    ) -> [BerryValue] {
        func text(_ value: String?) -> BerryValue { value.map { BerryValue.text($0) } ?? .null }
        return [.int(1), .int(1), .int(0), .int(isOn), text(name), text(holder), text(type), text(login), .text(privilege), .text(state)]
    }

    private static func read(_ catalog: ScriptedCatalog, _ scope: AccessScope = Self.scope()) async throws -> HeldAccess {
        try await SQLServerDialect().heldAccess(catalog, scope: scope)
    }

    /// Without what every fixed role of a database holds.
    private static func given(_ held: HeldAccess) -> [HeldGrant] {
        let fixed = Set(SQLServerDialect.fixedDatabaseRoles.keys).union(["dbo"])
        return held.grants.filter { !fixed.contains($0.grant.holder.name) }
    }

    // MARK: Statements

    /// What is inside are the grants of the Users tab, so only what is around
    /// them is written out.
    @Test func theServerCountsTheGrantsOnTables() {
        #expect(SQLServerDialect.counted("INSIDE") == """
            SELECT TOP (50001) o.level, o.[schema], o.holder, o.privilege, o.state, COUNT(*) AS objects, MIN(o.name) AS example
            FROM (
            SELECT DISTINCT g.level, g.[schema], g.name, g.col, g.holder, g.privilege, g.state FROM (
            INSIDE
            ) g
            WHERE g.level IN ('table', 'column', 'routine')
            ) o
            GROUP BY o.level, o.[schema], o.holder, o.privilege, o.state
            ORDER BY o.level, o.[schema], o.holder, o.privilege, o.state
            """)
        #expect(SQLServerDialect.containers(of: "INSIDE") == """
            SELECT TOP (50001) g.* FROM (
            INSIDE
            ) g
            WHERE g.level IN ('database', 'schema')
            ORDER BY g.level, g.[schema], g.holder, g.privilege
            """)
        #expect(SQLServerDialect.first(of: "INSIDE") == """
            SELECT TOP (50001) g.* FROM (
            INSIDE
            ) g
            ORDER BY g.holder, g.privilege, g.target
            """)
    }

    @Test func theRulesForPasswordsAreReadWithoutAPassword() {
        #expect(SQLServerDialect.passwordRules == """
            SELECT TOP (50001) l.name, l.is_policy_checked AS follows_policy, l.is_expiration_checked AS expires
            FROM sys.sql_logins l
            ORDER BY l.name
            """)
    }

    @Test func databasesComeWithTheRightToSeeThemAll() {
        #expect(SQLServerDialect().otherDatabases(Self.scope(database: "o'dd")) == """
            SELECT b.name, CASE WHEN b.database_id = DB_ID('o''dd') THEN 1 ELSE 0 END AS is_open,
                   CASE WHEN b.database_id = DB_ID('o''dd') THEN HAS_DBACCESS(b.name) END AS opens,
                   HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY DATABASE') AS sees_offline,
                   CASE WHEN 1 IN (HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW ANY DATABASE'),
                            HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY DATABASE')) THEN 1 ELSE 0 END AS sees_all
            FROM sys.databases b
            ORDER BY b.name
            """)
        #expect(SQLServerDialect.trusted == """
            WITH administrators (id) AS (
                SELECT r.principal_id FROM sys.server_principals r WHERE r.type = 'R' AND r.name = 'sysadmin'
                UNION ALL
                SELECT p.grantee_principal_id FROM sys.server_permissions p
                WHERE p.class = 100 AND p.permission_name = 'CONTROL SERVER' AND p.state IN ('G', 'W')
                UNION ALL
                SELECT m.member_principal_id FROM administrators a JOIN sys.server_role_members m ON m.role_principal_id = a.id
            )
            SELECT b.name, v.sees_all,
                   CASE WHEN EXISTS (SELECT 1 FROM administrators a WHERE a.id = o.principal_id) THEN 1
                        WHEN o.principal_id IS NULL THEN NULL
                        WHEN o.type IN ('U', 'E') AND EXISTS (
                            SELECT 1 FROM administrators a JOIN sys.server_principals g ON g.principal_id = a.id WHERE g.type IN ('G', 'X')) THEN NULL
                        ELSE 0 END AS is_administrator
            FROM (SELECT CASE WHEN 1 IN (HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW ANY DATABASE'),
                            HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY DATABASE')) THEN 1 ELSE 0 END AS sees_all) v
            LEFT JOIN sys.databases b ON b.is_trustworthy_on = 1
            LEFT JOIN sys.server_principals o ON o.sid = b.owner_sid
            ORDER BY b.name
            """)
    }

    /// The setting, the grants on the two and on all of `master`, and the way
    /// from a role to its members and from a user to its login.
    @Test func programsHaveAStatementOfTheirOwn() {
        #expect(SQLServerDialect.programRights == """
            WITH inside (role_id, member_id) AS (
                SELECT m.role_principal_id, m.member_principal_id FROM master.sys.database_role_members m
                UNION ALL
                SELECT i.role_id, m.member_principal_id
                FROM inside i JOIN master.sys.database_role_members m ON m.role_principal_id = i.member_id
            )
            SELECT DISTINCT TOP (50001) v.sees_master, v.is_found, v.has_none, v.is_on, p.program,
                   g.name AS holder, RTRIM(g.type) AS type, s.name AS login, p.privilege, RTRIM(p.state) AS state
            FROM (SELECT CASE WHEN OBJECT_ID(N'master.sys.xp_cmdshell') IS NULL OR OBJECT_ID(N'master.sys.sp_OACreate') IS NULL
                              THEN 0 ELSE 1 END AS is_found,
                         CASE WHEN 1 IN (HAS_PERMS_BY_NAME(N'master', 'DATABASE', 'VIEW DEFINITION'),
                                         HAS_PERMS_BY_NAME(N'master', 'DATABASE', 'VIEW SECURITY DEFINITION')) THEN 1 ELSE 0 END AS sees_master,
                         CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS int) = 8 OR @@VERSION LIKE '% on Linux %' THEN 1 ELSE 0 END AS has_none,
                         (SELECT MAX(CAST(c.value_in_use AS int)) FROM sys.configurations c
                          WHERE c.name IN ('xp_cmdshell', 'Ole Automation Procedures')) AS is_on) v
            LEFT JOIN (
                SELECT CASE WHEN d.class = 1 THEN n.name END AS program, d.grantee_principal_id AS holder_id, d.permission_name AS privilege, d.state
                FROM master.sys.database_permissions d
                LEFT JOIN (SELECT 'xp_cmdshell' AS name, OBJECT_ID(N'master.sys.xp_cmdshell') AS id
                           UNION ALL SELECT 'sp_OACreate', OBJECT_ID(N'master.sys.sp_OACreate')) n ON d.class = 1 AND n.id = d.major_id
                WHERE d.state <> 'R' AND (n.id IS NOT NULL OR d.class = 0 AND d.permission_name IN ('EXECUTE', 'CONTROL'))
                UNION ALL
                SELECT NULL, r.principal_id, 'CONTROL', 'G' FROM master.sys.database_principals r WHERE r.name = 'db_owner'
            ) p ON 1 = 1
            LEFT JOIN inside i ON i.role_id = p.holder_id
            LEFT JOIN master.sys.database_principals g ON g.principal_id = COALESCE(i.member_id, p.holder_id) AND g.type NOT IN ('C', 'K')
            LEFT JOIN sys.server_principals s ON s.sid = g.sid AND g.type IN ('S', 'U', 'G', 'E', 'X')
            ORDER BY p.program, holder, p.privilege
            """)
    }

    @Test func ownersOfRolesAreRead() {
        #expect(SQLServerDialect.serverRoles == """
            SELECT r.name AS target, 'SERVER ROLE' AS word, g.name AS holder, 'O' AS state
            FROM sys.server_principals r
            LEFT JOIN sys.server_principals g ON g.principal_id = r.owning_principal_id AND r.is_fixed_role = 0 AND g.principal_id <> 1
                AND g.type NOT IN ('C', 'K')
            WHERE r.type = 'R'
            ORDER BY r.name
            """)
        #expect(SQLServerDialect().roleOwners(Self.scope()) == """
            SELECT g.name AS holder, NULL AS privilege, 'O' AS state, t.name AS target, 'ROLE' AS word, NULL AS grantor
            FROM [shop].sys.database_principals t JOIN [shop].sys.database_principals g ON g.principal_id = t.owning_principal_id
            WHERE t.type = 'R' AND g.principal_id <> 1 AND g.type NOT IN ('C', 'K')
            """)
    }

    @Test func usersAndObjectsAreAskedForInTheDatabaseOfTheScope() {
        #expect(SQLServerDialect().containedUsers(Self.scope()) == """
            SELECT TOP (50001) d.name
            FROM [shop].sys.database_principals d
            WHERE d.authentication_type = 2
            ORDER BY d.name
            """)
        #expect(SQLServerDialect().hiddenObjects(Self.scope()) == """
            SELECT CASE WHEN EXISTS (
                SELECT 1 FROM [shop].sys.database_permissions p
                WHERE p.class = 1 AND p.major_id > 0 AND p.state <> 'R'
                  AND NOT EXISTS (SELECT 1 FROM [shop].sys.objects o WHERE o.object_id = p.major_id)) THEN 1 ELSE 0 END AS hides_objects
            """)
    }

    /// The Users tab names owners of tables and views alone.
    @Test func theReviewReadsOwnersOfRoutinesToo() {
        let dialect = SQLServerDialect()
        let forTab = dialect.databaseOwners(Self.scope(), where: "1 = 1")
        let forReview = dialect.databaseOwners(Self.scope(), where: "1 = 1", everyKind: true)
        #expect(forTab.contains("SELECT 'table', s.name") && forTab.contains("WHERE o.type IN ('U', 'V') AND 1 = 1"))
        #expect(forReview.contains("SELECT CASE WHEN o.type IN ('P', 'PC', 'X', 'FN', 'FS', 'AF') THEN 'routine' ELSE 'table' END, s.name"))
        #expect(!forReview.contains("('U', 'V')"))
    }

    /// Nobody signs in as a certificate or a key. The Users tab still shows
    /// one that is in a role.
    @Test(arguments: [AccessScope.Product.sqlServer, .azureSQLDatabase])
    func whatSignsCodeIsLeftOut(product: AccessScope.Product) async throws {
        let catalog = Self.open(), dialect = SQLServerDialect(), scope = Self.scope(product)
        _ = try await Self.read(catalog, scope)
        let ofHolders = await catalog.statements.filter { $0.contains("AS holder") }
        #expect(ofHolders.count == (product == .sqlServer ? 8 : 5))
        for sql in ofHolders { #expect(sql.contains("g.type NOT IN ('C', 'K')"), "\(sql)") }

        let ofReview = ScriptedCatalog(), ofTab = ScriptedCatalog()
        _ = try await dialect.reviewedMemberships(ofReview, scope: scope)
        _ = try await dialect.memberships(ofTab, scope: scope)
        let left = await ofReview.statements.filter { $0.contains("m.type NOT IN ('C', 'K')") }
        #expect(left.count == (product == .sqlServer ? 2 : 1))
        let shown = await ofTab.statements.filter { $0.contains("NOT IN ('C', 'K')") }
        #expect(shown.isEmpty)
    }

    /// Each login has it, so only a denial is kept.
    @Test func theRightToSignInIsLeftOut() async throws {
        let catalog = Self.open()
        _ = try await Self.read(catalog)
        let sent = await catalog.statements
        #expect(sent.contains { $0.contains("NOT (p.permission_name = 'CONNECT SQL' AND p.state = 'G')") })
    }

    @Test(arguments: [AccessScope.Product.sqlServer, .azureSQLDatabase])
    func noStatementTouchesAPassword(product: AccessScope.Product) async throws {
        let catalog = Self.open()
        _ = try await Self.read(catalog, Self.scope(product))
        let sent = await catalog.statements
        #expect(sent.count == (product == .sqlServer ? 14 : 7))
        for sql in sent { #expect(!sql.contains("password") && !sql.contains("PWDCOMPARE"), "\(sql)") }
    }

    // MARK: What the catalogs say

    @Test func aServerThatHidesNothingLeavesNoGap() async throws {
        let held = try await Self.read(Self.open())
        #expect(held.gaps == Self.never && held.signIn.isEmpty && held.trustedDatabases.isEmpty && held.canStartPrograms == false)
        #expect(Self.given(held).isEmpty)
        let reader = AccountName("db_datareader", database: "shop")
        #expect(held.grants.contains(HeldGrant(AccessGrant(reader, ["SELECT"], on: Self.shop))))
        #expect(held.grants.contains(HeldGrant(AccessGrant(AccountName("dbo", database: "shop"), [], on: Self.shop, kind: .owned))))
    }

    @Test func grantsKeepTheLevelOfWhatTheyAreOn() async throws {
        let onServer = Self.table(
            ["holder", "privilege", "state", "target", "word"],
            [.text("ann"), .text("ALTER ANY LOGIN"), .text("W"), .null, .text("LOGIN")],
            [.text("ann"), .text("IMPERSONATE"), .text("G"), .text("sa"), .text("LOGIN")],
            [.text("public"), .text("VIEW ANY DATABASE"), .text("G"), .null, .text("LOGIN")]
        )
        let columns = ["level", "schema", "name", "col", "holder", "privilege", "state", "grantor"]
        let onContainers = Self.table(
            columns,
            [.text("database"), .null, .null, .null, .text("staff"), .text("CONNECT"), .text("G"), .null],
            [.text("schema"), .text("sales"), .null, .null, .text("staff"), .text("SELECT"), .text("G"), .null],
            [.text("schema"), .text("sales"), .null, .null, .text("staff"), .text("SELECT"), .text("G"), .text("boss")],
            [.text("schema"), .text("sales"), .null, .null, .text("staff"), .text("DELETE"), .text("D"), .null]
        )
        let owned = Self.table(columns, [.text("schema"), .text("bills"), .null, .null, .text("staff"), .null, .text("O"), .null])
        let onUsers = Self.table(
            ["holder", "privilege", "state", "target", "word"], [.text("staff"), .text("ALTER"), .text("G"), .text("writers"), .text("ROLE")]
        )
        let held = try await Self.read(Self.open([
            (Self.onServer, onServer), (Self.principals, onUsers), (Self.counted, ActivityRows(columns: [], rows: [])),
            (Self.owners, owned), (Self.containers, onContainers),
        ]))
        let staff = AccountName("staff", database: "shop")
        #expect(held.gaps == Self.never)
        // What `boss` gave stays when `dbo` takes its own back.
        let place = AccessObject(.schema, database: "shop", schema: "sales")
        #expect(held.givenByOthers == [AccessGrant(staff, ["SELECT"], on: place, grantor: AccountName("boss", database: "shop"))])
        #expect(Self.given(held) == [
            HeldGrant(AccessGrant(Self.ann, ["ALTER ANY LOGIN"], on: .server, isGrantable: true)),
            HeldGrant(AccessGrant(Self.ann, ["IMPERSONATE"], on: AccessObject(.principal, name: "sa", classWord: "LOGIN"))),
            HeldGrant(AccessGrant(Self.everyone, ["VIEW ANY DATABASE"], on: .server)),
            HeldGrant(AccessGrant(staff, ["CONNECT"], on: Self.shop)),
            HeldGrant(AccessGrant(staff, ["SELECT"], on: AccessObject(.schema, database: "shop", schema: "sales"))),
            HeldGrant(AccessGrant(staff, ["DELETE"], on: AccessObject(.schema, database: "shop", schema: "sales"), kind: .denied)),
            HeldGrant(AccessGrant(staff, [], on: AccessObject(.schema, database: "shop", schema: "bills"), kind: .owned)),
            HeldGrant(AccessGrant(staff, ["ALTER"], on: AccessObject(.principal, database: "shop", name: "writers", classWord: "ROLE"))),
        ])
    }

    /// On the server and on users as well as in a database.
    @Test func whoGaveAPermissionIsRead() async throws {
        let columns = ["holder", "privilege", "state", "target", "word", "grantor"]
        let onServer = Self.table(columns, [.text("ann"), .text("ALTER ANY LOGIN"), .text("G"), .null, .text("LOGIN"), .text("boss")])
        let onUsers = Self.table(columns, [.text("staff"), .text("ALTER"), .text("G"), .text("writers"), .text("ROLE"), .text("boss")])
        let held = try await Self.read(Self.open([(Self.onServer, onServer), (Self.principals, onUsers)]))
        #expect(held.givenByOthers.map(\.grantor) == [AccountName("boss"), AccountName("boss", database: "shop")])
        #expect(Self.given(held).allSatisfy { $0.grant.grantor == nil } && Self.given(held).count == 2)
    }

    /// The server records what an administrator grants under the owner of the
    /// object. An owner that is not known, and a grantor that the reader is not
    /// shown, are somebody else.
    @Test func onlyAnotherThanTheOwnerIsAGrantor() {
        let dialect = SQLServerDialect(), all = "1 = 1"
        let ofPrincipal = "CASE WHEN t.type IN ('R', 'A') THEN t.owning_principal_id ELSE t.principal_id END"
        let statements = [
            (SQLServerDialect.serverPermissions(where: all), "CASE WHEN p.class = 100 THEN 1 ELSE \(ofPrincipal) END"),
            (dialect.principalPermissions(Self.scope(), where: all), ofPrincipal),
            (dialect.databasePermissions(Self.scope(), where: all), "CASE WHEN p.class = 0 THEN 1 ELSE COALESCE(o.principal_id, s.principal_id) END"),
        ]
        for (sql, owner) in statements {
            #expect(sql.contains("""
                CASE WHEN p.grantor_principal_id = \(owner) THEN NULL ELSE COALESCE(r.name, CONCAT('#', p.grantor_principal_id)) END AS grantor
                """), "\(sql)")
        }
    }

    /// The name of the object is missing where it was counted, so that it
    /// cannot be taken for a grant on the schema.
    @Test func countedGrantsHaveNoName() async throws {
        let columns = ["level", "schema", "holder", "privilege", "state", "objects", "example"]
        let rows = Self.table(
            columns,
            [.text("table"), .text("sales"), .text("staff"), .text("SELECT"), .text("W"), .int(120), .text("bills")],
            [.text("column"), .text("sales"), .text("public"), .text("UPDATE"), .text("D"), .int(1), .text("orders")],
            [.text("routine"), .text("sales"), .text("staff"), .text("EXECUTE"), .text("G"), .int(7), .text("close_day")]
        )
        let owned = Self.table(columns, [.text("table"), .text("sales"), .text("staff"), .null, .text("O"), .int(3), .text("notes")])
        let ownedCount = SQLServerDialect.counted(SQLServerDialect().databaseOwners(Self.scope(), where: SQLServerDialect.isNoSigner(), everyKind: true))
        let held = try await Self.read(Self.open([(ownedCount, owned), (Self.counted, rows)]))
        let staff = AccountName("staff", database: "shop")
        func inSales(_ level: AccessObject.Level) -> AccessObject { AccessObject(level, database: "shop", schema: "sales") }
        #expect(Self.given(held) == [
            HeldGrant(AccessGrant(staff, ["SELECT"], on: inSales(.table), isGrantable: true), count: 120, example: "bills"),
            HeldGrant(
                AccessGrant(AccountName("public", database: "shop", isEveryone: true), ["UPDATE"], on: inSales(.column), kind: .denied),
                count: 1, example: "orders"
            ),
            HeldGrant(AccessGrant(staff, ["EXECUTE"], on: inSales(.routine)), count: 7, example: "close_day"),
            HeldGrant(AccessGrant(staff, [], on: inSales(.table), kind: .owned), count: 3, example: "notes"),
        ])
    }

    /// The roles that came with SQL Server 2022 are not given to a server that
    /// does not have them.
    @Test func onlyRolesOfTheServerHoldRights() async throws {
        func roles(_ names: String...) async throws -> [HeldGrant] {
            let rows = ActivityRows(columns: ["target"], rows: names.map { [.text($0)] })
            return Self.given(try await Self.read(Self.open([(Self.serverRoles, rows)])))
        }
        let old = try await roles("public", "sysadmin", "team"), new = try await roles("##MS_LoginManager##")
        #expect(old == [HeldGrant(AccessGrant(AccountName("sysadmin"), ["CONTROL SERVER"], on: .server))])
        #expect(new == [
            HeldGrant(AccessGrant(AccountName("##MS_LoginManager##"), ["CREATE LOGIN", "ALTER ANY LOGIN"], on: .server)),
        ])
    }

    @Test func signInFollowsTheRulesOfTheLogin() async throws {
        let rows = Self.table(
            ["name", "follows_policy", "expires"],
            [.text("ann"), .bool(true), .bool(true)], [.text("batch"), .bool(true), .bool(false)], [.text("sa"), .bool(false), .bool(false)]
        )
        let held = try await Self.read(Self.open([(Self.signIn, rows)]))
        #expect(held.signIn == [
            SignInFacts(Self.ann, expiry: .byServerDefault(days: nil), followsPolicy: true),
            SignInFacts(AccountName("batch"), expiry: .never, followsPolicy: true),
            SignInFacts(AccountName("sa"), expiry: .never, followsPolicy: false),
        ])
    }

    @Test func eachOtherDatabaseIsAGapFromOneReading() async throws {
        let names = (1...500).map { "db\($0)" }
        let rows = ActivityRows(
            columns: ["name", "is_open", "sees_offline", "sees_all"],
            rows: (names + ["model", "tempdb"]).map { [.text($0), .int($0 == "db7" ? 1 : 0), .int(1), .int(1)] }
        )
        let catalog = Self.open([(Self.databases, rows)])
        let held = try await Self.read(catalog, Self.scope(database: "db7"))
        #expect(held.gaps == Self.never + names.filter { $0 != "db7" }.map { AccessGap(.database($0), .notChosen) })
        let sent = await catalog.statements
        #expect(sent.count == 14)
    }

    @Test func trustedDatabasesAreNamed() async throws {
        let columns = ["name", "sees_all", "is_administrator"]
        let known = Self.table(columns, [.text("msdb"), .int(1), .int(1)], [.text("shop"), .int(1), .int(0)])
        let held = try await Self.read(Self.open([(Self.trusted, known)]))
        let msdb = TrustedDatabase("msdb", isOwnerAdministrator: true)
        #expect(held.trustedDatabases == [msdb, TrustedDatabase("shop", isOwnerAdministrator: false)])
        #expect(held.gaps == Self.never)

        // The owner can be an administrator through a group.
        let open = Self.table(columns, [.text("msdb"), .int(1), .int(1)], [.text("shop"), .int(1), .null])
        let half = try await Self.read(Self.open([(Self.trusted, open)]))
        #expect(half.trustedDatabases == [msdb, TrustedDatabase("shop", isOwnerAdministrator: nil)])
        #expect(half.gaps == Self.never + [AccessGap(.trustedDatabases, .reason(.notGiven))])

        // A reader who is not shown the logins cannot say that it is none.
        let hidden = try await Self.read(Self.open([(Self.trusted, known)]), Self.scope(missing: "VIEW ANY DEFINITION"))
        #expect(hidden.trustedDatabases == [msdb, TrustedDatabase("shop", isOwnerAdministrator: nil)])
    }

    /// A user of `master` is given as the login that opens it, and `public`
    /// there as every login. The server has followed the roles already, and
    /// names no certificate.
    @Test func whoMayRunProgramsIsALogin() async throws {
        let rows = Self.table(
            Self.ofPrograms,
            Self.program(nil, "dbo", "S", login: "sa", "CONTROL", isOn: 1), Self.program(nil, "ben_user", "S", login: "ben", "CONTROL", isOn: 1),
            Self.program(nil, nil, nil, login: nil, isOn: 1),
            Self.program(nil, "operators", "R", login: nil, isOn: 1), Self.program("sp_OACreate", "ann_user", "S", login: "ann", isOn: 1),
            Self.program("xp_cmdshell", "ann_user", "S", login: "ann", "EXECUTE", "W", isOn: 1),
            Self.program("xp_cmdshell", "public", "R", login: nil, "EXECUTE", "D", isOn: 1)
        )
        let held = try await Self.read(Self.open([(Self.programs, rows)]))
        #expect(held.gaps == Self.never && held.canStartPrograms == true)
        let automation = AccessObject(.routine, database: "master", schema: "sys", name: "sp_OACreate")
        #expect(Self.given(held) == [
            HeldGrant(AccessGrant(AccountName("ben"), ["CONTROL"], on: AccessObject(.database, database: "master"))),
            HeldGrant(AccessGrant(Self.ann, ["EXECUTE"], on: automation)),
            HeldGrant(AccessGrant(Self.ann, ["EXECUTE"], on: Self.shell, isGrantable: true)),
            HeldGrant(AccessGrant(Self.everyone, ["EXECUTE"], on: Self.shell, kind: .denied)),
        ])
    }

    /// `guest` is one: a login without a user of its own comes in as it.
    @Test(arguments: [(nil, .notGiven), ("VIEW ANY DEFINITION", .missingRight("VIEW ANY DEFINITION"))] as [(String?, Evidence.Reason)])
    func aHolderThatLeadsToNoLoginIsAGap(missing: String?, reason: Evidence.Reason) async throws {
        let rows = Self.table(Self.ofPrograms, Self.program("xp_cmdshell", "guest", "S", login: nil))
        let held = try await Self.read(Self.open([(Self.programs, rows)]), Self.scope(missing: missing))
        #expect(held.gaps.contains(AccessGap(.programs, .reason(reason))))
        #expect(Self.given(held) == [HeldGrant(AccessGrant(AccountName("guest", database: "master"), ["EXECUTE"], on: Self.shell))])
    }

    /// The owner of a role can put itself into it.
    @Test func ownersOfRolesHoldThem() async throws {
        let onServer = Self.table(
            ["target", "word", "holder", "state"],
            [.text("sysadmin"), .text("SERVER ROLE"), .null, .text("O")], [.text("team"), .text("SERVER ROLE"), .text("ann"), .text("O")]
        )
        let inside = Self.table(
            ["holder", "privilege", "state", "target", "word"], [.text("staff"), .null, .text("O"), .text("writers"), .text("ROLE")]
        )
        let held = try await Self.read(Self.open([(Self.serverRoles, onServer), (Self.principals, inside)]))
        #expect(held.gaps == Self.never)
        #expect(Self.given(held) == [
            HeldGrant(AccessGrant(Self.ann, [], on: AccessObject(.principal, name: "team", classWord: "SERVER ROLE"), kind: .owned)),
            HeldGrant(AccessGrant(AccountName("sysadmin"), ["CONTROL SERVER"], on: .server)),
            HeldGrant(AccessGrant(
                AccountName("staff", database: "shop"), [], on: AccessObject(.principal, database: "shop", name: "writers", classWord: "ROLE"),
                kind: .owned
            )),
        ])
    }

    /// Nobody was asked by which rules they sign in, on a server with logins as
    /// on Azure SQL Database.
    @Test(arguments: [AccessScope.Product.sqlServer, .azureSQLDatabase])
    func usersWhoSignInToTheDatabaseAreThereWithoutAnAnswer(product: AccessScope.Product) async throws {
        let held = try await Self.read(Self.open([(Self.contained, Self.table(["name"], [.text("eve")]))]), Self.scope(product))
        #expect(held.signIn == [SignInFacts(AccountName("eve", database: "shop"))])
    }

    // MARK: What is not seen

    /// The server answers with the rows that the reader may see and with no
    /// error. No part of the review may take that for all of them.
    @Test func aLoginWithFewRightsIsToldWhatItDoesNotSee() async throws {
        let missing = AccessGap.Cause.reason(.missingRight("VIEW ANY DEFINITION"))
        let catalog = ScriptedCatalog([
            (Self.signIn, Self.table(["name", "follows_policy", "expires"], [.text("app"), .int(1), .int(0)], [.text("sa"), .int(1), .int(0)])),
            (Self.databases, Self.table(
                ["name", "is_open", "sees_offline", "sees_all"],
                [.text("master"), .int(0), .int(0), .int(0)], [.text("shop"), .int(1), .int(0), .int(0)]
            )),
            (Self.trusted, Self.table(["name", "sees_all"], [.null, .int(0)])),
            (Self.programs, Self.table(["sees_master", "is_found", "has_none"], [.int(0), .int(0), .int(0)])),
        ])
        let held = try await Self.read(catalog, Self.scope(missing: "VIEW ANY DEFINITION"))
        #expect(held.signIn.map(\.account.name) == ["app", "sa"])
        #expect(held.gaps == [AccessGap(.accounts, missing)] + Self.never + [
            AccessGap(.signIn, missing), AccessGap(.database("master"), .notChosen),
            AccessGap(.otherDatabases, .reason(.missingRight("VIEW ANY DATABASE"))), AccessGap(.trustedDatabases, missing),
            AccessGap(.programs, .reason(.missingRight("VIEW DEFINITION ON DATABASE::master"))),
        ])
    }

    /// An answer without a row says nothing about the rights of the reader.
    @Test func noAnswerIsNotANo() async throws {
        let held = try await Self.read(ScriptedCatalog())
        #expect(held.canStartPrograms == nil)
        #expect(held.gaps == Self.never + [
            AccessGap(.otherDatabases, .reason(.missingRight("VIEW ANY DATABASE"))),
            AccessGap(.trustedDatabases, .reason(.missingRight("VIEW ANY DATABASE"))),
            AccessGap(.programs, .reason(.missingRight("VIEW DEFINITION ON DATABASE::master"))),
        ])
    }

    @Test func aProgramThatTheServerDoesNotKnowIsAGap() async throws {
        let rows = Self.table(["sees_master", "is_found", "has_none"], [.int(1), .int(0), .int(0)])
        let held = try await Self.read(Self.open([(Self.programs, rows)]))
        #expect(held.gaps == Self.never + [AccessGap(.programs, .reason(.notGiven))])
    }

    /// Linux and Managed Instance: a grant there starts nothing, and a reader
    /// who does not see `master` misses nothing.
    @Test func aServerWithoutTheProgramsHasNoGrantOnThem() async throws {
        let rows = Self.table(
            ["sees_master", "is_found", "has_none", "is_on", "program", "holder", "login", "privilege", "state"],
            [.int(0), .int(1), .int(1), .int(0), .text("xp_cmdshell"), .text("ann"), .text("ann"), .text("EXECUTE"), .text("G")]
        )
        let held = try await Self.read(Self.open([(Self.programs, rows)]))
        #expect(Self.given(held).isEmpty && held.canStartPrograms == nil)
        #expect(held.gaps == Self.never + [AccessGap(.programs, .reason(.engineHasNone))])
    }

    /// The names of databases that are online can all be there while those of
    /// the others are not.
    @Test func databasesThatAreOfflineTakeAnotherRight() async throws {
        let rows = Self.table(["name", "is_open", "sees_offline", "sees_all"], [.text("shop"), .int(1), .int(0), .int(1)])
        let held = try await Self.read(Self.open([(Self.databases, rows)]))
        #expect(held.gaps == Self.never + [AccessGap(.otherDatabases, .reason(.missingRight("ALTER ANY DATABASE")))])
    }

    /// The permissions are shown and what they are on is not.
    @Test func permissionsOnHiddenObjectsAreAGap() async throws {
        let missing = AccessGap.Cause.reason(.missingRight("VIEW DEFINITION"))
        let inside = try await Self.read(Self.open([(Self.hidden, Self.table(["hides_objects"], [.int(1)]))]))
        #expect(inside.gaps == Self.never + [AccessGap(.tables, missing)])

        let nameless = Self.table(
            ["level", "schema", "holder", "privilege", "state"], [.text("schema"), .null, .text("staff"), .text("SELECT"), .text("G")]
        )
        let around = try await Self.read(Self.open([(Self.owners, ActivityRows(columns: [], rows: [])), (Self.containers, nameless)]))
        #expect(around.gaps == Self.never + [AccessGap(.grants, missing)])
        #expect(Self.given(around).isEmpty)
    }

    @Test(arguments: [("16.0.4135.4", "3", "16.0.4135.4"), ("12.0.2000.8", "8", nil)] as [(String, String, String?)])
    func theVersionIsThatOfAnOwnServer(version: String, edition: String, expected: String?) async throws {
        let answer = Self.table(["", ""], [.text(version), .text(edition)])
        #expect(try await Self.read(Self.open([(SQLServerVersionGate.probeSQL, answer)])).version == expected)
    }

    /// Nothing else needs it, so a server that does not tell it has no gap.
    @Test func aVersionThatIsNotToldCostsNothing() async throws {
        let probe = SQLServerVersionGate.probeSQL, known = try await Self.read(Self.open())
        let lost = DriverError.queryFailed(message: "secret", code: 4060)
        for catalog in [Self.open(failing: [(probe, lost)]), Self.open(late: [probe]), Self.open([(probe, Self.table(["", ""], [.null, .null]))])] {
            #expect(try await Self.read(catalog) == known)
        }
        #expect(known.version == nil && known.gaps == Self.never)
        // The number of Azure SQL Database says nothing, so it is not asked for.
        let azure = Self.open()
        _ = try await Self.read(azure, Self.scope(.azureSQLDatabase))
        let sent = await azure.statements
        #expect(!sent.contains(probe))
    }

    /// Everything before the tables is kept, and no more is asked.
    @Test func tablesThatTakeTooLongAreAGapOfTheirOwn() async throws {
        let rows = Self.table(Self.ofPrograms, Self.program("xp_cmdshell", "ann", "S", login: "ann"))
        let catalog = Self.open([(Self.programs, rows)], late: [Self.counted])
        let held = try await Self.read(catalog)
        #expect(held.gaps == Self.never + [AccessGap(.tables, .reason(.tookTooLong))])
        #expect(Self.given(held) == [HeldGrant(AccessGrant(Self.ann, ["EXECUTE"], on: Self.shell))])
        let sent = await catalog.statements
        #expect(sent.count == 12 && sent.last?.contains(Self.counted) == true)
    }

    /// The server refuses a closed database to everybody who has no user in it,
    /// also to a login that may see every definition.
    @Test func aClosedDatabaseIsMissingTheRightToEnterIt() async throws {
        let rows = Self.table(["name", "is_open", "opens", "sees_offline", "sees_all"], [.text("shop"), .int(1), .int(0), .int(1), .int(1)])
        var fields = ServerErrorFields()
        fields.isRefusal = true
        let error = DriverError.queryFailed(message: "secret", code: 916, fields: fields)
        let held = try await Self.read(Self.open([(Self.databases, rows)], failing: [("[shop].sys", error)]))
        let missing = AccessGap.Cause.reason(.missingRight("CONNECT"))
        #expect(held.gaps == Self.never + [AccessGap(.signIn, missing), AccessGap(.grants, missing), AccessGap(.tables, missing)])
    }

    /// Its server refuses the catalog of another database, and a reader there
    /// sees nothing of the logins.
    @Test(arguments: [("shop", .keptIn(database: "master")), ("master", .notRead)] as [(String, AccessGap.Cause)])
    func azureIsOnlyAskedAboutItsOwnDatabase(database: String, cause: AccessGap.Cause) async throws {
        let catalog = Self.open()
        let held = try await Self.read(catalog, Self.scope(.azureSQLDatabase, database: database))
        for sql in await catalog.statements {
            #expect(!sql.contains("sys.server_") && !sql.contains("sys.sql_logins") && !sql.contains("sys.databases"), "\(sql)")
            #expect(!sql.contains("master.") && !sql.contains("].sys."), "\(sql)")
        }
        #expect(held.gaps == Self.never + [
            AccessGap(.accounts, cause), AccessGap(.signIn, cause), AccessGap(.otherDatabases, cause),
            AccessGap(.programs, .reason(.engineHasNone)), AccessGap(.trustedDatabases, .reason(.engineHasNone)),
        ])
        #expect(held.grants.filter { $0.grant.object.level == .server }.isEmpty)
    }

    /// A count does not name its objects, so the server has to leave out what
    /// it gives to everybody. The same right of anybody else is counted.
    @Test func whatPublicHasByInstallationIsNotCounted() async throws {
        let catalog = Self.open()
        _ = try await Self.read(catalog)
        let counts = await catalog.statements.filter { $0.contains("COUNT(*) AS objects") && $0.contains("database_permissions") }
        #expect(counts.count == 1)
        #expect(counts.filter { !$0.contains("AND (g.name <> 'public' OR o.is_ms_shipped = 0)") }.isEmpty)
    }

    @Test func moreRowsThanAreReadAreAGap() async throws {
        let row: [BerryValue] = [.text("table"), .text("sales"), .text("staff"), .text("SELECT"), .text("G"), .int(1), .text("t")]
        let columns = ["level", "schema", "holder", "privilege", "state", "objects", "example"]
        let granted = SQLServerDialect.counted(SQLServerDialect().databasePermissions(Self.scope(), where: SQLServerDialect.isNotInstalled))
        func held(_ count: Int) async throws -> HeldAccess {
            try await Self.read(Self.open([(granted, ActivityRows(columns: columns, rows: Array(repeating: row, count: count)))]))
        }
        let all = try await held(50_000), cut = try await held(50_001)
        #expect(Self.given(all).count == 50_000 && all.gaps == Self.never)
        #expect(Self.given(cut).count == 50_000)
        #expect(cut.gaps == Self.never + [AccessGap(.tables, .beyond(rows: 50_000))])
    }

    /// Each part has statements of its own, so that one refusal costs one part.
    @Test(arguments: [
        (onServer, .grants, "VIEW ANY DEFINITION"), (serverRoles, .grants, "VIEW ANY DEFINITION"), (signIn, .signIn, "VIEW ANY DEFINITION"),
        (databases, .otherDatabases, "VIEW ANY DATABASE"), (trusted, .trustedDatabases, "VIEW ANY DEFINITION"),
        (programs, .programs, "VIEW DEFINITION ON DATABASE::master"), (contained, .signIn, "VIEW DEFINITION"), (containers, .grants, "VIEW DEFINITION"),
        (principals, .grants, "VIEW DEFINITION"), (counted, .tables, "VIEW DEFINITION"),
        (hidden, .tables, "VIEW DEFINITION"),
    ] as [(String, AccessGap.Subject, String)])
    func aRefusedStatementIsAGapOfItsPart(text: String, subject: AccessGap.Subject, right: String) async throws {
        var fields = ServerErrorFields()
        fields.isRefusal = true
        let error = DriverError.queryFailed(message: "secret", code: 229, fields: fields)
        let held = try await Self.read(Self.open(failing: [(text, error)]))
        #expect(held.gaps == Self.never + [AccessGap(subject, .reason(.missingRight(right)))])
    }

    // MARK: Server roles

    /// The tab for one login names them too.
    @Test func aRoleOfSQLServer2022HoldsItsRightsInTheUsersTab() async throws {
        let grants = try await SQLServerDialect().grants(to: [AccountName("##MS_DefinitionReader##")], ScriptedCatalog(), scope: Self.scope())
        #expect(grants == [
            AccessGrant(
                AccountName("##MS_DefinitionReader##"),
                ["VIEW ANY DATABASE", "VIEW ANY DEFINITION", "VIEW ANY PERFORMANCE DEFINITION", "VIEW ANY SECURITY DEFINITION"], on: .server
            ),
        ])
    }

    @Test(arguments: [
        ("3", .sqlServer), ("8", .sqlServer), ("11", .sqlServer), ("5", .azureSQLDatabase), ("6", .azureSQLDatabase), ("12", .azureSQLDatabase),
    ]
        as [(String, AccessScope.Product)])
    func theEditionSaysWhetherThereAreLogins(edition: String, product: AccessScope.Product) async throws {
        let rows = Self.table(["edition", "db", "own_db"], [.text(edition), .text("shop"), .text("shop")])
        let scope = try await SQLServerDialect().accessScope(ScriptedCatalog([("EngineEdition", rows)]), database: "shop")
        #expect(scope.product == product)
    }
}
