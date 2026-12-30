import BerryDriverKit

/// Roles and privileges from the catalogs every role may read, so nothing is
/// hidden from the reader. The objects of the system schemas are left out,
/// which the view says.
extension PostgresDialect: AccountReading {
    /// The owner of a schema or of the database holds no right to the tables
    /// in it, and a table in a schema without USAGE cannot be named
    /// (https://www.postgresql.org/docs/current/ddl-priv.html).
    public var accessRules: AccessRules {
        AccessRules(owningCovers: [.table], gates: [.schema: "USAGE", .database: "CONNECT"], administratorIsInherited: false)
    }

    /// A role can have another one set for its sessions (`ALTER ROLE … SET
    /// role`), which is then the `current_user`. The password is that of the
    /// `session_user`
    /// (https://www.postgresql.org/docs/current/functions-info.html).
    public func accessScope(_ server: any ActivityQuerying, database: String?) async throws -> AccessScope {
        let row = try await rows(
            "SELECT current_user AS reader, session_user AS sign_in, current_database() AS database, current_setting('server_version_num') AS version",
            server
        ).first
        return AccessScope(
            reader: AccountName(row?.text("reader") ?? ""), database: row?.text("database"),
            everyone: [Self.everyone], product: .postgres(version: row?.text("version").flatMap { Int($0) } ?? 0),
            signIn: row?.text("sign_in").map { AccountName($0) }
        )
    }

    /// The word GRANT takes. A role cannot have this name: the server
    /// reserves it (https://www.postgresql.org/docs/current/sql-createrole.html).
    static let everyone = AccountName("PUBLIC", isEveryone: true)

