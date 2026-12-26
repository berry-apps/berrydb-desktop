import BerryDriverKit
import Foundation

/// Accounts and privileges of MySQL and MariaDB. The grant tables of the
/// `mysql` database are read first, and only a reader who may select from
/// them gets an answer: `information_schema` lists the grants of others to
/// the same readers alone, and leaves them out for everyone else without an
/// error
/// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-schema-privileges-table.html).
extension MySQLDialect: AccountReading {
    /// `TRUNCATE` asks for DROP
    /// (https://dev.mysql.com/doc/refman/8.4/en/truncate-table.html).
    public var accessRules: AccessRules {
        AccessRules(owningCovers: [], denials: .ownServerGrant, emptiesTables: ["DROP"])
    }

    /// ER_DBACCESS_DENIED_ERROR, ER_TABLEACCESS_DENIED_ERROR and
    /// ER_COLUMNACCESS_DENIED_ERROR
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
    private static let refusals: Set<Int32> = [1044, 1142, 1143]

    /// `sql` on the grant tables, its refusal named.
    func grantTable(_ sql: String, _ server: any ActivityQuerying, reader: String?) async throws -> [AccountRow] {
        do {
            return try await rows(sql, server)
        } catch let DriverError.queryFailed(_, code?, _) where Self.refusals.contains(code) {
            throw AccessReadRefused(reader: reader, privilege: Self.grantTables)
        }
    }

    /// A reader who may select from single grant tables but not from the
    /// whole `mysql` database sees one grantee in `information_schema`:
    /// itself. Every server has accounts of its own besides.
    ///
    /// Mandatory roles take effect like any other role, not by themselves
    /// (https://dev.mysql.com/doc/refman/8.4/en/roles.html#mandatory-roles).
    public func accessScope(_ server: any ActivityQuerying, database: String?) async throws -> AccessScope {
        let sql = """
            SELECT CURRENT_USER() AS reader, VERSION() AS version,
                   (SELECT COUNT(DISTINCT GRANTEE) FROM information_schema.USER_PRIVILEGES) AS grantees
            """
        let row = try await rows(sql, server).first
        let reader = Self.account(row?.text("reader") ?? "")
        let missing = row?.text("grantees") == "1" ? Self.grantTables : nil
        if row?.text("version")?.contains("MariaDB") == true {
            // Granted to PUBLIC, a privilege holds for every account
            // (https://mariadb.com/kb/en/grant/#to-public).
            return AccessScope(reader: reader, missingPrivilege: missing, everyone: [Self.mariaDBPublic], product: .mariadb)
        }
        let variables = try await rows(
            "SHOW GLOBAL VARIABLES WHERE Variable_name IN ('partial_revokes', 'mandatory_roles', 'activate_all_roles_on_login')", server
        )
        func value(_ name: String) -> String { variables.first { $0.text("variable_name") == name }?.text("value") ?? "" }
        return AccessScope(
            reader: reader, missingPrivilege: missing, everyone: Self.roles(value("mandatory_roles")),
            everyoneIsActive: value("activate_all_roles_on_login").uppercased() == "ON",
            product: .mysql(matchesWildcards: value("partial_revokes").uppercased() != "ON")
        )
    }

    /// The privilege that shows a reader the grants of every account.
    private static let grantTables = "SELECT ON mysql.*"

    private static let mariaDBPublic = AccountName("PUBLIC", host: "", isEveryone: true)

    /// One name for one account: a role that everybody has is the same in the
    /// list, in the memberships and in the grants.
    private static func named(_ name: String, host: String, _ scope: AccessScope) -> AccountName {
        var account = AccountName(name, host: host, isEveryone: true)
        account.isEveryone = scope.everyone.contains(account)
        return account
    }

    /// `name@host`, split at the last `@`: a user name can hold one, a host
    /// cannot. `CURRENT_USER()` writes it without quotes.
    static func account(_ text: String) -> AccountName {
        guard let at = text.lastIndex(of: "@") else { return AccountName(text, host: "%") }
        return AccountName(String(text[..<at]), host: String(text[text.index(after: at)...]))
    }

    /// The accounts of `mandatory_roles`, which the server gives to everyone:
    /// `` 'role1'@'%',`role2`,role3@localhost ``
    /// (https://dev.mysql.com/doc/refman/8.4/en/server-system-variables.html#sysvar_mandatory_roles).
    static func roles(_ list: String) -> [AccountName] {
        list.split(separator: ",").compactMap { part in
            var role = account(part.trimmingCharacters(in: .whitespaces))
            func bare(_ text: String) -> String { text.trimmingCharacters(in: CharacterSet(charactersIn: "'`\" ")) }
            role = AccountName(bare(role.name), host: bare(role.host ?? "%"), isEveryone: true)
            return role.name.isEmpty ? nil : role
        }
    }

