import BerryDriverKit
import Foundation

/// Accounts and privileges of MySQL and MariaDB. The grant tables of the
/// `mysql` database are read first, and only a reader who may select from
/// them gets an answer: `information_schema` lists the grants of others to
/// the same readers alone, and leaves them out for everyone else without an
/// error
/// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-schema-privileges-table.html).
extension MySQLDialect: AccountReading {
    public var accessRules: AccessRules { AccessRules(owningCovers: []) }

    /// ER_DBACCESS_DENIED_ERROR, ER_TABLEACCESS_DENIED_ERROR and
    /// ER_COLUMNACCESS_DENIED_ERROR
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
    private static let refusals: Set<Int32> = [1044, 1142, 1143]

    /// `sql` on the grant tables, its refusal named.
    private func grantTable(_ sql: String, _ server: any ActivityQuerying, reader: String?) async throws -> [AccountRow] {
        do {
            return try await rows(sql, server)
        } catch let DriverError.queryFailed(_, code?, _) where Self.refusals.contains(code) {
            throw AccessReadRefused(reader: reader, privilege: "SELECT ON mysql.*")
        }
    }

    public func accessScope(_ server: any ActivityQuerying, database: String?) async throws -> AccessScope {
        let row = try await rows("SELECT CURRENT_USER() AS reader, VERSION() AS version", server).first
        let reader = Self.account(row?.text("reader") ?? "")
        if row?.text("version")?.contains("MariaDB") == true {
            // Granted to PUBLIC, a privilege holds for every account
            // (https://mariadb.com/kb/en/grant/#to-public).
            return AccessScope(reader: reader, everyone: [Self.mariaDBPublic], product: .mariadb)
        }
        let variables = try await rows(
            "SHOW GLOBAL VARIABLES WHERE Variable_name IN ('partial_revokes', 'mandatory_roles')", server
        )
        func value(_ name: String) -> String { variables.first { $0.text("variable_name") == name }?.text("value") ?? "" }
        return AccessScope(
            reader: reader, everyone: Self.roles(value("mandatory_roles")),
            product: .mysql(matchesWildcards: value("partial_revokes").uppercased() != "ON")
        )
    }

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