    /// The role with the identifier 10 is the one `initdb` made, and owns the
    /// catalog (`BOOTSTRAP_SUPERUSERID` in
    /// https://github.com/postgres/postgres/blob/master/src/include/catalog/pg_authid.dat).
    public func accounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo] {
        let sql = """
            SELECT rolname AS name, rolsuper AS superuser, rolcanlogin AS can_login, rolname LIKE 'pg\\_%' AS is_system,
                   oid = 10 AS is_first
            FROM pg_roles ORDER BY rolname
            """
        return try await rows(sql, server).compactMap { row in
            guard let name = row.text("name") else { return nil }
            let canSignIn = row.flag("can_login")
            return AccountInfo(
                AccountName(name), kind: canSignIn ? .password : .role, isAdministrator: row.flag("superuser"),
                canSignIn: canSignIn, isSystem: row.flag("is_system"), isPermanent: row.flag("is_system") || row.flag("is_first")
            )
        }
    }

    /// Before version 16 a member inherited from all its roles or from none;
    /// since then each membership says so, and whether it allows `SET ROLE`
    /// (https://www.postgresql.org/docs/16/catalog-pg-auth-members.html). One
    /// that allows neither lets the member only hand the role on. Two
    /// grantors make two rows.
    ///
    /// The owner of the database is a member of `pg_database_owner`, which no
    /// catalog lists
    /// (https://www.postgresql.org/docs/current/predefined-roles.html).
    public func memberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        let isPerMembership = if case .postgres(let version) = scope.product { version >= 160_000 } else { false }
        let sql = """
            SELECT m.rolname AS member, r.rolname AS role, bool_or(\(isPerMembership ? "a.inherit_option" : "m.rolinherit")) AS active,
                   bool_or(a.admin_option) AS grantable, \(isPerMembership ? "bool_or(a.set_option)" : "NULL::boolean") AS settable,
                   \(isPerMembership ? "min(g.rolname::text)" : "NULL::text") AS giver, count(*) AS givers
            FROM pg_auth_members a JOIN pg_roles m ON m.oid = a.member JOIN pg_roles r ON r.oid = a.roleid
            LEFT JOIN pg_roles g ON g.oid = a.grantor
            \(isPerMembership ? "WHERE a.inherit_option OR a.set_option" : "")
            GROUP BY m.rolname, r.rolname
            UNION ALL
            SELECT o.rolname, r.rolname, true, false, NULL, NULL, 1
            FROM pg_database d JOIN pg_roles o ON o.oid = d.datdba CROSS JOIN pg_roles r
            WHERE d.datname = current_database() AND r.rolname = 'pg_database_owner'
            """
        return try await rows(sql, server).compactMap { row in
            guard let member = row.text("member"), let role = row.text("role") else { return nil }
            var membership = RoleMembership(
                AccountName(member), in: AccountName(role), isActive: row.flag("active"), isGrantable: row.flag("grantable"),
                allowsSetRole: row.text("settable") == nil ? nil : row.flag("settable")
            )
            if let giver = row.text("giver") { membership.giver = row.text("givers") == "1" ? .one(AccountName(giver)) : .several }
            return membership
        }
    }

    public func grants(
        to holders: [AccountName], _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let names = Set(holders.filter { !$0.isEveryone }.map(\.name)).map(stringLiteral).joined(separator: ", ")
        let isHolder = names.isEmpty ? "false" : "h.rolname IN (\(names))"
        let sql = Self.grants(on: Self.objects(), where: isHolder) + "\nUNION ALL\n" + Self.attributes(where: isHolder)
        return try await rows(sql, server).compactMap(Self.grant) + Self.predefined(for: holders, scope: scope)
    }

    public func grants(
        on table: TableRef, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let objects = Self.objects(
            schema: "AND n.nspname = \(stringLiteral(table.database ?? "public"))",
            relation: "AND c.relname = \(stringLiteral(table.name))", withRoutines: false
        )
        let predefined = try await predefinedGrants(server, scope: scope)
        return try await rows(Self.grants(on: objects, where: "true"), server).compactMap(Self.grant) + predefined
    }

    /// Those of the predefined roles that this version has.
    func predefinedGrants(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccessGrant] {
        let roles = try await rows("SELECT rolname AS name FROM pg_roles WHERE rolname LIKE 'pg\\_%'", server)
        return Self.predefined(for: roles.compactMap { $0.text("name") }.map { AccountName($0) }, scope: scope)
    }

    static func grant(_ row: AccountRow) -> AccessGrant? {
        guard let level = self.level(row.text("level")) else { return nil }
        let object = AccessObject(
            level, database: row.text("db"), schema: row.text("schema"), name: row.text("name"), column: row.text("col")
        )
        return AccessGrant(
            row.text("holder").map { AccountName($0) } ?? everyone, row.list("privileges"), on: object,
            kind: row.flag("owned") ? .owned : .granted, isGrantable: row.flag("grantable"),
            grantor: row.text("grantor").map { AccountName($0) }
        )
    }

    private static func level(_ word: String?) -> AccessObject.Level? {
        switch word {
        case "server": .server
        case "database": .database
        case "schema": .schema
        case "table": .table
        case "column": .column
        case "routine": .routine
        default: nil
        }
    }

    static let userSchemas = "n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'"

    /// Each object with its owner and its privileges. An empty `acl` column
    /// stands for the defaults, which give PUBLIC some rights
    /// (https://www.postgresql.org/docs/current/ddl-priv.html). Routines are
    /// listed only when someone changed theirs: by default PUBLIC may run
    /// every one, and a list of them would hide the rest. `maker` is the
    /// owner also for a column, which has none of its own.
    static func objects(
        schema: String = "", relation: String = "", withRelations: Bool = true, withRoutines: Bool = true, withTemplates: Bool = false
    ) -> String {
        let relations = """
            UNION ALL
            SELECT 'table', current_database(), n.nspname::text, c.relname::text, NULL, c.relowner,
                   coalesce(c.relacl, acldefault((CASE WHEN c.relkind = 'S' THEN 's' ELSE 'r' END)::"char", c.relowner)), c.relowner
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND \(userSchemas) \(schema) \(relation)
            UNION ALL
            SELECT 'column', current_database(), n.nspname::text, c.relname::text, a.attname::text, NULL, a.attacl, c.relowner
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE a.attacl IS NOT NULL AND NOT a.attisdropped AND \(userSchemas) \(schema) \(relation)
            """
        let routines = """
            UNION ALL
            SELECT 'routine', current_database(), n.nspname::text, p.proname::text,
                   '(' || pg_get_function_identity_arguments(p.oid) || ')', p.proowner, p.proacl, p.proowner
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE p.proacl IS NOT NULL AND \(userSchemas)
            """
        return """
            SELECT 'database' AS level, d.datname AS db, NULL::text AS schema, NULL::text AS name, NULL::text AS col,
                   d.datdba AS owner, coalesce(d.datacl, acldefault('d', d.datdba)) AS acl, d.datdba AS maker
            FROM pg_database d WHERE \(withTemplates ? "true" : relation.isEmpty ? "NOT d.datistemplate" : "d.datname = current_database()")
            UNION ALL
            SELECT 'schema', current_database(), n.nspname::text, NULL, NULL, n.nspowner, coalesce(n.nspacl, acldefault('n', n.nspowner)),
                   n.nspowner
            FROM pg_namespace n WHERE \(userSchemas) \(schema)
            \(withRelations ? relations : "")
            \(withRoutines ? routines : "")
            """
    }

    /// The owner's own entry is left out, since the owner can give any right
    /// taken from the object back
    /// (https://www.postgresql.org/docs/current/sql-grant.html#SQL-GRANT-NOTES).
    /// The same privilege from two grantors is two rows, and each is taken
    /// back by its own grantor
    /// (https://www.postgresql.org/docs/current/sql-revoke.html#SQL-REVOKE-NOTES).
    static func grants(on objects: String, where isHolder: String) -> String {
        """
        WITH o AS (\(objects))
        SELECT o.level, o.db, o.schema, o.name, o.col, h.rolname AS holder, false AS owned, x.is_grantable AS grantable,
               string_agg(DISTINCT x.privilege_type, ',' ORDER BY x.privilege_type) AS privileges,
               CASE WHEN x.grantor <> o.maker THEN pg_get_userbyid(x.grantor)::text END AS grantor
        FROM o CROSS JOIN LATERAL aclexplode(o.acl) x LEFT JOIN pg_roles h ON h.oid = x.grantee
        WHERE (x.grantee = 0 OR (\(isHolder))) AND x.grantee IS DISTINCT FROM o.owner
        GROUP BY o.level, o.db, o.schema, o.name, o.col, h.rolname, x.is_grantable, x.grantor, o.maker
        UNION ALL
        SELECT o.level, o.db, o.schema, o.name, o.col, h.rolname, true, true, NULL, NULL
        FROM o JOIN pg_roles h ON h.oid = o.owner WHERE \(isHolder)
        """
    }

    /// Rights a role has by its attributes, which its members do not get.
    static func attributes(where isHolder: String) -> String {
        """
        SELECT 'server', NULL, NULL, NULL, NULL, h.rolname, false, false,
               concat_ws(',', CASE WHEN h.rolcreaterole THEN 'CREATEROLE' END, CASE WHEN h.rolcreatedb THEN 'CREATEDB' END,
                         CASE WHEN h.rolreplication THEN 'REPLICATION' END, CASE WHEN h.rolbypassrls THEN 'BYPASSRLS' END),
               NULL
        FROM pg_roles h
        WHERE (h.rolcreaterole OR h.rolcreatedb OR h.rolreplication OR h.rolbypassrls) AND \(isHolder)
        """
    }

    /// What the server grants by the name of a role alone
    /// (https://www.postgresql.org/docs/current/predefined-roles.html).
    private static func predefined(for holders: [AccountName], scope: AccessScope) -> [AccessGrant] {
        holders.compactMap { holder in
            let privileges: [String]
            switch holder.name {
            case "pg_read_all_data": privileges = ["SELECT", "USAGE"]
            case "pg_write_all_data": privileges = ["DELETE", "INSERT", "UPDATE", "USAGE"]
            case "pg_maintain": privileges = ["MAINTAIN"]
            default: return nil
            }
            return AccessGrant(holder, privileges, on: AccessObject(.database, database: scope.database))
        }
    }

    // MARK: Statements

    public func statement(for grant: AccessGrant, scope: AccessScope) -> String? {
        let holder = text(of: grant.holder), object = grant.object
        let place = self.place(object)
        if grant.kind == .owned {
            switch object.level {
            case .database: return "ALTER DATABASE \(quoteIdentifier(object.database ?? "")) OWNER TO \(holder)"
            case .schema: return "ALTER SCHEMA \(place) OWNER TO \(holder)"
            case .table: return "ALTER TABLE \(place) OWNER TO \(holder)"
            case .server, .column, .routine, .principal: return nil
            }
        }
        // A predefined role holds its rights without a statement.
        guard !grant.privileges.isEmpty, !grant.holder.name.hasPrefix("pg_") else { return nil }
        if isAttribute(grant) { return "ALTER ROLE \(holder) WITH \(grant.privileges.joined(separator: " "))" }
        return privileges(of: grant, scope).map { "GRANT \($0) TO \(holder)\(grant.isGrantable ? " WITH GRANT OPTION" : "")" }
    }

    private func text(of holder: AccountName) -> String { holder.isEveryone ? "PUBLIC" : quoteIdentifier(holder.name) }

    private func place(_ object: AccessObject) -> String {
        [object.schema, object.name].compactMap { $0 }.map(quoteIdentifier).joined(separator: ".")
    }

    /// A setting has the level of the server too, with a class word.
    private func isAttribute(_ grant: AccessGrant) -> Bool { grant.object.level == .server && grant.object.classWord == nil }

    /// `SELECT ON TABLE t`, as both GRANT and REVOKE take it.
    private func privileges(of grant: AccessGrant, _ scope: AccessScope) -> String? {
        let object = grant.object, place = self.place(object)
        let words = grant.privileges.joined(separator: ", ")
        switch object.level {
        case .server:
            return object.classWord.map { "\(words) ON \($0) \(place)" }
        case .database:
            return "\(words) ON DATABASE \(quoteIdentifier(object.database ?? ""))"
        case .schema:
            return "\(words) ON SCHEMA \(place)"
        case .table:
            // `ON TABLE` takes a sequence too, except for USAGE, which only a
            // sequence has.
            return "\(words) ON \(grant.privileges.contains("USAGE") ? "SEQUENCE" : "TABLE") \(place)"
        case .column:
            let column = quoteIdentifier(object.column ?? "")
            return "\(grant.privileges.map { "\($0) (\(column))" }.joined(separator: ", ")) ON \(place)"
        case .routine:
            // ROUTINE covers procedures too and is new in version 11
            // (https://www.postgresql.org/docs/11/sql-grant.html).
            let hasProcedures = if case .postgres(let version) = scope.product { version >= 110_000 } else { true }
            return "\(words) ON \(hasProcedures ? "ROUTINE" : "FUNCTION") \(place)\(object.column ?? "()")"
        case .principal:
            return nil
        }
    }

    /// Since version 16 a membership says itself whether it inherits, and
    /// what is not written is taken from the member's attribute
    /// (https://www.postgresql.org/docs/16/sql-grant.html). The owner of the
    /// database is in `pg_database_owner` without a statement, and none can
    /// add a member to it.
    public func statements(for memberships: [RoleMembership]) -> [String] {
        memberships.filter { $0.role.name != "pg_database_owner" }.map { membership in
            let sql = "GRANT \(quoteIdentifier(membership.role.name)) TO \(quoteIdentifier(membership.member.name))"
            guard let allowsSetRole = membership.allowsSetRole else {
                return membership.isGrantable ? sql + " WITH ADMIN OPTION" : sql
            }
            func word(_ flag: Bool) -> String { flag ? "TRUE" : "FALSE" }
            let options = "ADMIN \(word(membership.isGrantable)), INHERIT \(word(membership.isActive)), SET \(word(allowsSetRole))"
            return "\(sql) WITH \(options)"
        }
    }

    public func dropStatement(for account: AccountInfo) -> String? {
        account.isPermanent ? nil : dropUserSQL(username: account.name.name, host: nil)
    }
}

