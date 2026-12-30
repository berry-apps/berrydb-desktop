import BerryDriverKit

/// The grant tables hold the accounts and grants of all databases, so one
/// reading covers the whole server
/// (https://dev.mysql.com/doc/refman/8.4/en/grant-tables.html,
/// https://mariadb.com/kb/en/the-mysql-database-tables/).
extension MySQLDialect: AccessReviewing {
    /// The accounts come first. Without them nothing else is asked, because
    /// `information_schema` would list the reader's own grants alone, without
    /// an error.
    ///
    /// An account with an empty name lets anybody in and keeps that name. It
    /// is not marked as everyone: of its grants, only those on databases hold
    /// for other accounts too.
    public func readHeldAccess(_ server: any ActivityQuerying, scope: AccessScope) async throws -> HeldAccess {
        // What views and routines read with the rights of their definer.
        var gaps = [AccessGap(.otherKinds, .notRead)]
        let listed = try await gaps.answer(about: .accounts, needing: Self.grantTables, on: .mysql) {
            try await self.accounts(server, scope: scope)
        }
        guard let accounts = listed else {
            gaps += gaps.filter { $0.subject == .accounts }.flatMap { gap in
                [AccessGap.Subject.grants, .tables, .signIn].map { AccessGap($0, gap.cause) }
            }
            return HeldAccess(gaps: gaps)
        }
        // A reader can have single grant tables, all accounts among them. The
        // views then list its own grants alone, without an error.
        if let right = scope.missingPrivilege {
            gaps += [AccessGap.Subject.grants, .tables].map { AccessGap($0, .reason(.missingRight(right))) }
        }
        var byGrantee = Self.byGrantee(scope.everyone + accounts.map(\.name))
        var held = HeldAccess()

        let onDatabases = try await gaps.answer(about: .grants, needing: Self.grantTables, on: .mysql) {
            try await rows(Self.wideGrants, server)
        }
        // An empty name needs no account for a right on a database: it holds
        // for everybody (`acl_get` in
        // https://github.com/mysql/mysql-server/blob/8.4/sql/auth/sql_auth_cache.cc).
        let nameless = Set((onDatabases ?? []).compactMap { $0.text("grantee") }.filter { $0.hasPrefix("''@'") })
        byGrantee.merge(Self.byGrantee(nameless.map { AccountName("", host: String($0.dropFirst(4).dropLast())) })) { known, _ in known }
        let found = gaps.bounded(onDatabases ?? [], about: .grants)
        let wide = found.compactMap { Self.grant($0, of: byGrantee) }
        func isUnknown(_ row: AccountRow) -> Bool { row.text("grantee").map { byGrantee[AccountName($0)] == nil } ?? false }
        // 5.7 cuts the name of an account after 81 characters, and a user with
        // its host can have 97 (`user_privileges_fields_info` in
        // https://github.com/mysql/mysql-server/blob/5.7/sql/sql_show.cc).
        func isCut(_ row: AccountRow) -> Bool { isUnknown(row) && row.text("grantee")?.hasSuffix("'") == false }
        // The reader itself is among these. When nobody is known, the two
        // tables write names in two ways, as with PAD_CHAR_TO_FULL_LENGTH
        // (https://dev.mysql.com/doc/refman/8.0/en/sql-mode.html).
        let onServer = found.filter { $0.text("level") == "server" }
        let isNobodyKnown = !onServer.isEmpty && onServer.allSatisfy(isUnknown)
        if isNobodyKnown || found.contains(where: isCut) { gaps.add(AccessGap(.grants, .notRead)) }
        let taken = try await gaps.answer(about: .grants, needing: Self.grantTables, on: .mysql) {
            try await restrictionRows(server, scope: scope, limit: "\nORDER BY User, Host\n\(Self.limit)")
        }
        let restrictions = gaps.bounded(taken ?? [], about: .grants).map { Self.restrictions($0, scope) }
        if restrictions.contains(where: { $0 == nil }) { gaps.add(AccessGap(.grants, .notRead)) }
        held.grants = (AccessGrant.gathered(wide) + restrictions.flatMap { $0 ?? [] }).map { HeldGrant($0) }

        let isMariaDB = scope.product == .mariadb
        // Before 10.4 the roles and the passwords are in other columns.
        let hasGlobalPriv = try await gaps.answer(about: .signIn, needing: Self.grantTables, on: .mysql) {
            try await isMariaDB ? hasGrantTable("global_priv", since: (10, 4), server) : false
        }
        if isMariaDB, let hasGlobalPriv {
            let ofRoles = try await gaps.answer(about: .grants, needing: Self.grantTables, on: .mysql) {
                try await roleRows(server, scope: scope, hasGlobalPriv: hasGlobalPriv, limit: "\n\(Self.limit)")
            }
            let roles = gaps.bounded(ofRoles ?? [], about: .grants).map { Self.roleGrant($0, scope) }
            held.grants += roles.compactMap { $0.grant }.map { HeldGrant($0) }
            let denied = try await gaps.answer(about: .grants, needing: Self.grantTables, on: .mysql) {
                try await hasGlobalPriv ? grantTable("\(Self.denialRows)\n\(Self.limit)", server, reader: scope.reader.text) : []
            }
            let denials = gaps.bounded(denied ?? [], about: .grants).map { Self.denials($0, scope) }
            held.grants += denials.flatMap { $0.grants }.map { HeldGrant($0) }
            if roles.contains(where: { !$0.isWhole }) || denials.contains(where: { !$0.isWhole }) { gaps.add(AccessGap(.grants, .notRead)) }
        } else if isMariaDB {
            gaps += gaps.filter { $0.subject == .signIn }.map { AccessGap(.grants, $0.cause) }
        }

        let proxies = try await gaps.answer(about: .grants, needing: "SELECT ON mysql.proxies_priv", on: .mysql) {
            try await rows(Self.proxies, server)
        }
        held.grants += gaps.bounded(proxies ?? [], about: .grants).map { row in
            let name = row.text("proxied") ?? ""
            let holder = Self.named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
            // Without a name it is every account, whatever the host says.
            let proxied = name.isEmpty ? "" : AccountName(name, host: row.text("proxied_host")).text
            let object = AccessObject(.principal, name: proxied, classWord: "USER")
            return HeldGrant(AccessGrant(holder, ["PROXY"], on: object, isGrantable: row.flag("grantable")))
        }

        func counted(_ grant: AccessGrant, _ row: AccountRow) -> HeldGrant {
            guard grant.object.name == nil else { return HeldGrant(grant) }
            return HeldGrant(grant, count: row.text("objects").flatMap { Int($0) }, example: row.text("example"))
        }
        let onTables = try await gaps.answer(about: .tables, needing: Self.grantTables, on: .mysql) {
            try await rows(Self.countedGrants, server)
        }
        let countedRows = gaps.bounded(onTables ?? [], about: .tables)
        if isNobodyKnown || countedRows.contains(where: isCut) { gaps.add(AccessGap(.tables, .notRead)) }
        held.grants += countedRows.compactMap { row in
            Self.grant(row, of: byGrantee).map { counted($0, row) }
        }
        let onRoutines = try await gaps.answer(about: .tables, needing: "SELECT ON mysql.procs_priv", on: .mysql) {
            try await rows(Self.countedRoutines, server)
        }
        held.grants += gaps.bounded(onRoutines ?? [], about: .tables).map { counted(Self.routineGrant($0, scope), $0) }

        let settings = try await gaps.answer(about: .signIn, needing: "SHOW VARIABLES", on: .mysql) {
            try await rows("SHOW GLOBAL VARIABLES WHERE Variable_name IN ('version', 'default_password_lifetime')", server)
        }
        func setting(_ name: String) -> String? { settings?.first { $0.text("variable_name") == name }?.text("value") }
        held.version = setting("version")

        if isMariaDB, hasGlobalPriv == false {
            gaps.append(AccessGap(.signIn, .notRead))
        } else if hasGlobalPriv != nil {
            let signIn = try await gaps.answer(about: .signIn, needing: Self.grantTables, on: .mysql) {
                try await rows(isMariaDB ? Self.mariaDBSignIn : Self.signIn, server)
            }
            let kinds = Dictionary(accounts.filter(\.canSignIn).map { ($0.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
            let defaultDays = setting("default_password_lifetime").flatMap { Int($0) }
            held.signIn = gaps.bounded(signIn ?? [], about: .signIn).compactMap { row in
                // Nobody signs in as a role or a locked account.
                let account = Self.named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
                guard let kind = kinds[account] else { return nil }
                return SignInFacts(
                    account, hasEmptyPassword: row.text("is_empty") == nil ? nil : row.flag("is_empty"),
                    expiry: kind == .password ? Self.expiry(row, defaultDays: defaultDays) : nil
                )
            }
        }
        held.gaps = gaps
        return held
    }

    /// The server keeps no time for a password that is kept elsewhere
    /// (https://dev.mysql.com/doc/refman/8.4/en/password-management.html).
    /// MySQL has NULL for its default, and MariaDB -1 or no value
    /// (`get_password_lifetime` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc).
    private static func expiry(_ row: AccountRow, defaultDays: Int?) -> SignInFacts.Expiry {
        if row.flag("is_expired") { return .expired }
        guard let days = row.text("lifetime").flatMap({ Int($0) }), days >= 0 else { return .byServerDefault(days: defaultDays) }
        return days == 0 ? .never : .after(days: days)
    }

    // MARK: Statements

    private static let limit = "LIMIT \(HeldAccess.mostRows + 1)"

    /// On the whole server and on databases. The dynamic privileges of MySQL
    /// are among those of the server (`fill_schema_user_privileges` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/auth/sql_authorization.cc).
    ///
    /// An account without a privilege has a row as well, which would only
    /// count towards the limit.
    ///
    /// On databases, tables and columns MariaDB lists for a role what comes
    /// from the roles in it too (`update_role_db` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc), so a grant
    /// here is not always one that can be revoked from its holder.
    static let wideGrants = privileges(where: "NOT (PRIVILEGE_TYPE = 'USAGE' AND IS_GRANTABLE = 'NO')", tables: "", of: [.server, .database]) + "\nORDER BY grantee, level, db, privilege\n\(limit)"

    /// PROXY on an account lets the holder act as that one, where the server
    /// maps users so. It is in no table of `information_schema`. An empty name
    /// stands for every account, and the first `root` has that one
    /// (https://dev.mysql.com/doc/refman/8.4/en/proxy-users.html).
    static let proxies = """
        SELECT User AS name, Host AS host, Proxied_user AS proxied, Proxied_host AS proxied_host, With_grant AS grantable
        FROM mysql.proxies_priv
        ORDER BY User, Host, Proxied_user, Proxied_host
        \(limit)
        """

    /// The columns compare without regard to letter case, but `App` is another
    /// account than `app`, and `Shop` can be another database than `shop`. So
    /// the bytes make the groups.
    ///
    /// The tables of `mysql` are named one by one: UPDATE on `mysql.user`
    /// reaches every account, and on `mysql.time_zone` none.
    static let countedGrants = counted("table", in: "TABLE_PRIVILEGES") + "\nUNION ALL\n"
        + counted("column", in: "COLUMN_PRIVILEGES", column: "CASE WHEN TABLE_SCHEMA = 'mysql' THEN COLUMN_NAME END")
        + "\nORDER BY grantee, level, db, privilege\n\(limit)"

    private static func counted(_ level: String, in view: String, column: String? = nil) -> String {
        let table = "CASE WHEN TABLE_SCHEMA = 'mysql' THEN TABLE_NAME END"
        let named = [table, column].compactMap { $0 }.joined(separator: ", ")
        return """
            SELECT '\(level)' AS level, MIN(TABLE_SCHEMA) AS db, MIN(\(table)) AS name, MIN(\(column ?? "NULL")) AS col, MIN(GRANTEE) AS grantee,
                   PRIVILEGE_TYPE AS privilege, IS_GRANTABLE AS grantable, COUNT(*) AS objects, MIN(TABLE_NAME) AS example
            FROM information_schema.\(view)
            GROUP BY CAST(GRANTEE AS BINARY), CAST(TABLE_SCHEMA AS BINARY), \(named), PRIVILEGE_TYPE, IS_GRANTABLE
            """
    }

    static let countedRoutines = """
        SELECT User AS name, Host AS host, Db AS db, Routine_type AS kind, Proc_priv AS privileges,
               COUNT(*) AS objects, MIN(Routine_name) AS example
        FROM mysql.procs_priv
        GROUP BY User, Host, Db, Routine_type, Proc_priv
        ORDER BY User, Host, Db, Routine_type, Proc_priv
        \(limit)
        """

    /// Whether the password is empty, which the server finds out itself: what
    /// it keeps of the password stays there. NULL for a method whose empty
    /// password looks otherwise, or that asks another service.
    /// - Parameters:
    ///   - methods: those that keep an empty text for an empty password.
    ///   - unless: when an empty password is not enough, or not the only way.
    private static func isEmpty(_ methods: String, unless: String) -> String {
        """
        CASE WHEN \(unless) THEN NULL
                    WHEN u.plugin IN (\(methods)) THEN COALESCE(u.authentication_string, '') = ''
                    WHEN u.plugin IN ('auth_socket', 'unix_socket', 'mysql_no_login') THEN 0 END AS is_empty
        """
    }

    /// The three methods that keep the password in this table
    /// (https://dev.mysql.com/doc/refman/8.4/en/password-management.html).
    ///
    /// An account can need a second factor from 8.0.27 on, and then nobody
    /// gets in with an empty password alone
    /// (https://dev.mysql.com/doc/refman/8.4/en/multifactor-authentication.html).
    /// The key of the others is in `acl_table_user.cc` in
    /// https://github.com/mysql/mysql-server/tree/8.4/sql/auth. 5.7 does not
    /// have the column, and takes the one of `missing`.
    static let signIn = """
        SELECT u.User AS name, u.Host AS host,
               \(isEmpty("'mysql_native_password', 'caching_sha2_password', 'sha256_password'", unless: hasMoreFactors)),
               u.password_expired AS is_expired, u.password_lifetime AS lifetime
        FROM mysql.user u CROSS JOIN (SELECT CAST(NULL AS CHAR) AS User_attributes) missing
        ORDER BY u.User, u.Host
        \(limit)
        """

    private static let hasMoreFactors = """
        JSON_EXTRACT((SELECT User_attributes FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host), '$.multi_factor_authentication') IS NOT NULL
        """

    /// An account of MariaDB can have several methods, of which `mysql.user`
    /// shows one (https://mariadb.com/kb/en/mysqlglobal_priv-table/). No
    /// method stands for `mysql_native_password` (`get_auth1` in
    /// https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc).
    static let mariaDBSignIn = """
        SELECT u.User AS name, u.Host AS host,
               \(isEmpty("'', 'mysql_native_password'", unless: "JSON_EXISTS(p.Priv, '$.auth_or')")),
               u.password_expired AS is_expired, JSON_VALUE(p.Priv, '$.password_lifetime') AS lifetime
        FROM mysql.user u JOIN mysql.global_priv p ON p.User = u.User AND p.Host = u.Host
        ORDER BY u.User, u.Host
        \(limit)
        """
}
