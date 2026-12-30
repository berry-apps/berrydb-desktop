import BerryDriverKit
import Foundation

/// Roles, their attributes and the grants on databases are those of the whole
/// server. Schemas and what is in them are read in the open database alone
/// (https://www.postgresql.org/docs/current/catalogs-overview.html).
extension PostgresDialect: AccessReviewing {
    /// These catalogs show every row to everybody who may select from them,
    /// so the server is asked for that right first. It can be taken away like
    /// that on any other table.
    ///
    /// `pg_authid` has the passwords and is never read, so whether one is
    /// empty stays unknown.
    public func readHeldAccess(_ server: any ActivityQuerying, scope: AccessScope) async throws -> HeldAccess {
        let version = if case .postgres(let version) = scope.product { version } else { 0 }
        var gaps = [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)]
        let hidden = try await gaps.answer(about: .accounts, needing: "EXECUTE ON has_table_privilege", on: .postgres) {
            Set(try await rows(Self.hiddenCatalogs(version: version), server).compactMap { $0.text("name") })
        } ?? []

        /// One part of the review, which the catalogs in `sources` tell.
        func part<Value: Sendable>(
            _ subject: AccessGap.Subject, from sources: [String], gaps: inout [AccessGap], _ read: () async throws -> Value
        ) async throws -> Value? {
            if let source = sources.first(where: hidden.contains) {
                gaps.add(AccessGap(subject, .reason(.missingRight("SELECT ON \(source)"))))
                return nil
            }
            return try await gaps.answer(about: subject, needing: "EXECUTE ON a function of pg_catalog", on: .postgres, read)
        }

        let others = try await part(.otherDatabases, from: ["pg_database"], gaps: &gaps) { try await rows(Self.otherDatabases, server) }
        gaps += (others ?? []).compactMap { $0.text("name").map { AccessGap(.database($0), .notChosen) } }

        let onContainers = try await part(.grants, from: ["pg_roles", "pg_database", "pg_namespace"], gaps: &gaps) {
            (rows: try await rows(Self.containerGrants, server), predefined: try await predefinedGrants(server, scope: scope))
        }
        // Apart from the schemas, whose number would push them behind the limit.
        let attributes = try await part(.grants, from: ["pg_roles"], gaps: &gaps) { try await rows(Self.roleAttributes, server) }
        let listed = (gaps.bounded(onContainers?.rows ?? [], about: .grants) + gaps.bounded(attributes ?? [], about: .grants))
            .compactMap(Self.grant)
        var held = HeldAccess(
            grants: AccessGrant.withoutGrantors(listed + (onContainers?.predefined ?? [])).map { HeldGrant($0) }
        )
        held.givenByOthers = listed.filter { $0.grantor != nil }

        let sources = ["pg_roles", "pg_namespace", "pg_class", "pg_attribute", "pg_proc"]
        let counted = try await part(.tables, from: sources, gaps: &gaps) { try await rows(Self.countedGrants, server) }
        held.grants += gaps.bounded(counted ?? [], about: .tables).compactMap { row in
            Self.grant(row).map { HeldGrant($0, count: row.text("objects").flatMap { Int($0) }, example: row.text("example")) }
        }

        let ofSystem = try await part(.tables, from: ["pg_roles", "pg_namespace", "pg_class", "pg_attribute", "pg_init_privs"], gaps: &gaps) {
            try await rows(Self.systemGrants, server)
        }
        held.grants += gaps.bounded(ofSystem ?? [], about: .tables).compactMap(Self.grant).map { HeldGrant($0) }

        if version >= 110_000 {
            let files = try await part(.files, from: ["pg_roles", "pg_namespace", "pg_proc"], gaps: &gaps) {
                try await rows(Self.fileFunctions, server)
            }
            held.grants += gaps.bounded(files ?? [], about: .files).compactMap(Self.grant).map { HeldGrant($0) }
        } else {
            // There the functions themselves ask for a superuser, and what is
            // granted says nothing
            // (https://www.postgresql.org/docs/11/release-11.html).
            gaps.append(AccessGap(.files, .notRead))
        }

