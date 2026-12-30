import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

@Suite("What all roles of Postgres hold")
struct PostgresAccessReviewTests {
    private static let staff = AccountName("staff"), everyone = AccountName("PUBLIC", isEveryone: true)

    /// Texts that only one statement of the review has.
    private static let hidden = "IS NOT TRUE", others = "datallowconn", counted = "min(o.example)", containers = "AS maker\nFROM pg_database"
    private static let predefined = "AS name FROM pg_roles WHERE rolname LIKE", later = "pg_default_acl d", signIn = "rolvaliduntil"
    private static let files = "'pg_read_file'", parameters = "pg_parameter_acl a", roles = "a.admin_option"
    private static let attributes = "'CREATEROLE'", ofSystem = "i.initprivs"
    /// What no login gets an answer to.
    private static let never = [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)]

    private static func names(_ names: String...) -> ActivityRows {
        ActivityRows(columns: ["name"], rows: names.map { [.text($0)] })
    }

    private static func read(_ catalog: ScriptedCatalog, version: Int = 160_000) async throws -> HeldAccess {
        let scope = AccessScope(reader: AccountName("app"), database: "shop", everyone: [everyone], product: .postgres(version: version))
        return try await PostgresDialect().heldAccess(catalog, scope: scope)
    }

    // MARK: Statements

    @Test func theServerIsAskedWhatTheReaderMaySee() {
        #expect(PostgresDialect.hiddenCatalogs(version: 140_000) == """
            SELECT name FROM unnest(ARRAY['pg_roles', 'pg_auth_members', 'pg_database', 'pg_namespace', 'pg_class', 'pg_attribute', 'pg_proc', \
            'pg_default_acl', 'pg_init_privs']) AS name
            WHERE has_table_privilege('pg_catalog.' || name, 'SELECT') IS NOT TRUE
            """)
        #expect(PostgresDialect.hiddenCatalogs(version: 150_000).contains("'pg_init_privs', 'pg_parameter_acl'])"))
        #expect(PostgresDialect.otherDatabases == """
            SELECT datname AS name FROM pg_database
            WHERE datallowconn AND datname <> current_database()
            ORDER BY datname
            """)
    }

    @Test func grantsOnDatabasesAndSchemasAreListed() {
        #expect(PostgresDialect.containerGrants == """
            WITH o AS (SELECT 'database' AS level, d.datname AS db, NULL::text AS schema, NULL::text AS name, NULL::text AS col,
                   d.datdba AS owner, coalesce(d.datacl, acldefault('d', d.datdba)) AS acl, d.datdba AS maker
            FROM pg_database d WHERE true
            UNION ALL
            SELECT 'schema', current_database(), n.nspname::text, NULL, NULL, n.nspowner, coalesce(n.nspacl, acldefault('n', n.nspowner)),
                   n.nspowner
            FROM pg_namespace n WHERE n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema' \("")
            \("")
            )
            SELECT o.level, o.db, o.schema, o.name, o.col, h.rolname AS holder, false AS owned, x.is_grantable AS grantable,
                   string_agg(DISTINCT x.privilege_type, ',' ORDER BY x.privilege_type) AS privileges,
                   CASE WHEN x.grantor <> o.maker THEN pg_get_userbyid(x.grantor)::text END AS grantor
            FROM o CROSS JOIN LATERAL aclexplode(o.acl) x LEFT JOIN pg_roles h ON h.oid = x.grantee
            WHERE (x.grantee = 0 OR (h.oid IS NOT NULL)) AND x.grantee IS DISTINCT FROM o.owner
            GROUP BY o.level, o.db, o.schema, o.name, o.col, h.rolname, x.is_grantable, x.grantor, o.maker
            UNION ALL
            SELECT o.level, o.db, o.schema, o.name, o.col, h.rolname, true, true, NULL, NULL
            FROM o JOIN pg_roles h ON h.oid = o.owner WHERE h.oid IS NOT NULL
            ORDER BY 1, 2, 3, 6
            LIMIT 50001
            """)
        #expect(PostgresDialect.roleAttributes == """
            SELECT * FROM (
            \(PostgresDialect.attributes(where: "true"))
            ) a (level, db, schema, name, col, holder, owned, grantable, privileges, grantor)
            ORDER BY holder
            LIMIT 50001
            """)
    }

    /// The access list of an object that nobody changed is empty. It is left
    /// so for a table, and gives PUBLIC its right to a routine.
    @Test func theServerCountsTheGrantsOnTables() {
        #expect(PostgresDialect.countedGrants == """
            WITH o AS (
                SELECT 'table' AS level, c.relnamespace AS place, c.relowner AS owner, c.relacl AS acl, count(*) AS objects, min(c.relname::text) AS example
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'
                GROUP BY c.relnamespace, c.relowner, c.relacl
                UNION ALL
                SELECT 'column', c.relnamespace, NULL, a.attacl, count(*), min(c.relname::text)
                FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE a.attacl IS NOT NULL AND NOT a.attisdropped AND n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'
                GROUP BY c.relnamespace, a.attacl
                UNION ALL
                SELECT 'routine', p.pronamespace, p.proowner, coalesce(p.proacl, acldefault('f', p.proowner)), count(*), min(p.proname::text)
                FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'
                GROUP BY p.pronamespace, p.proowner, p.proacl
            )
            SELECT o.level, current_database() AS db, n.nspname::text AS schema, h.rolname::text AS holder, false AS owned, x.is_grantable AS grantable,
                   x.privileges, sum(o.objects)::bigint AS objects, min(o.example) AS example
            FROM o JOIN pg_namespace n ON n.oid = o.place
            CROSS JOIN LATERAL (
                SELECT e.grantee, e.is_grantable, string_agg(e.privilege_type, ',' ORDER BY e.privilege_type) AS privileges
                FROM (SELECT grantee, privilege_type, is_grantable FROM aclexplode(o.acl)
                      EXCEPT SELECT grantee, privilege_type, is_grantable FROM aclexplode(NULL)) e
                WHERE e.grantee IS DISTINCT FROM o.owner
                GROUP BY e.grantee, e.is_grantable
            ) x LEFT JOIN pg_roles h ON h.oid = x.grantee
            WHERE (x.grantee = 0 OR h.oid IS NOT NULL)
            GROUP BY o.level, n.nspname, h.rolname, x.is_grantable, x.privileges
            UNION ALL
            SELECT o.level, current_database(), n.nspname::text, h.rolname::text, true, true, NULL, sum(o.objects)::bigint, min(o.example)
            FROM o JOIN pg_namespace n ON n.oid = o.place JOIN pg_roles h ON h.oid = o.owner
            GROUP BY o.level, n.nspname, h.rolname
            ORDER BY 1, 3, 4
            LIMIT 50001
            """)
    }

    @Test func onTablesOfTheSystemOnlyWhatWasAddedIsListed() {
        #expect(PostgresDialect.systemGrants == """
            WITH o AS (
                SELECT 'table' AS level, n.nspname::text AS schema, c.relname::text AS name, NULL::text AS col, c.relowner AS owner, c.relacl AS acl,
                       c.oid, 0 AS part
                FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND n.nspname = 'pg_catalog'
                UNION ALL
                SELECT 'column', n.nspname::text, c.relname::text, a.attname::text, c.relowner, a.attacl, c.oid, a.attnum
                FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE a.attacl IS NOT NULL AND n.nspname = 'pg_catalog'
            )
            SELECT o.level, current_database() AS db, o.schema, o.name, o.col, h.rolname::text AS holder, false AS owned, x.is_grantable AS grantable,
                   x.privileges
            FROM o LEFT JOIN pg_init_privs i ON i.classoid = 'pg_class'::regclass AND i.objoid = o.oid AND i.objsubid = o.part
            CROSS JOIN LATERAL (
                SELECT e.grantee, e.is_grantable, string_agg(e.privilege_type, ',' ORDER BY e.privilege_type) AS privileges
                FROM (SELECT grantee, privilege_type, is_grantable FROM aclexplode(o.acl)
                      EXCEPT SELECT grantee, privilege_type, is_grantable FROM aclexplode(i.initprivs)) e
                WHERE e.grantee IS DISTINCT FROM o.owner
                GROUP BY e.grantee, e.is_grantable
            ) x LEFT JOIN pg_roles h ON h.oid = x.grantee
            WHERE (x.grantee = 0 OR h.oid IS NOT NULL)
            ORDER BY 1, 3, 4, 5, 6
            LIMIT 50001
            """)
    }

    @Test func functionsThatOpenFilesAreListedOneByOne() {
        let functions = """
            SELECT 'routine' AS level, current_database() AS db, n.nspname::text AS schema, p.proname::text AS name,
                   '(' || pg_get_function_identity_arguments(p.oid) || ')' AS col, p.proowner AS owner,
                   coalesce(p.proacl, acldefault('f', p.proowner)) AS acl, p.proowner AS maker
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE p.proname = 'dblink_connect_u' OR n.nspname = 'pg_catalog'
              AND p.proname IN ('pg_read_file', 'pg_read_binary_file', 'pg_ls_dir', 'pg_stat_file', 'lo_import', 'lo_export',
                                'pg_file_write', 'pg_file_rename', 'pg_file_unlink')
              AND (p.proname <> 'pg_file_rename' OR p.pronargs = 3)
            """
        #expect(PostgresDialect.fileFunctions == """
            SELECT * FROM (
            \(PostgresDialect.grants(on: functions, where: "h.oid IS NOT NULL"))
            ) g WHERE NOT g.owned
            """)
    }

    @Test func settingsAndRolesToGrantAreOneStatementEach() {
        let settings = """
            SELECT 'server' AS level, NULL::text AS db, NULL::text AS schema, a.parname AS name, NULL::text AS col,
                   10::oid AS owner, a.paracl AS acl, 10::oid AS maker
            FROM pg_parameter_acl a
            """
        #expect(PostgresDialect.parameterGrants == """
            SELECT * FROM (
            \(PostgresDialect.grants(on: settings, where: "h.oid IS NOT NULL"))
            ) g WHERE NOT g.owned
            LIMIT 50001
            """)
        #expect(PostgresDialect.grantableRoles == """
            SELECT DISTINCT m.rolname AS member, r.rolname AS role
            FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles r ON r.oid = a.roleid
            WHERE a.admin_option AND NOT (a.inherit_option OR a.set_option)
            ORDER BY 1, 2
            LIMIT 50001
            """)
    }

    /// A catalog or a column that the server does not have would be an error.
    @Test(arguments: [(100_000, false, false), (140_000, false, false), (150_000, true, false), (160_000, true, true)])
    func aServerIsAskedForWhatItHas(version: Int, parameters: Bool, roles: Bool) async throws {
        let catalog = ScriptedCatalog()
        let held = try await Self.read(catalog, version: version)
        let sent = await catalog.statements
        #expect(sent.contains { $0.contains("pg_parameter_acl") } == parameters)
        #expect(sent.contains { $0.contains("inherit_option") } == roles)
        // Before 11 the functions ask for a superuser, whatever is granted.
        #expect(sent.contains { $0.contains(Self.files) } == (version >= 110_000))
        #expect(held.gaps == Self.never + (version >= 110_000 ? [] : [AccessGap(.files, .notRead)]))
    }

    @Test func theEndOfAPasswordIsASecondOrNothing() {
        #expect(PostgresDialect.passwordExpiry == """
            SELECT rolname AS name,
                   CASE rolvaliduntil WHEN 'infinity' THEN NULL WHEN '-infinity' THEN 0
                        ELSE extract(epoch FROM rolvaliduntil)::bigint END AS expires
            FROM pg_roles WHERE rolcanlogin
            ORDER BY rolname
            LIMIT 50001
            """)
    }

    @Test func noStatementTouchesAPassword() async throws {
        let catalog = ScriptedCatalog()
        _ = try await Self.read(catalog)
        let sent = await catalog.statements
        #expect(sent.count == 12)
        for sql in sent {
            #expect(!sql.contains("pg_authid") && !sql.contains("pg_shadow") && !sql.contains("rolpassword"), "\(sql)")
        }
    }

    // MARK: What the catalogs say

    @Test func anOrdinaryLoginSeesAllRoles() async throws {
        let catalog = ScriptedCatalog([
            (Self.hidden, ActivityRows(columns: ["name"], rows: [])),
            (Self.others, Self.names("crm", "hr", "sales")),
            (Self.predefined, Self.names("pg_monitor", "pg_read_all_data")),
            (Self.signIn, ActivityRows(columns: ["name", "expires"], rows: [
                [.text("app"), .null], [.text("batch"), .int(1_767_225_600)], [.text("gone"), .int(0)],
            ])),
        ])
        let held = try await Self.read(catalog)
        #expect(held.gaps == Self.never + ["crm", "hr", "sales"].map { AccessGap(.database($0), .notChosen) })
        #expect(held.signIn == [
            SignInFacts(AccountName("app"), expiry: .never),
            SignInFacts(AccountName("batch"), expiry: .on(Date(timeIntervalSince1970: 1_767_225_600))),
            SignInFacts(AccountName("gone"), expiry: .on(Date(timeIntervalSince1970: 0))),
        ])
        #expect(held.grants == [
            HeldGrant(AccessGrant(AccountName("pg_read_all_data"), ["SELECT", "USAGE"], on: AccessObject(.database, database: "shop"))),
        ])
    }

    /// The name of the object is missing where it was counted, so that it
    /// cannot be taken for a grant on the schema.
    @Test func grantsKeepTheLevelOfWhatTheyAreOn() async throws {
        let containers = ActivityRows(
            columns: ["level", "db", "schema", "name", "col", "holder", "owned", "grantable", "privileges", "grantor"],
            rows: [
                [.text("schema"), .text("shop"), .text("public"), .null, .null, .null, .bool(false), .bool(false), .text("CREATE"), .null],
                [.text("schema"), .text("shop"), .text("public"), .null, .null, .null, .bool(false), .bool(false), .text("CREATE"), .text("boss")],
            ]
        )
        let attributes = ActivityRows(columns: containers.columns, rows: [
            [.text("server"), .null, .null, .null, .null, .text("staff"), .bool(false), .bool(false), .text("CREATEROLE,REPLICATION"), .null],
        ])
        let counted = ActivityRows(
            columns: ["level", "db", "schema", "holder", "owned", "grantable", "privileges", "objects", "example"],
            rows: [
                [.text("table"), .text("shop"), .text("sales"), .text("staff"), .bool(false), .bool(true), .text("INSERT,SELECT"), .int(120), .text("bills")],
                [.text("table"), .text("shop"), .text("sales"), .text("staff"), .bool(true), .bool(true), .null, .int(3), .text("notes")],
                [.text("column"), .text("shop"), .text("sales"), .null, .bool(false), .bool(false), .text("UPDATE"), .int(1), .text("orders")],
            ]
        )
        let catalog = ScriptedCatalog([(Self.counted, counted), (Self.containers, containers), (Self.attributes, attributes)])
        let held = try await Self.read(catalog)
        // The grant of `boss` stays when the owner takes its own back.
        let place = AccessObject(.schema, database: "shop", schema: "public")
        #expect(held.givenByOthers == [AccessGrant(Self.everyone, ["CREATE"], on: place, grantor: AccountName("boss"))])
        let tables = AccessObject(.table, database: "shop", schema: "sales")
        #expect(held.grants == [
            HeldGrant(AccessGrant(Self.everyone, ["CREATE"], on: AccessObject(.schema, database: "shop", schema: "public"))),
            HeldGrant(AccessGrant(Self.staff, ["CREATEROLE", "REPLICATION"], on: .server)),
            HeldGrant(AccessGrant(Self.staff, ["INSERT", "SELECT"], on: tables, isGrantable: true), count: 120, example: "bills"),
            HeldGrant(AccessGrant(Self.staff, [], on: tables, kind: .owned, isGrantable: true), count: 3, example: "notes"),
            HeldGrant(
                AccessGrant(Self.everyone, ["UPDATE"], on: AccessObject(.column, database: "shop", schema: "sales")), count: 1, example: "orders"
            ),
        ])
    }

    /// None of them is a grant on a user's table or a listed membership.
    @Test func theWaysAroundTheTablesAreRead() async throws {
        let columns = ["level", "db", "schema", "name", "col", "holder", "owned", "grantable", "privileges", "grantor"]
        let files = ActivityRows(columns: columns, rows: [
            [.text("routine"), .text("shop"), .text("pg_catalog"), .text("pg_read_file"), .text("(text)"), .text("staff"), .bool(false), .bool(false), .text("EXECUTE"), .null],
        ])
        let parameters = ActivityRows(columns: columns, rows: [
            [.text("server"), .null, .null, .text("archive_command"), .null, .text("staff"), .bool(false), .bool(true), .text("ALTER SYSTEM,SET"), .null],
        ])
        let roles = ActivityRows(columns: ["member", "role"], rows: [[.text("staff"), .text("owners")]])
        let ofSystem = ActivityRows(columns: columns, rows: [
            [.text("table"), .text("shop"), .text("pg_catalog"), .text("pg_authid"), .null, .text("staff"), .bool(false), .bool(false), .text("SELECT"), .null],
        ])
        let held = try await Self.read(ScriptedCatalog([
            (Self.files, files), (Self.parameters, parameters), (Self.roles, roles), (Self.ofSystem, ofSystem),
        ]))
        let file = AccessObject(.routine, database: "shop", schema: "pg_catalog", name: "pg_read_file", column: "(text)")
        let setting = AccessObject(.server, name: "archive_command", classWord: "PARAMETER")
        #expect(held.grants == [
            HeldGrant(AccessGrant(Self.staff, ["SELECT"], on: AccessObject(.table, database: "shop", schema: "pg_catalog", name: "pg_authid"))),
            HeldGrant(AccessGrant(Self.staff, ["EXECUTE"], on: file)),
            HeldGrant(AccessGrant(Self.staff, ["ALTER SYSTEM", "SET"], on: setting, isGrantable: true)),
        ])
        #expect(held.grantableRoles == [
            RoleMembership(Self.staff, in: AccountName("owners"), isActive: false, isGrantable: true, allowsSetRole: false),
        ])
    }

    /// Since version 16 a REVOKE takes what one role gave.
    @Test func whoGaveAMembershipIsAskedFrom16On() async throws {
        let rows = ActivityRows(
            columns: ["member", "role", "active", "grantable", "settable", "giver", "givers"],
            rows: [
                [.text("staff"), .text("owners"), .bool(true), .bool(false), .bool(true), .text("boss"), .int(1)],
                [.text("app"), .text("owners"), .bool(true), .bool(false), .bool(true), .text("boss"), .int(2)],
                [.text("ann"), .text("pg_database_owner"), .bool(true), .bool(false), .null, .null, .int(1)],
            ]
        )
        func scope(_ version: Int) -> AccessScope { AccessScope(reader: AccountName("app"), database: "shop", product: .postgres(version: version)) }
        let catalog = ScriptedCatalog([("pg_auth_members", rows)])
        let found = try await PostgresDialect().memberships(catalog, scope: scope(160_000))
        #expect(found.map(\.giver) == [.one(AccountName("boss")), .several, nil])
        _ = try await PostgresDialect().memberships(catalog, scope: scope(150_000))
        let sent = await catalog.statements
        #expect(sent.map { $0.contains("min(g.rolname::text) AS giver, count(*) AS givers") } == [true, false])
    }

    @Test func aMembershipIsTakenInTheNameOfItsGiver() {
        var membership = RoleMembership(Self.staff, in: AccountName("owners"))
        #expect(PostgresDialect().revokeStatement(for: membership) == #"REVOKE "owners" FROM "staff""#)
        membership.giver = .one(AccountName(#"o"d"#))
        #expect(PostgresDialect().revokeStatement(for: membership) == #"REVOKE "owners" FROM "staff" GRANTED BY "o""d""#)
        membership.giver = .several
        #expect(PostgresDialect().revokeStatement(for: membership) == nil)
    }

    @Test func whatLaterTablesGetIsRead() async throws {
        let rows = ActivityRows(
            columns: ["maker", "schema", "is_sequence", "holder", "changeable", "privileges"],
            rows: [[.text("boss"), .text("sales"), .bool(false), .null, .bool(false), .text("SELECT")]]
        )
        let held = try await Self.read(ScriptedCatalog([(Self.later, rows)]))
        #expect(held.later == [
            LaterGrant(maker: AccountName("boss"), schema: "sales", holder: Self.everyone, privileges: ["SELECT"], isChangeable: false),
        ])
    }

    // MARK: What is not seen

    @Test(arguments: [
        (containers, .grants), (attributes, .grants), (counted, .tables), (ofSystem, .tables), (files, .files), (parameters, .parameters),
        (roles, .accounts), (later, .laterGrants), (signIn, .signIn),
    ] as [(String, AccessGap.Subject)])
    func moreRowsThanAreReadAreAGap(text: String, subject: AccessGap.Subject) async throws {
        func gaps(_ count: Int) async throws -> [AccessGap] {
            let rows = ActivityRows(columns: ["none"], rows: Array(repeating: [.int(1)], count: count))
            return try await Self.read(ScriptedCatalog([(text, rows)])).gaps
        }
        #expect(try await gaps(50_000) == Self.never)
        #expect(try await gaps(50_001) == Self.never + [AccessGap(subject, .beyond(rows: 50_000))])
    }

    /// The other parts are not in the way of the first rows.
    @Test func theRowsWithinTheLimitAreKept() async throws {
        let row: [BerryValue] = [.text("table"), .text("shop"), .text("sales"), .text("staff"), .bool(false), .bool(false), .text("SELECT"), .int(1), .text("t")]
        let columns = ["level", "db", "schema", "holder", "owned", "grantable", "privileges", "objects", "example"]
        let rows = ActivityRows(columns: columns, rows: Array(repeating: row, count: 50_001))
        #expect(try await Self.read(ScriptedCatalog([(Self.counted, rows)])).grants.count == 50_000)
    }

    /// The right is named, and what needs it is not asked for.
    @Test func aCatalogThatIsHiddenIsAGapOfWhatItTells() async throws {
        let catalog = ScriptedCatalog([(Self.hidden, Self.names("pg_class")), (Self.signIn, Self.names("app"))])
        let held = try await Self.read(catalog)
        #expect(held.gaps == Self.never + [AccessGap(.tables, .reason(.missingRight("SELECT ON pg_class")))])
        #expect(held.signIn.map(\.account) == [AccountName("app")])
        let sent = await catalog.statements
        #expect(sent.filter { $0.contains(Self.counted) }.isEmpty)
    }

    /// Each has a statement of its own, so that one refusal costs one part.
    @Test(arguments: [
        (hidden, .accounts), (others, .otherDatabases), (containers, .grants), (predefined, .grants), (attributes, .grants), (counted, .tables),
        (ofSystem, .tables), (files, .files), (parameters, .parameters), (roles, .accounts), (later, .laterGrants), (signIn, .signIn),
    ] as [(String, AccessGap.Subject)])
    func aRefusedStatementIsAGapOfItsPart(text: String, subject: AccessGap.Subject) async throws {
        var fields = ServerErrorFields()
        fields.code = "XX000"
        let error = DriverError.queryFailed(message: "secret", code: nil, fields: fields)
        let catalog = ScriptedCatalog(failing: [(text, error)])
        let held = try await Self.read(catalog)
        #expect(held.gaps == Self.never + [AccessGap(subject, .reason(.serverError(code: "XX000")))])
    }

    /// The same error is a limit in time while nobody cancels.
    @Test(arguments: [hidden, containers, counted, signIn])
    func aCancelEndsTheReview(text: String) async {
        let catalog = ScriptedCatalog(failing: [(text, DriverError.cancelled)])
        let review = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Self.read(catalog)
        }
        await #expect(throws: DriverError.self) { try await review.value }
    }

    /// The catalogs are readable, so the refusal is about a function.
    @Test func aRefusalNamesWhatIsMissing() async throws {
        var fields = ServerErrorFields()
        fields.code = "42501"
        fields.isRefusal = true
        let catalog = ScriptedCatalog(failing: [(Self.counted, DriverError.queryFailed(message: "secret", code: nil, fields: fields))])
        let held = try await Self.read(catalog)
        #expect(held.gaps == Self.never + [AccessGap(.tables, .reason(.missingRight("EXECUTE ON a function of pg_catalog")))])
    }
}
