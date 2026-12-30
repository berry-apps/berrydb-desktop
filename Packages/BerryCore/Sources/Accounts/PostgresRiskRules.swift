import BerryDriverKit

/// What a role of PostgreSQL can do beyond the tables.
struct PostgresRiskRules: RiskRules {
    /// As the server writes it, `170000` for 17.0. Zero when it is not known.
    let version: Int

    let kinds: Set<AccessRisk.Kind> = [
        .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone, .passesRowSecurity,
    ]

    func findings(_ facts: RiskFacts) -> [RiskFinding] {
        var found: [RiskFinding] = []
        for (role, kinds) in Self.roles where facts.joined.contains(role) { found += kinds.map { RiskFinding($0, membersOf: role) } }
        for held in facts.held.grants where held.grant.kind == .granted { found += findings(in: held.grant) }
        found += Self.openTables(facts.held.grants)
        found += facts.held.later.compactMap { Self.finding(in: $0, scope: facts.scope) }
        return found
    }

    /// The system users of Cloud SQL
    /// (https://cloud.google.com/sql/docs/postgres/users).
    func isProviders(_ account: AccountName) -> Bool { Self.ofCloudSQL.contains(account.name) }

    private static let ofCloudSQL: Set<String> = [
        "cloudsqladmin", "cloudsqlagent", "cloudsqlconnpooladmin", "cloudsqlimportexport", "cloudsqllogical", "cloudsqlobservability",
        "cloudsqlreplica",
    ]

    // MARK: Roles

    /// The first three act as the user that the server runs as, pass by every
    /// check in the database, and "could be used to gain superuser-level
    /// access" (https://www.postgresql.org/docs/current/predefined-roles.html).
    /// The last one reads every table, `pg_authid` with the hashes of all
    /// passwords as well (`pg_class_aclmask_ext` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/catalog/aclchk.c,
    /// observed on 18), so it leads as far as `hasPasswords` says. No grant
    /// tells any of this.
    private static let roles: [(role: AccountName, kinds: [AccessRisk.Kind])] = [
        (AccountName("pg_read_server_files"), [.canBecomeAdministrator, .reachesFiles]),
        (AccountName("pg_write_server_files"), [.canBecomeAdministrator, .reachesFiles]),
        (AccountName("pg_execute_server_program"), [.canBecomeAdministrator, .runsPrograms]),
        (AccountName("pg_read_all_data"), [.canBecomeAdministrator]),
    ]

    // MARK: Grants

    private func findings(in grant: AccessGrant) -> [RiskFinding] {
        switch grant.object.level {
        case .server where grant.object.classWord == nil: grant.privileges.flatMap { findings(for: $0, of: grant) }
        case .server: Self.settings(in: grant)
        case .routine: Self.functions(in: grant)
        case .database, .schema: Self.places(in: grant)
        case .table, .column: Self.tables(in: grant)
        case .principal: []
        }
    }

    /// Attributes are not inherited: a member has them after `SET ROLE`
    /// (https://www.postgresql.org/docs/current/role-membership.html).
    private func findings(for attribute: String, of grant: AccessGrant) -> [RiskFinding] {
        let kinds: [AccessRisk.Kind] = switch attribute {
        // Before version 16 it reached every role but the superusers, those
        // that open files as well: "regard roles that have the CREATEROLE
        // privilege as almost-superuser-roles"
        // (https://www.postgresql.org/docs/15/sql-createrole.html). Since then
        // it takes the ADMIN option on each role
        // (https://www.postgresql.org/docs/16/role-attributes.html).
        case "CREATEROLE": version < 160_000 ? [.canBecomeAdministrator, .changesAccounts] : [.changesAccounts]
        // A copy of the server has all of its files: "a very highly
        // privileged role"
        // (https://www.postgresql.org/docs/current/sql-createrole.html).
        case "REPLICATION": [.reachesFiles]
        // https://www.postgresql.org/docs/current/ddl-rowsecurity.html
        case "BYPASSRLS": [.passesRowSecurity]
        default: []
        }
        return kinds.map { RiskFinding(kind: $0, holder: grant.holder, privilege: attribute, isInherited: false) }
    }

    /// The server passes each of them to a shell
    /// (https://www.postgresql.org/docs/current/runtime-config-wal.html,
    /// https://www.postgresql.org/docs/current/runtime-config-connection.html).
    private static let commands: Set<String> = [
        "archive_command", "restore_command", "archive_cleanup_command", "recovery_end_command", "ssl_passphrase_command",
    ]

    /// The server loads the code that they name
    /// (https://www.postgresql.org/docs/current/runtime-config-client.html,
    /// https://www.postgresql.org/docs/current/runtime-config-wal.html).
    private static let libraries: Set<String> = [
        "archive_library", "dynamic_library_path", "jit_provider", "session_preload_libraries", "shared_preload_libraries",
    ]

