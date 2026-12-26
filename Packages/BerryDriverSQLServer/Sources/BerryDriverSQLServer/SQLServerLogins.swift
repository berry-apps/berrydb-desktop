import BerryDriverKit

extension SQLServerDialect: LoginMapping {
    /// A login of Azure SQL Database is made in `master` alone, and a
    /// connection there cannot change to another database. Microsoft advises
    /// users with a password of their own instead
    /// (https://learn.microsoft.com/en-us/azure/azure-sql/database/logins-create-manage).
    public func makesUsersWithoutLogin(_ scope: AccessScope) -> Bool { scope.product == .azureSQLDatabase }

    /// `sys.databases` lists every database to whoever holds VIEW ANY
    /// DATABASE, which `public` does unless it was revoked. `HAS_DBACCESS`
    /// says whether the reader can open one
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/has-dbaccess-transact-sql).
    /// The first four are the server's own.
    public func databases(
        of login: AccountName?, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [LoginDatabase] {
        if makesUsersWithoutLogin(scope) { return scope.database.map { [LoginDatabase($0)] } ?? [] }
        let owned = login.map { "CASE WHEN d.owner_sid = \(identifier(of: $0)) THEN 1 ELSE 0 END" } ?? "0"
        let sql = """
            SELECT d.name, d.state AS state, d.state_desc AS state_name, HAS_DBACCESS(d.name) AS opens, \(owned) AS owned,
                   CASE WHEN d.database_id <= 4 THEN 1 ELSE 0 END AS is_system
            FROM sys.databases d ORDER BY d.name
            """
        return try await rows(sql, server).compactMap { row in
            guard let name = row.text("name") else { return nil }
            var obstacle: LoginDatabase.Obstacle?
            if row.text("state") != "0" {
                obstacle = .notOnline(row.text("state_name") ?? "")
            } else if !row.flag("opens") {
                obstacle = .closed
            }
            return LoginDatabase(name, isOwned: row.flag("owned"), isSystem: row.flag("is_system"), obstacle: obstacle)
        }
    }

    /// The security identifier, by which a user belongs to its login. The
    /// names of the two can differ.
    private func identifier(of login: AccountName) -> String {
        "(SELECT p.sid FROM sys.server_principals p WHERE p.name = \(stringLiteral(login.name)))"
    }

    /// The server leaves out users that the reader may not see, so the
    /// permission for it is asked for as well
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration).
    public func content(
        of database: String, for login: AccountName?, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> LoginDatabaseContent {
        let sys = makesUsersWithoutLogin(scope) ? "sys" : "\(quoteIdentifier(database)).sys"
        let place = "QUOTENAME(\(stringLiteral(database))), 'DATABASE'"
        var sql = """
            SELECT 'role' AS kind, d.name, NULL AS role, d.is_fixed_role AS flag
            FROM \(sys).database_principals d WHERE d.type = 'R' AND d.name <> 'public'
            UNION ALL
            SELECT 'sees', '', NULL, CASE WHEN 1 IN (HAS_PERMS_BY_NAME(\(place), 'VIEW DEFINITION'),
                                                     HAS_PERMS_BY_NAME(\(place), 'VIEW SECURITY DEFINITION')) THEN 1 ELSE 0 END
            """
        if let login {
            sql += """

                UNION ALL
                SELECT 'user', u.name, r.name, CASE WHEN u.principal_id = 1 THEN 1 ELSE 0 END
                FROM \(sys).database_principals u LEFT JOIN \(sys).database_role_members m ON m.member_principal_id = u.principal_id
                LEFT JOIN \(sys).database_principals r ON r.principal_id = m.role_principal_id
                WHERE u.sid = \(identifier(of: login)) AND u.type IN (\(Self.accountTypes))
                """
        }
        var content = LoginDatabaseContent()
        for row in try await rows(sql + "\nORDER BY kind, flag DESC, name, role", server) {
            guard let name = row.text("name") else { continue }
            switch row.text("kind") {
            case "role": content.roles.append(name)
            case "sees": content.missingPrivilege = row.flag("flag") ? nil : "VIEW DEFINITION"
            default:
                // The first principal of a database is `dbo`, its owner.
                var user = content.user ?? DatabaseUser(database: database, name: name, isOwner: row.flag("flag"))
                if let role = row.text("role") { user.roles.append(role) }
                content.user = user
            }
        }
        return content
    }

    // MARK: Statements

    /// Runs `sql` in `database` and leaves the session in its own: the
    /// procedure works in the database its name is written with
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql).
    private func run(_ sql: String, in database: String) -> String {
        "EXEC \(quoteIdentifier(database)).sys.sp_executesql N\(SQLQuoting.quoted(sql, open: "'", close: "'"))"
    }

    public func statements(opening database: String, for login: AccountName, user: DatabaseUser?, roles: Set<String>) -> [String] {
        let name = quoteIdentifier(user?.name ?? login.name), held = Set(user?.roles ?? [])
        var found: [String] = []
        if user == nil { found.append(createUser(AccountName(login.name, database: database), for: login).sql) }
        found += roles.subtracting(held).sorted().map { "ALTER ROLE \(quoteIdentifier($0)) ADD MEMBER \(name)" }
        found += held.subtracting(roles).sorted().map { "ALTER ROLE \(quoteIdentifier($0)) DROP MEMBER \(name)" }
        return found.map { run($0, in: database) }
    }

    public func dropStatement(for user: DatabaseUser) -> String {
        run("DROP USER \(quoteIdentifier(user.name))", in: user.database)
    }

    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-user-transact-sql
    public func reconnectStatement(for user: AccountName, to login: AccountName) -> String? {
        user.database.map { run("ALTER USER \(quoteIdentifier(user.name)) WITH LOGIN = \(quoteIdentifier(login.name))", in: $0) }
    }

    public func statements(creatingUser name: String, password: String, roles: Set<String>) -> [String] {
        ["CREATE USER \(quoteIdentifier(name)) WITH PASSWORD = \(plainQuotedString(password))"]
            + roles.sorted().map { "ALTER ROLE \(quoteIdentifier($0)) ADD MEMBER \(quoteIdentifier(name))" }
    }
}