        if version >= 150_000 {
            let parameters = try await part(.parameters, from: ["pg_roles", "pg_parameter_acl"], gaps: &gaps) {
                try await rows(Self.parameterGrants, server)
            }
            held.grants += gaps.bounded(parameters ?? [], about: .parameters).compactMap(Self.grant).map { found in
                var grant = found
                grant.object.classWord = "PARAMETER"
                return HeldGrant(grant)
            }
        }

        if version >= 160_000 {
            let roles = try await part(.accounts, from: ["pg_roles", "pg_auth_members"], gaps: &gaps) {
                try await rows(Self.grantableRoles, server)
            }
            held.grantableRoles = gaps.bounded(roles ?? [], about: .accounts).compactMap { row in
                guard let member = row.text("member"), let role = row.text("role") else { return nil }
                return RoleMembership(AccountName(member), in: AccountName(role), isActive: false, isGrantable: true, allowsSetRole: false)
            }
        }

        let later = try await part(.laterGrants, from: ["pg_roles", "pg_namespace", "pg_default_acl"], gaps: &gaps) {
            try await rows(Self.boundedLaterGrants, server)
        }
        held.later = gaps.bounded(later ?? [], about: .laterGrants).compactMap(Self.laterGrant)

        let signIn = try await part(.signIn, from: ["pg_roles"], gaps: &gaps) { try await rows(Self.passwordExpiry, server) }
        held.signIn = gaps.bounded(signIn ?? [], about: .signIn).compactMap { row in
            guard let name = row.text("name") else { return nil }
            let end = row.text("expires").flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            return SignInFacts(AccountName(name), expiry: end.map(SignInFacts.Expiry.on) ?? .never)
        }
        held.gaps = gaps
        return held
    }

    // MARK: Statements

    /// No answer counts as no right
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-ACCESS).
    /// A name that the server does not have would be an error.
    static func hiddenCatalogs(version: Int) -> String {
        let names = [
            "pg_roles", "pg_auth_members", "pg_database", "pg_namespace", "pg_class", "pg_attribute", "pg_proc", "pg_default_acl",
            "pg_init_privs",
        ] + (version >= 150_000 ? ["pg_parameter_acl"] : [])
        return """
            SELECT name FROM unnest(ARRAY[\(names.map { "'\($0)'" }.joined(separator: ", "))]) AS name
            WHERE has_table_privilege('pg_catalog.' || name, 'SELECT') IS NOT TRUE
            """
    }

    /// Those that somebody can connect to. A template can be one of them, and
    /// who may create databases can copy what is in it
    /// (https://www.postgresql.org/docs/current/manage-ag-templatedbs.html).
    static let otherDatabases = """
        SELECT datname AS name FROM pg_database
        WHERE datallowconn AND datname <> current_database()
        ORDER BY datname
        """

    private static let limit = "LIMIT \(HeldAccess.mostRows + 1)"

    /// An access list can hold the number of a role that is gone. Without a
    /// name it would look like PUBLIC, whose number is 0
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-ACLITEM-FN-TABLE).
    private static let isThere = "h.oid IS NOT NULL"

    static let containerGrants = grants(
        on: objects(withRelations: false, withRoutines: false, withTemplates: true), where: isThere
    ) + "\nORDER BY 1, 2, 3, 6\n\(limit)"

    /// REPLICATION is among them.
    static let roleAttributes = """
        SELECT * FROM (
        \(attributes(where: "true"))
        ) a (level, db, schema, name, col, holder, owned, grantable, privileges, grantor)
        ORDER BY holder
        \(limit)
        """

    /// Who holds what by the access list `o.acl`, one row for each holder. A
    /// privilege that two granted is one.
    /// - Parameter installed: the list the object came with, whose entries are
    ///   left out.
    private static func holders(besides installed: String = "NULL") -> String {
        """
        CROSS JOIN LATERAL (
            SELECT e.grantee, e.is_grantable, string_agg(e.privilege_type, ',' ORDER BY e.privilege_type) AS privileges
            FROM (SELECT grantee, privilege_type, is_grantable FROM aclexplode(o.acl)
                  EXCEPT SELECT grantee, privilege_type, is_grantable FROM aclexplode(\(installed))) e
            WHERE e.grantee IS DISTINCT FROM o.owner
            GROUP BY e.grantee, e.is_grantable
        ) x LEFT JOIN pg_roles h ON h.oid = x.grantee
        WHERE (x.grantee = 0 OR \(isThere))
        """
    }

    private static let relations = "c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')"

    /// A server with 100,000 tables has more grants than anybody reads, so it
    /// counts them. Most tables of a schema have the same access list, and
    /// each list is taken apart once. A table without one is its owner's
    /// alone, but a routine without one is open to PUBLIC
    /// (https://www.postgresql.org/docs/current/ddl-priv.html).
    static let countedGrants = """
        WITH o AS (
            SELECT 'table' AS level, c.relnamespace AS place, c.relowner AS owner, c.relacl AS acl, count(*) AS objects, min(c.relname::text) AS example
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(relations) AND \(userSchemas)
            GROUP BY c.relnamespace, c.relowner, c.relacl
            UNION ALL
            SELECT 'column', c.relnamespace, NULL, a.attacl, count(*), min(c.relname::text)
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE a.attacl IS NOT NULL AND NOT a.attisdropped AND \(userSchemas)
            GROUP BY c.relnamespace, a.attacl
            UNION ALL
            SELECT 'routine', p.pronamespace, p.proowner, coalesce(p.proacl, acldefault('f', p.proowner)), count(*), min(p.proname::text)
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE \(userSchemas)
            GROUP BY p.pronamespace, p.proowner, p.proacl
        )
        SELECT o.level, current_database() AS db, n.nspname::text AS schema, h.rolname::text AS holder, false AS owned, x.is_grantable AS grantable,
               x.privileges, sum(o.objects)::bigint AS objects, min(o.example) AS example
        FROM o JOIN pg_namespace n ON n.oid = o.place
        \(holders())
        GROUP BY o.level, n.nspname, h.rolname, x.is_grantable, x.privileges
        UNION ALL
        SELECT o.level, current_database(), n.nspname::text, h.rolname::text, true, true, NULL, sum(o.objects)::bigint, min(o.example)
        FROM o JOIN pg_namespace n ON n.oid = o.place JOIN pg_roles h ON h.oid = o.owner
        GROUP BY o.level, n.nspname, h.rolname
        ORDER BY 1, 3, 4
        \(limit)
        """

    /// What was granted on tables of the system after the server was
    /// installed, SELECT on `pg_authid` for example, which has the hashes of
    /// all passwords. Every server gives PUBLIC some rights there, and
    /// `pg_init_privs` has those
    /// (https://www.postgresql.org/docs/current/catalog-pg-init-privs.html).
    /// It has none of `information_schema`, which is made later
    /// (`initialize_data_directory` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/bin/initdb/initdb.c).
    static let systemGrants = """
        WITH o AS (
            SELECT 'table' AS level, n.nspname::text AS schema, c.relname::text AS name, NULL::text AS col, c.relowner AS owner, c.relacl AS acl,
                   c.oid, 0 AS part
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(relations) AND n.nspname = 'pg_catalog'
            UNION ALL
            SELECT 'column', n.nspname::text, c.relname::text, a.attname::text, c.relowner, a.attacl, c.oid, a.attnum
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE a.attacl IS NOT NULL AND n.nspname = 'pg_catalog'
        )
        SELECT o.level, current_database() AS db, o.schema, o.name, o.col, h.rolname::text AS holder, false AS owned, x.is_grantable AS grantable,
               x.privileges
        FROM o LEFT JOIN pg_init_privs i ON i.classoid = 'pg_class'::regclass AND i.objoid = o.oid AND i.objsubid = o.part
        \(holders(besides: "i.initprivs"))
        ORDER BY 1, 3, 4, 5, 6
        \(limit)
        """

    static let boundedLaterGrants = laterGrants(" AND (x.grantee = 0 OR \(isThere))") + "\nORDER BY 1, 2, 3, 4\n\(limit)"

    /// Functions that take the name of a file on the server. By default only
    /// superusers may run them. The first four are in
    /// https://www.postgresql.org/docs/current/functions-admin.html,
    /// `lo_import` and `lo_export` in
    /// https://www.postgresql.org/docs/current/lo-funcs.html, and the rest in
    /// the extension https://www.postgresql.org/docs/16/adminpack.html, which
    /// ends with version 16. PUBLIC may run its `pg_file_rename` with two
    /// arguments, which calls the one with three as the caller, so only that
    /// one counts.
    ///
    /// `pg_ls_logdir` and others that list one directory of the server are
    /// left out: they open no file, and `pg_monitor` may run them by default.
    ///
    /// `dblink_connect_u` opens no file, but signs in to another server as
    /// the one that this server runs as, and it can be in any schema
    /// (https://www.postgresql.org/docs/current/contrib-dblink-connect-u.html).
    static let fileFunctions = grantsToOthers(on: """
        SELECT 'routine' AS level, current_database() AS db, n.nspname::text AS schema, p.proname::text AS name,
               '(' || pg_get_function_identity_arguments(p.oid) || ')' AS col, p.proowner AS owner,
               coalesce(p.proacl, acldefault('f', p.proowner)) AS acl, p.proowner AS maker
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE p.proname = 'dblink_connect_u' OR n.nspname = 'pg_catalog'
          AND p.proname IN ('pg_read_file', 'pg_read_binary_file', 'pg_ls_dir', 'pg_stat_file', 'lo_import', 'lo_export',
                            'pg_file_write', 'pg_file_rename', 'pg_file_unlink')
          AND (p.proname <> 'pg_file_rename' OR p.pronargs = 3)
        """)

    /// The rights to SET a setting that is kept to superusers, and to change
    /// one for the whole server with ALTER SYSTEM
    /// (https://www.postgresql.org/docs/current/catalog-pg-parameter-acl.html).
    /// The server takes the first superuser, 10, for the owner of all of them
    /// (https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/catalog/aclchk.c,
    /// `ExecGrant_Parameter`).
    static let parameterGrants = grantsToOthers(on: """
        SELECT 'server' AS level, NULL::text AS db, NULL::text AS schema, a.parname AS name, NULL::text AS col,
               10::oid AS owner, a.paracl AS acl, 10::oid AS maker
        FROM pg_parameter_acl a
        """) + "\n\(limit)"

    /// Without the owner, who is a superuser here.
    private static func grantsToOthers(on objects: String) -> String {
        "SELECT * FROM (\n\(grants(on: objects, where: isThere))\n) g WHERE NOT g.owned"
    }

    /// What `memberships` leaves out. Two grantors make two rows.
    static let grantableRoles = """
        SELECT DISTINCT m.rolname AS member, r.rolname AS role
        FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles r ON r.oid = a.roleid
        WHERE a.admin_option AND NOT (a.inherit_option OR a.set_option)
        ORDER BY 1, 2
        \(limit)
        """

    /// The end of the password, not of the role
    /// (https://www.postgresql.org/docs/current/sql-createrole.html). No date
    /// and `infinity` both mean that there is none. `-infinity` is before every
    /// date, so the first second of 1970 stands for it: neither fits a number
    /// of seconds.
    static let passwordExpiry = """
        SELECT rolname AS name,
               CASE rolvaliduntil WHEN 'infinity' THEN NULL WHEN '-infinity' THEN 0
                    ELSE extract(epoch FROM rolvaliduntil)::bigint END AS expires
        FROM pg_roles WHERE rolcanlogin
        ORDER BY rolname
        \(limit)
        """
}