    /// Of `account_locked`, `is_role` and `default_role` each server has only
    /// some. A name the inner query does not find is looked up in the outer
    /// one, where `missing` answers for the server without the column, so
    /// that one statement works on both. `/*! … */` would do as well, but no
    /// reader of the statement could then prove that it only reads.
    public func accounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo] {
        let sql = """
            SELECT u.User AS name, u.Host AS host, u.plugin AS plugin, (u.Super_priv = 'Y') AS superuser,
                   (SELECT account_locked FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host) AS locked,
                   (SELECT is_role FROM mysql.user i WHERE i.User = u.User AND i.Host = u.Host) AS is_role
            FROM mysql.user u CROSS JOIN (SELECT 'N' AS account_locked, 'N' AS is_role) missing
            ORDER BY u.User, u.Host
            """
        return try await grantTable(sql, server, reader: scope.reader.text).compactMap { row in
            guard let name = row.text("name") else { return nil }
            let isRole = row.flag("is_role")
            let account = Self.named(name, host: row.text("host") ?? "", scope)
            return AccountInfo(
                account, kind: isRole ? .role : Self.kind(ofPlugin: row.text("plugin") ?? ""),
                isAdministrator: row.flag("superuser"), canSignIn: !isRole && !row.flag("locked"),
                isSystem: ["mysql.sys", "mysql.session", "mysql.infoschema", "mariadb.sys"].contains(name)
            )
        }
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
    /// https://mariadb.com/kb/en/roles_overview/).
    public func memberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        if scope.product == .mariadb {
            let sql = """
                SELECT r.User AS name, r.Host AS host, r.Role AS role, '' AS role_host,
                       (r.Host = '' OR u.default_role = r.Role) AS active
                FROM mysql.roles_mapping r LEFT JOIN mysql.user u ON u.User = r.User AND u.Host = r.Host
                """
            return try await memberships(sql, server, scope: scope)
        }
        // MySQL 5.7 has no roles.
        let hasRoles = "SELECT COUNT(*) AS found FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'mysql' AND TABLE_NAME = 'role_edges'"
        guard try await rows(hasRoles, server).first?.flag("found") == true else {
            _ = try await grantTable("SELECT User FROM mysql.user LIMIT 1", server, reader: scope.reader.text)
            return []
        }
        let sql = """
            SELECT e.TO_USER AS name, e.TO_HOST AS host, e.FROM_USER AS role, e.FROM_HOST AS role_host,
                   (@@GLOBAL.activate_all_roles_on_login = 1 OR d.USER IS NOT NULL
                    OR EXISTS (SELECT 1 FROM mysql.role_edges o WHERE o.FROM_USER = e.TO_USER AND o.FROM_HOST = e.TO_HOST)) AS active
            FROM mysql.role_edges e
            LEFT JOIN mysql.default_roles d ON d.USER = e.TO_USER AND d.HOST = e.TO_HOST
                 AND d.DEFAULT_ROLE_USER = e.FROM_USER AND d.DEFAULT_ROLE_HOST = e.FROM_HOST
            """
        return try await memberships(sql, server, scope: scope)
    }

    private func memberships(_ sql: String, _ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        try await grantTable(sql, server, reader: scope.reader.text).compactMap { row in
            guard let name = row.text("name"), let role = row.text("role") else { return nil }
            return RoleMembership(
                Self.named(name, host: row.text("host") ?? "", scope), in: Self.named(role, host: row.text("role_host") ?? "", scope),
                isActive: row.flag("active")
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
            let object = AccessObject(.routine, database: row.text("db"), name: row.text("routine"), routineKind: row.text("kind"))
            return AccessGrant(holder, row.list("privileges").map { $0.uppercased() }, on: object)
        }
        let all = Self.collected(found, holders: holders) + routines
        return all + (try await restrictions(server, scope: scope))
    }

    public func grants(
        on table: TableRef, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let database = table.database ?? ""
        let accounts = try await self.accounts(server, scope: scope).map(\.name)
        let place = "TABLE_SCHEMA = \(stringLiteral(database)) AND TABLE_NAME = \(stringLiteral(table.name))"
        // Only what reaches rows: `ALL PRIVILEGES` alone is some seventy
        // rows for each administrator.
        let found = try await rows(
            Self.privileges(
                where: "PRIVILEGE_TYPE IN ('SELECT', 'INSERT', 'UPDATE', 'DELETE', 'DROP', 'ALTER')", tables: "AND \(place)",
                of: [.server, .database, .table, .column]
            ), server
        )
        return (Self.collected(found, holders: accounts) + (try await restrictions(server, scope: scope))).filter { grant in
            guard grant.object.level == .database, let pattern = grant.object.database else { return true }
            return Self.covers(pattern, database: database, scope: scope)
        }
    }

    /// Whether a grant on `pattern` holds in `database`: `%` and `_` are
    /// wildcards there, and `\` makes one an ordinary character
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-quoting).
    /// Compared here, since the server's `LIKE` reads the backslash by the
    /// `sql_mode`.
    static func covers(_ pattern: String, database: String, scope: AccessScope) -> Bool {
        if scope.product == .mysql(matchesWildcards: false) { return pattern == database }
        var reached: Set<Int> = [0]
        let name = Array(database.unicodeScalars)
        var isEscaped = false
        for scalar in pattern.unicodeScalars {
            if scalar == "\\", !isEscaped {
                isEscaped = true
                continue
            }
            if scalar == "%", !isEscaped {
                reached = Set((reached.min() ?? name.count + 1)..<(name.count + 1))
            } else {
                let isAny = scalar == "_" && !isEscaped
                reached = Set(reached.filter { $0 < name.count && (isAny || name[$0] == scalar) }.map { $0 + 1 })
            }
            if reached.isEmpty { return false }
            isEscaped = false
        }
        return reached.contains(name.count)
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
            guard let kind = object.routineKind, ["FUNCTION", "PROCEDURE"].contains(kind) else { return nil }
            place = "\(kind) \(database).\(quoteIdentifier(object.name ?? ""))"
        case .schema: return nil
        }
        return "GRANT \(words) ON \(place) TO \(holder)\(option)"
    }

    public func statement(for membership: RoleMembership) -> String? {
        "GRANT \(accountText(membership.role)) TO \(accountText(membership.member))"
    }

    /// A MariaDB role has no host, and one written for it names another
    /// account.
    func accountText(_ account: AccountName) -> String {
        if account.isEveryone, account.host?.isEmpty == true { return "PUBLIC" }
        return account.host?.isEmpty == true ? quoteIdentifier(account.name) : quotedUserAt(account.name, account.host)
    }
}