    /// Of `account_locked` and `is_role` each server has only some. A name
    /// the inner query does not find is looked up in the outer one, where
    /// `missing` answers for the server without the column, so that one
    /// statement works on both. `/*! … */` would do as well, but no reader of
    /// the statement could then prove that it only reads.
    ///
    /// SUPER is for the server's settings, replication and connections, and
    /// gives no right to data
    /// (https://dev.mysql.com/doc/refman/8.4/en/privileges-provided.html#priv_super),
    /// so an administrator is one who holds the rights to data and to
    /// accounts as well.
    public func accounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo] {
        let sql = """
            SELECT u.User AS name, u.Host AS host, u.plugin AS plugin,
                   (u.Super_priv = 'Y' AND u.Create_user_priv = 'Y' AND u.Select_priv = 'Y' AND u.Insert_priv = 'Y'
                    AND u.Update_priv = 'Y' AND u.Delete_priv = 'Y') AS superuser,
                   (SELECT account_locked FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host) AS locked,
                   (SELECT is_role FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host) AS is_role
            FROM mysql.user u CROSS JOIN (SELECT 'N' AS account_locked, 'N' AS is_role) missing
            ORDER BY u.User, u.Host
            """
        let found = try await grantTable(sql, server, reader: scope.reader.text)
        let locked = try await self.locked(server, scope: scope)
        let granted = try await self.grantedAccounts(server, scope: scope)
        return found.compactMap { row in
            guard let name = row.text("name") else { return nil }
            let account = Self.named(name, host: row.text("host") ?? "", scope)
            let isLocked = row.flag("locked") || locked.contains(account)
            let isRole = row.flag("is_role") || (isLocked && granted.contains(account))
            let isSystem = ["mysql.sys", "mysql.session", "mysql.infoschema", "mariadb.sys"].contains(name)
            return AccountInfo(
                account, kind: isRole ? .role : Self.kind(ofPlugin: row.text("plugin") ?? ""),
                isAdministrator: row.flag("superuser"), canSignIn: !isRole && !isLocked, isSystem: isSystem,
                isPermanent: isSystem || account == Self.mariaDBPublic
            )
        }
    }

    /// MariaDB keeps the lock in the JSON of `mysql.global_priv`, which is
    /// new in 10.4 like the lock itself
    /// (https://mariadb.com/kb/en/mysqlglobal_priv-table/).
    private func locked(_ server: any ActivityQuerying, scope: AccessScope) async throws -> Set<AccountName> {
        guard scope.product == .mariadb, try await hasGrantTable("global_priv", server) else { return [] }
        let sql = """
            SELECT User AS name, Host AS host FROM mysql.global_priv
            WHERE JSON_VALUE(Priv, '$.account_locked') = 1
            """
        return try await names(sql, server, scope: scope)
    }

    /// The accounts of MySQL that were granted to others. The server has no
    /// other sign of a role: `CREATE ROLE` makes a locked account
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-role.html).
    private func grantedAccounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> Set<AccountName> {
        guard scope.product != .mariadb, try await hasGrantTable("role_edges", server) else { return [] }
        let sql = "SELECT DISTINCT FROM_USER AS name, FROM_HOST AS host FROM mysql.role_edges"
        return try await names(sql, server, scope: scope)
    }

    private func names(_ sql: String, _ server: any ActivityQuerying, scope: AccessScope) async throws -> Set<AccountName> {
        let found = try await grantTable(sql, server, reader: scope.reader.text)
        return Set(found.map { Self.named($0.text("name") ?? "", host: $0.text("host") ?? "", scope) })
    }

    private func hasGrantTable(_ name: String, _ server: any ActivityQuerying) async throws -> Bool {
        let sql = "SELECT COUNT(*) AS found FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = \(stringLiteral(name))"
        return try await rows(sql, server).first?.flag("found") == true
    }

    /// The plugins that check a password kept in the grant tables. `ALTER
    /// USER … IDENTIFIED BY` would switch an account of any other to one of
    /// these (https://dev.mysql.com/doc/refman/8.4/en/authentication-plugins.html,
    /// https://mariadb.com/kb/en/authentication-plugins/).
    private static func kind(ofPlugin plugin: String) -> AccountInfo.Kind {
        let keepsPassword = ["", "mysql_native_password", "caching_sha2_password", "sha256_password", "ed25519", "parsec"]
        return keepsPassword.contains(plugin) ? .password : .external(plugin)
    }

    /// A role given to an account counts once it is the account's default
    /// role, or when the server activates every role. A role inside a role
    /// always counts with it
    /// (https://dev.mysql.com/doc/refman/8.4/en/roles.html#roles-checking,
    /// https://mariadb.com/kb/en/roles_overview/). A mandatory role has no
    /// row of its own, except where it is somebody's default role.
    public func memberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        if scope.product == .mariadb {
            let sql = """
                SELECT r.User AS name, r.Host AS host, r.Role AS role, '' AS role_host,
                       (r.Host = '' OR u.default_role = r.Role) AS active, r.Admin_option AS grantable,
                       (u.default_role = r.Role) AS is_default
                FROM mysql.roles_mapping r LEFT JOIN mysql.user u ON u.User = r.User AND u.Host = r.Host
                """
            return try await memberships(sql, server, scope: scope)
        }
        // MySQL 5.7 has no roles.
        guard try await hasGrantTable("role_edges", server) else {
            _ = try await grantTable("SELECT User FROM mysql.user LIMIT 1", server, reader: scope.reader.text)
            return []
        }
        let sql = """
            SELECT e.TO_USER AS name, e.TO_HOST AS host, e.FROM_USER AS role, e.FROM_HOST AS role_host,
                   (@@GLOBAL.activate_all_roles_on_login = 1 OR d.USER IS NOT NULL
                    OR EXISTS (SELECT 1 FROM mysql.role_edges o WHERE o.FROM_USER = e.TO_USER AND o.FROM_HOST = e.TO_HOST)) AS active,
                   e.WITH_ADMIN_OPTION AS grantable, d.USER IS NOT NULL AS is_default
            FROM mysql.role_edges e
            LEFT JOIN mysql.default_roles d ON d.USER = e.TO_USER AND d.HOST = e.TO_HOST
                 AND d.DEFAULT_ROLE_USER = e.FROM_USER AND d.DEFAULT_ROLE_HOST = e.FROM_HOST
            UNION ALL
            SELECT d.USER, d.HOST, d.DEFAULT_ROLE_USER, d.DEFAULT_ROLE_HOST, 1, 'N', 1
            FROM mysql.default_roles d LEFT JOIN mysql.role_edges e ON e.TO_USER = d.USER AND e.TO_HOST = d.HOST
                 AND e.FROM_USER = d.DEFAULT_ROLE_USER AND e.FROM_HOST = d.DEFAULT_ROLE_HOST
            WHERE e.TO_USER IS NULL
            """
        return try await memberships(sql, server, scope: scope)
    }

    private func memberships(_ sql: String, _ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        try await grantTable(sql, server, reader: scope.reader.text).compactMap { row in
            guard let name = row.text("name"), let role = row.text("role") else { return nil }
            return RoleMembership(
                Self.named(name, host: row.text("host") ?? "", scope), in: Self.named(role, host: row.text("role_host") ?? "", scope),
                isActive: row.flag("active"), isGrantable: row.flag("grantable"), isDefault: row.flag("is_default")
            )
        }
    }

    public func grants(
        to holders: [AccountName], _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let grantees = Set(holders.flatMap(Self.grantees)).map(stringLiteral).joined(separator: ", ")
        let accounts = holders.map { "(\(stringLiteral($0.name)), \(stringLiteral($0.host ?? "")))" }.joined(separator: ", ")
        guard !holders.isEmpty else { return [] }
        let found = try await rows(
            Self.privileges(where: "GRANTEE IN (\(grantees))", tables: "", of: AccessObject.Level.allCases), server
        )
        let routines = try await grantTable(
            """
            SELECT User AS name, Host AS host, Db AS db, Routine_name AS routine, Routine_type AS kind, Proc_priv AS privileges
            FROM mysql.procs_priv WHERE (User, Host) IN (\(accounts))
            """, server, reader: scope.reader.text
        ).compactMap { row -> AccessGrant? in
            let holder = Self.named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
            let object = AccessObject(.routine, database: row.text("db"), name: row.text("routine"), classWord: row.text("kind"))
            return AccessGrant(holder, row.list("privileges").map { $0.uppercased() }, on: object)
        }
        let all = Self.collected(found, holders: holders) + routines
        return all + (try await restrictions(server, scope: scope))
    }

    /// The server compares the names of its catalog without regard to letter
    /// case, also where `Orders` and `orders` are two tables, which is so
    /// when `lower_case_table_names` is 0
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    public func grants(
        on table: TableRef, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let database = table.database ?? ""
        let hasCase = try await rows("SELECT @@lower_case_table_names AS mode", server).first?.text("mode") == "0"
        let accounts = try await self.accounts(server, scope: scope).map(\.name)
        let place = "TABLE_SCHEMA = \(stringLiteral(database)) AND TABLE_NAME = \(stringLiteral(table.name))"
        // Only what reaches rows: `ALL PRIVILEGES` alone is some seventy
        // rows for each administrator.
        let found = try await rows(
            Self.privileges(
                where: "PRIVILEGE_TYPE IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE', 'DROP')", tables: "AND \(place)",
                of: [.server, .database, .table, .column]
            ), server
        )
        let grants = Self.collected(found, holders: accounts) + (try await restrictions(server, scope: scope))
        return grants.compactMap { found -> AccessGrant? in
            var grant = found
            switch grant.object.level {
            case .database:
                let pattern = grant.object.database ?? ""
                if scope.covers(pattern, database: database) { return grant }
                guard !hasCase, scope.covers(pattern.lowercased(), database: database.lowercased()) else { return nil }
                grant.object.database = database
            case .table, .column:
                if hasCase, grant.object.database != database || grant.object.name != table.name { return nil }
                grant.object.database = database
                grant.object.name = table.name
            case .server, .schema, .routine, .principal: break
            }
            return grant
        }
    }

    /// The text `GRANTEE` holds for an account: quoted, and nothing in it
    /// escaped. MariaDB writes a role without a host
    /// (https://mariadb.com/kb/en/information-schema-user_privileges-table/).
    private static func grantees(_ account: AccountName) -> [String] {
        guard account.host?.isEmpty != false else { return ["'\(account.name)'@'\(account.host ?? "")'"] }
        return ["'\(account.name)'@''", "'\(account.name)'", account.name]
    }

    /// One row per privilege. Joined into one value, the many of an
    /// administrator would be cut at `group_concat_max_len`.
    private static func privileges(where condition: String, tables: String, of levels: [AccessObject.Level]) -> String {
        let parts: [(AccessObject.Level, String)] = [
            (.server, "SELECT 'server' AS level, NULL AS db, NULL AS name, NULL AS col, GRANTEE AS grantee, PRIVILEGE_TYPE AS privilege, IS_GRANTABLE AS grantable FROM information_schema.USER_PRIVILEGES WHERE \(condition)"),
            (.database, "SELECT 'database', TABLE_SCHEMA, NULL, NULL, GRANTEE, PRIVILEGE_TYPE, IS_GRANTABLE FROM information_schema.SCHEMA_PRIVILEGES WHERE \(condition)"),
            (.table, "SELECT 'table', TABLE_SCHEMA, TABLE_NAME, NULL, GRANTEE, PRIVILEGE_TYPE, IS_GRANTABLE FROM information_schema.TABLE_PRIVILEGES WHERE \(condition) \(tables)"),
            (.column, "SELECT 'column', TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, GRANTEE, PRIVILEGE_TYPE, IS_GRANTABLE FROM information_schema.COLUMN_PRIVILEGES WHERE \(condition) \(tables)"),
        ]
        return parts.filter { levels.contains($0.0) }.map(\.1).joined(separator: "\nUNION ALL\n")
    }

    /// Finds each grantee among `holders` by its exact text: the server
    /// compares the column without regard to letter case, and `App` is
    /// another account than `app`.
    private static func collected(_ rows: [AccountRow], holders: [AccountName]) -> [AccessGrant] {
        var accounts: [AccountName: AccountName] = [:]
        for holder in holders {
            for text in grantees(holder) { accounts[AccountName(text)] = holder }
        }
        return AccessGrant.gathered(rows.compactMap { row in
            // USAGE stands for no privilege at all.
            guard let holder = accounts[AccountName(row.text("grantee") ?? "")], let privilege = row.text("privilege"),
                  privilege != "USAGE" else { return nil }
            let level: AccessObject.Level = switch row.text("level") {
            case "server": .server
            case "database": .database
            case "table": .table
            default: .column
            }
            let object = AccessObject(level, database: row.text("db"), name: row.text("name"), column: row.text("col"))
            return AccessGrant(holder, [privilege], on: object, isGrantable: row.flag("grantable"))
        })
    }

    /// What `partial_revokes` takes from a privilege on the whole server for
    /// single databases, kept as JSON
    /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
    private func restrictions(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccessGrant] {
        guard scope.product == .mysql(matchesWildcards: false) else { return [] }
        let sql = """
            SELECT User AS name, Host AS host, CAST(JSON_EXTRACT(User_attributes, '$.Restrictions') AS CHAR) AS restrictions
            FROM mysql.user WHERE JSON_EXTRACT(User_attributes, '$.Restrictions') IS NOT NULL
            """
        return try await grantTable(sql, server, reader: scope.reader.text).flatMap { row in
            Self.restrictions(
                row.text("restrictions") ?? "", of: Self.named(row.text("name") ?? "", host: row.text("host") ?? "", scope)
            )
        }
    }

    private struct Restriction: Decodable {
        let Database: String
        let Privileges: [String]
    }

    static func restrictions(_ json: String, of holder: AccountName) -> [AccessGrant] {
        let found = (try? JSONDecoder().decode([Restriction].self, from: Data(json.utf8))) ?? []
        return found.map {
            AccessGrant(holder, $0.Privileges, on: AccessObject(.database, database: $0.Database), kind: .denied)
        }
    }

    // MARK: Statements

    public func statement(for grant: AccessGrant, scope: AccessScope) -> String? {
        guard !grant.privileges.isEmpty, grant.kind != .owned else { return nil }
        let object = grant.object
        let database = quoteIdentifier(object.database ?? "")
        let holder = accountText(grant.holder)
        if grant.kind == .denied {
            return "REVOKE \(grant.privileges.joined(separator: ", ")) ON \(database).* FROM \(holder)"
        }
        let words = grant.privileges.joined(separator: ", ")
        let option = grant.isGrantable ? " WITH GRANT OPTION" : ""
        let place: String
        switch object.level {
        case .server: place = "*.*"
        case .database: place = "\(database).*"
        case .table: place = "\(database).\(quoteIdentifier(object.name ?? ""))"
        case .column:
            let column = quoteIdentifier(object.column ?? "")
            let perColumn = grant.privileges.map { "\($0) (\(column))" }.joined(separator: ", ")
            return "GRANT \(perColumn) ON \(database).\(quoteIdentifier(object.name ?? "")) TO \(holder)\(option)"
        case .routine:
            guard let kind = object.classWord, ["FUNCTION", "PROCEDURE"].contains(kind) else { return nil }
            place = "\(kind) \(database).\(quoteIdentifier(object.name ?? ""))"
        case .schema, .principal: return nil
        }
        return "GRANT \(words) ON \(place) TO \(holder)\(option)"
    }

    /// `SET DEFAULT ROLE` replaces the default roles an account has, so all
    /// are in one statement. MariaDB has one at most
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-default-role.html,
    /// https://mariadb.com/kb/en/set-default-role/).
    public func statements(for memberships: [RoleMembership]) -> [String] {
        guard let member = memberships.first?.member else { return [] }
        var statements = memberships.map { membership in
            let option = membership.isGrantable ? " WITH ADMIN OPTION" : ""
            return "GRANT \(accountText(membership.role)) TO \(accountText(member))\(option)"
        }
        let defaults = memberships.filter(\.isDefault).map(\.role)
        if !defaults.isEmpty {
            // A role of MariaDB has no host.
            let word = defaults.contains { $0.host?.isEmpty == true } ? "FOR" : "TO"
            statements.append("SET DEFAULT ROLE \(defaults.map(accountText).joined(separator: ", ")) \(word) \(accountText(member))")
        }
        return statements
    }

    /// `DROP USER` on a MariaDB role would name the account of the same name
    /// at the host `%`.
    public func dropStatement(for account: AccountInfo) -> String? {
        guard !account.isPermanent else { return nil }
        if account.kind == .role, account.name.host?.isEmpty == true { return "DROP ROLE \(quoteIdentifier(account.name.name))" }
        return "DROP USER \(exactText(account.name))"
    }

    /// An account that is no role. An empty host is one of its own beside
    /// `%`, which `quotedUserAt` would write for it.
    func exactText(_ account: AccountName) -> String {
        account.host?.isEmpty == true ? "\(quoteIdentifier(account.name))@''" : quotedUserAt(account.name, account.host)
    }

    /// A MariaDB role has no host, and one written for it names another
    /// account.
    func accountText(_ account: AccountName) -> String {
        if account.isEveryone, account.host?.isEmpty == true { return "PUBLIC" }
        return account.host?.isEmpty == true ? quoteIdentifier(account.name) : quotedUserAt(account.name, account.host)
    }
}