    /// Only ALTER SYSTEM writes what holds for the whole server, from the
    /// next reload or start on
    /// (https://www.postgresql.org/docs/current/sql-altersystem.html).
    private static func settings(in grant: AccessGrant) -> [RiskFinding] {
        guard let name = grant.object.name, grant.privileges.contains("ALTER SYSTEM") else { return [] }
        // A command runs as the user of the server, as those of
        // `pg_execute_server_program` do.
        let kinds: [AccessRisk.Kind] = commands.contains(name) ? [.canBecomeAdministrator, .runsPrograms]
            : libraries.contains(name) ? [.runsPrograms] : []
        return kinds.map { RiskFinding($0, grant, "ALTER SYSTEM") }
    }

    /// They "bypass all in-database privilege checks"
    /// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-GENFILE).
    /// Those that write are of an extension
    /// (https://www.postgresql.org/docs/16/adminpack.html).
    private static let fileFunctions: Set<String> = [
        "pg_read_file", "pg_read_binary_file", "pg_ls_dir", "pg_stat_file", "pg_file_write", "pg_file_rename", "pg_file_unlink",
    ]

    private static func functions(in grant: AccessGrant) -> [RiskFinding] {
        guard let name = grant.object.name, grant.privileges.contains("EXECUTE") else { return [] }
        let kinds: [AccessRisk.Kind] = switch (grant.object.schema, name) {
        // Who may run them "could easily parlay them into becoming superuser"
        // (https://www.postgresql.org/docs/current/lo-funcs.html).
        case ("pg_catalog", "lo_import"), ("pg_catalog", "lo_export"): [.canBecomeAdministrator, .reachesFiles]
        case ("pg_catalog", _) where fileFunctions.contains(name): [.reachesFiles]
        // It signs in as the user of the server, and "subsequent escalation
        // of privileges can occur"
        // (https://www.postgresql.org/docs/current/contrib-dblink-connect-u.html).
        case (_, "dblink_connect_u"): [.canBecomeAdministrator]
        default: []
        }
        return kinds.map { RiskFinding($0, grant, "EXECUTE") }
    }

    /// PUBLIC has CONNECT and TEMPORARY on each database by default
    /// (https://www.postgresql.org/docs/current/ddl-priv.html). CREATE on the
    /// schema `public` came with it before version 15, and an upgrade keeps
    /// it. It counts all the same, since what one role makes there others run
    /// by accident
    /// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-PATTERNS).
    private static func places(in grant: AccessGrant) -> [RiskFinding] {
        grant.holder.isEveryone && grant.privileges.contains("CREATE") ? [RiskFinding(.openToEveryone, grant, "CREATE", reach: grant.object.place)] : []
    }

    private static func tables(in grant: AccessGrant) -> [RiskFinding] {
        guard grant.object.schema == "pg_catalog", grant.privileges.contains("SELECT"), hasPasswords(grant.object) else { return [] }
        let open: [AccessRisk.Kind] = grant.holder.isEveryone ? [.openToEveryone] : []
        return ([.canBecomeAdministrator] + open).map { RiskFinding($0, grant, "SELECT") }
    }

    /// Those of applications that everybody may write to.
    private static func openTables(_ grants: [HeldGrant]) -> [RiskFinding] {
        grants.compactMap { given -> HeldGrant? in
            let object = given.grant.object
            guard given.grant.kind == .granted, given.grant.holder.isEveryone, object.level == .table || object.level == .column,
                  object.schema != "pg_catalog", let words = written(given.grant.privileges) else { return nil }
            var held = given
            held.grant.privileges = words
            return held
        }.addingCounts().map { RiskFinding(.openToEveryone, $0, reach: $0.grant.object.place) }
    }

    /// These have the hashes of all passwords, and nothing protects an account
    /// that signs in by `md5` once its hash is known
    /// (https://www.postgresql.org/docs/current/catalog-pg-authid.html,
    /// https://www.postgresql.org/docs/current/view-pg-shadow.html,
    /// https://www.postgresql.org/docs/current/auth-password.html).
    ///
    /// A right to change a table of the system does nothing: the server takes
    /// it away from everybody but a superuser (`pg_class_aclmask_ext` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/catalog/aclchk.c).
    private static func hasPasswords(_ object: AccessObject) -> Bool {
        switch object.name {
        case "pg_authid": object.column == nil || object.column == "rolpassword"
        case "pg_shadow": object.column == nil || object.column == "passwd"
        default: false
        }
    }

    /// Those of `privileges` that change rows. Nil when there is none.
    private static func written(_ privileges: [String]) -> [String]? {
        let words = privileges.filter { !AccessVerb.verbs(of: $0).subtracting([.read]).isEmpty }
        return words.isEmpty ? nil : words
    }

    /// Tables that are made later will be open. The object is where they are.
    private static func finding(in later: LaterGrant, scope: AccessScope) -> RiskFinding? {
        guard later.holder.isEveryone, !later.isForSequences, let words = written(later.privileges) else { return nil }
        let place = AccessObject(later.schema == nil ? .database : .schema, database: scope.database, schema: later.schema)
        return RiskFinding(
            kind: .openToEveryone, holder: later.holder, privilege: words.joined(separator: ", "), object: place, reach: place.place
        )
    }
}