extension PostgresDialect: AccessRevoking {
    /// An attribute of a role is taken away by its opposite, such as
    /// `NOCREATEROLE` (https://www.postgresql.org/docs/current/sql-alterrole.html).
    package func revokeStatement(for grant: AccessGrant, scope: AccessScope) -> String? {
        guard grant.kind == .granted, !grant.privileges.isEmpty, !grant.holder.name.hasPrefix("pg_") else { return nil }
        let holder = text(of: grant.holder)
        if isAttribute(grant) { return "ALTER ROLE \(holder) WITH \(grant.privileges.map { "NO" + $0 }.joined(separator: " "))" }
        return privileges(of: grant, scope).map { "REVOKE \($0) FROM \(holder)" }
    }

    /// With the giver, so that it does the same whoever runs it: a REVOKE of a
    /// superuser without it is one in the name of the first superuser. It
    /// takes the privileges of the giver
    /// (https://www.postgresql.org/docs/current/sql-revoke.html).
    package func revokeStatement(for membership: RoleMembership) -> String? {
        let sql = "REVOKE \(quoteIdentifier(membership.role.name)) FROM \(quoteIdentifier(membership.member.name))"
        guard case .one(let giver) = membership.giver else { return membership.giver == nil ? sql : nil }
        return sql + " GRANTED BY \(quoteIdentifier(giver.name))"
    }

    package func revokeStatement(for later: LaterGrant) -> String? {
        let words = later.privileges.joined(separator: ", "), kind = later.isForSequences ? "SEQUENCES" : "TABLES"
        return "\(defaults(of: later.maker, in: later.schema.map { [$0] })) REVOKE \(words) ON \(kind) FROM \(text(of: later.holder))"
    }

    /// The start of a statement about what `maker` makes later.
    /// - Parameter schemas: nil for all, also those that are made later.
    func defaults(of maker: AccountName, in schemas: [String]?) -> String {
        let place = schemas.map { " IN SCHEMA " + $0.map(quoteIdentifier).joined(separator: ", ") } ?? ""
        return "ALTER DEFAULT PRIVILEGES FOR ROLE \(quoteIdentifier(maker.name))\(place)"
    }
}
