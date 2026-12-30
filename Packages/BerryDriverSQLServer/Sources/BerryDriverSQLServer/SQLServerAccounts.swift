import BerryDriverKit

/// Logins of the server, and the users, roles and permissions of one
/// database. The catalog of that database is named in full, since the
/// connection that reads can be in another one. Azure SQL Database refuses a
/// name with a database
/// (https://learn.microsoft.com/en-us/azure/azure-sql/database/transact-sql-tsql-differences-sql-server)
/// and has logins only in `master`, so there only the principals of the
/// connection's own database are read.
extension SQLServerDialect: AccountReading {
    /// Ownership is CONTROL over what is inside
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/permissions-hierarchy-database-engine).
    /// `TRUNCATE TABLE` asks for ALTER on the table, which the right to alter
    /// every schema includes
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/truncate-table-transact-sql#permissions).
    public var accessRules: AccessRules {
        AccessRules(owningCovers: [.database, .schema, .table], emptiesTables: ["ALTER", "ALTER ANY SCHEMA"])
    }

    /// The catalog leaves out what its reader may not see, without an error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration),
    /// so the permissions of the reader are asked for. A name the server does
    /// not know, such as the second one before SQL Server 2022, answers NULL.
    public func accessScope(_ server: any ActivityQuerying, database: String?) async throws -> AccessScope {
        let name = database.map(stringLiteral) ?? "DB_NAME()"
        let sql = """
            SELECT SUSER_SNAME() AS reader, CAST(SERVERPROPERTY('EngineEdition') AS int) AS edition, \(name) AS db, DB_NAME() AS own_db,
                   USER_NAME() AS db_user,
                   (SELECT u.authentication_type FROM sys.database_principals u WHERE u.principal_id = DATABASE_PRINCIPAL_ID()) AS authentication,
                   CASE WHEN 1 IN (HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW ANY DEFINITION'),
                                   HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW ANY SECURITY DEFINITION')) THEN 1 ELSE 0 END AS sees_server,
                   CASE WHEN 1 IN (HAS_PERMS_BY_NAME(QUOTENAME(\(name)), 'DATABASE', 'VIEW DEFINITION'),
                                   HAS_PERMS_BY_NAME(QUOTENAME(\(name)), 'DATABASE', 'VIEW SECURITY DEFINITION')) THEN 1 ELSE 0 END AS sees_db
            """
        let row = try await rows(sql, server).first
        // 5 is Azure SQL Database, 6 a dedicated SQL pool of Azure Synapse and
        // 12 a SQL database in Fabric
        // (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql).
        // 11, a serverless pool or Fabric, is not one of them: such a pool has
        // logins and `sysadmin`
        // (https://learn.microsoft.com/en-us/azure/synapse-analytics/sql/sql-authentication).
        let isAzure = ["5", "6", "12"].contains(row?.text("edition") ?? "")
        let covered = isAzure ? row?.text("own_db") : row?.text("db")
        var missing: String?
        if !isAzure, row?.flag("sees_server") != true {
            missing = "VIEW ANY DEFINITION"
        } else if row?.flag("sees_db") != true {
            missing = "VIEW DEFINITION"
        }
        let reader = isAzure
            ? AccountName(row?.text("db_user") ?? "", database: covered) : AccountName(row?.text("reader") ?? "")
        // Authentication type 2 is a password kept in the connection's own
        // database, also on a server with logins.
        var signIn: AccountName?
        if row?.text("authentication") == "2", let user = row?.text("db_user") {
            signIn = AccountName(user, database: row?.text("own_db"))
        }
        return AccessScope(
            reader: reader, database: covered, missingPrivilege: missing,
            everyone: isAzure ? [] : [Self.everyone()], product: isAzure ? .azureSQLDatabase : .sqlServer, signIn: signIn
        )
    }

    /// `public`, of the server or of `database`: every login or user is in it.
    static func everyone(in database: String? = nil) -> AccountName {
        AccountName("public", database: database, isEveryone: true)
    }

    func catalog(_ scope: AccessScope) -> String {
        guard scope.product == .sqlServer, let database = scope.database else { return "sys" }
        return "\(quoteIdentifier(database)).sys"
    }

    /// The principals a person or a program can be: a SQL login, a Windows
    /// user and group, a Microsoft Entra user and group. Certificates and
    /// keys sign code and are left out
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-server-principals-transact-sql).
    static let accountTypes = "'S', 'U', 'G', 'E', 'X'"

    /// Keeps certificates and keys out of all that the review reads. A login
    /// made from one is "used only for code signing" and cannot connect
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-login-transact-sql),
    /// so what it holds lets nobody in. That goes for those of a person as for
    /// those of the server, one of which has CONTROL SERVER from the
    /// installation on (observed on SQL Server 2022).
    static func isNoSigner(_ principal: String = "g") -> String { "\(principal).type NOT IN ('C', 'K')" }

    public func accounts(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo] {
        let logins = scope.product == .sqlServer ? try await self.logins(server) : []
        return logins + (try await databasePrincipals(server, scope: scope))
    }

    /// The members of `sysadmin` are looked up in the catalog:
    /// `IS_SRVROLEMEMBER` asks a domain controller for each Windows login.
    /// The login with the identifier 1 is `sa`, also under another name
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/principals-database-engine#sa-login).
    private func logins(_ server: any ActivityQuerying) async throws -> [AccountInfo] {
        let sql = """
            SELECT p.name, RTRIM(p.type) AS type, p.is_disabled AS disabled, p.is_fixed_role AS fixed,
                   CASE WHEN p.principal_id = 1 THEN 1 ELSE 0 END AS is_first,
                   CASE WHEN p.name = 'sysadmin' OR EXISTS (
                       SELECT 1 FROM sys.server_role_members m JOIN sys.server_principals r ON r.principal_id = m.role_principal_id
                       WHERE m.member_principal_id = p.principal_id AND r.name = 'sysadmin') THEN 1 ELSE 0 END AS superuser
            FROM sys.server_principals p
            WHERE p.type IN (\(Self.accountTypes), 'R') AND p.name <> 'public'
            ORDER BY p.name
            """
        return try await rows(sql, server).compactMap { row in
            guard let name = row.text("name") else { return nil }
            let type = row.text("type") ?? ""
            let isService = ["##", "NT SERVICE\\", "NT AUTHORITY\\"].contains { name.hasPrefix($0) }
            return AccountInfo(
                AccountName(name), kind: Self.kind(ofType: type), isAdministrator: row.flag("superuser"),
                canSignIn: type != "R" && !row.flag("disabled"), isSystem: isService || row.flag("fixed"),
                isPermanent: row.flag("fixed") || row.flag("is_first")
            )
        }
    }

    private static func kind(ofType type: String) -> AccountInfo.Kind {
        switch type {
        case "U": .windowsUser
        case "G": .windowsGroup
        case "E": .entraUser
        case "X": .entraGroup
        case "R": .role
        default: .password
        }
    }

    /// The roles of the database and the users in it that no login opens. A
    /// SQL user signs in to the database itself with authentication type 2,
    /// and through a login with type 1; the login of the second kind is
    /// looked up by its security identifier
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-database-principals-transact-sql).
    /// A Windows user, with type 3, without a login can still come in through
    /// its group. A user made `WITHOUT LOGIN` has type 0 and "can't log in"
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-user-transact-sql).
    ///
    /// A login sees itself, those of the system and those it has a permission
    /// on
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-server-principals-transact-sql#permissions),
    /// and the logins of Azure SQL Database are in `master`
    /// (https://learn.microsoft.com/en-us/sql/sql-server/failover-clusters/troubleshoot-orphaned-users-sql-server).
    /// So a reader who may not see every login cannot tell that one is gone.
    /// Type 4 is Microsoft Entra ID, with a login or without: it does not say
    /// that there is one.
    private func databasePrincipals(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [AccountInfo] {
        let hasLogin = scope.product == .sqlServer
            ? "NOT EXISTS (SELECT 1 FROM sys.server_principals s WHERE s.sid = d.sid)" : "1 = 1"
        let sql = """
            SELECT d.name, RTRIM(d.type) AS type, d.is_fixed_role AS fixed, d.authentication_type AS authentication
            FROM \(catalog(scope)).database_principals d
            WHERE (d.type = 'R' AND d.name <> 'public')
               OR (d.type IN (\(Self.accountTypes)) AND d.principal_id > 4 AND \(hasLogin))
            ORDER BY d.name
            """
        let seesLogins = scope.product == .sqlServer && scope.missingPrivilege != "VIEW ANY DEFINITION"
        return try await rows(sql, server).compactMap { row in
            guard let name = row.text("name") else { return nil }
            let type = row.text("type") ?? ""
            let authentication = row.text("authentication")
            let hasHiddenLogin = !seesLogins && ["1", "3"].contains(authentication)
            var kind = Self.kind(ofType: type)
            if type == "S", authentication != "2" { kind = .databaseUser(orphaned: authentication == "1" && seesLogins) }
            let canSignIn = switch kind {
            case .role: false
            case .databaseUser: hasHiddenLogin
            default: true
            }
            return AccountInfo(
                AccountName(name, database: scope.database), kind: kind, canSignIn: canSignIn, isSystem: row.flag("fixed"),
                isPermanent: row.flag("fixed"), hasHiddenLogin: hasHiddenLogin
            )
        }
    }

    /// Three kinds: a login in a server role, a login that is a user of the
    /// database, and a user in a database role. The owner of the database is
    /// its user `dbo`, and a login without a user of its own comes in as
    /// `guest` where that one may connect
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/principals-database-engine).
    /// Read apart, since a database can have another collation than the
    /// server and a UNION of their names fails.
    public func memberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        try await memberships(server, scope: scope, withSigners: true)
    }

    func memberships(_ server: any ActivityQuerying, scope: AccessScope, withSigners: Bool) async throws -> [RoleMembership] {
        let isListed = withSigners ? "" : " AND \(Self.isNoSigner("m"))"
        let database = scope.database
        let sys = catalog(scope)
        var found: [RoleMembership] = []
        if scope.product == .sqlServer {
            let serverRoles = """
                SELECT m.name AS member, r.name AS role
                FROM sys.server_role_members x JOIN sys.server_principals m ON m.principal_id = x.member_principal_id\(isListed)
                JOIN sys.server_principals r ON r.principal_id = x.role_principal_id
                """
            found += try await pairs(serverRoles, server).map { RoleMembership(AccountName($0), in: AccountName($1)) }
            let users = """
                SELECT s.name AS member, d.name AS role
                FROM sys.server_principals s JOIN \(sys).database_principals d ON d.sid = s.sid
                WHERE s.type IN (\(Self.accountTypes)) AND d.type IN (\(Self.accountTypes)) AND d.name <> 'guest'
                """
            let owner = """
                SELECT s.name AS member, 'dbo' AS role FROM sys.databases b JOIN sys.server_principals s ON s.sid = b.owner_sid
                WHERE b.name = \(stringLiteral(database ?? ""))
                """
            let guests = """
                SELECT s.name AS member, 'guest' AS role FROM sys.server_principals s
                WHERE s.type IN (\(Self.accountTypes)) AND NOT EXISTS (SELECT 1 FROM \(sys).database_principals d WHERE d.sid = s.sid)
                  AND EXISTS (SELECT 1 FROM \(sys).database_permissions p JOIN \(sys).database_principals g ON g.principal_id = p.grantee_principal_id
                              WHERE g.name = 'guest' AND p.class = 0 AND p.permission_name = 'CONNECT' AND p.state IN ('G', 'W'))
                """
            for sql in [users, owner, guests] {
                found += try await pairs(sql, server).map { RoleMembership(AccountName($0), in: AccountName($1, database: database)) }
            }
        }
        let roles = """
            SELECT m.name AS member, r.name AS role
            FROM \(sys).database_role_members x JOIN \(sys).database_principals m ON m.principal_id = x.member_principal_id\(isListed)
            JOIN \(sys).database_principals r ON r.principal_id = x.role_principal_id
            """
        found += try await pairs(roles, server).map {
            RoleMembership(AccountName($0, database: database), in: AccountName($1, database: database))
        }
        let users = "SELECT d.name AS member, 'public' AS role FROM \(sys).database_principals d WHERE d.type IN (\(Self.accountTypes))"
        found += try await pairs(users, server).map { member, _ in
            RoleMembership(AccountName(member, database: database), in: Self.everyone(in: database))
        }
        var seen: Set<RoleMembership> = []
        return found.filter { seen.insert($0).inserted }
    }

    private func pairs(_ sql: String, _ server: any ActivityQuerying) async throws -> [(String, String)] {
        try await rows(sql, server).compactMap { row in
            guard let member = row.text("member"), let role = row.text("role") else { return nil }
            return (member, role)
        }
    }

    public func grants(
        to holders: [AccountName], _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        func names(_ holders: [AccountName]) -> String { holders.map { stringLiteral($0.name) }.joined(separator: ", ") }
        let logins = holders.filter { $0.database == nil }, users = holders.filter { $0.database != nil }
        var found: [AccessGrant] = []
        if !logins.isEmpty, scope.product == .sqlServer {
            found += try await serverGrants(server, where: "g.name IN (\(names(logins)))")
        }
        if !users.isEmpty {
            let isHolder = "g.name IN (\(names(users)))"
            found += try await databaseGrants(server, scope: scope, where: isHolder, schema: "", object: "")
            found += try await principalGrants(server, scope: scope, where: isHolder)
        }
        return AccessGrant.gathered(found) + Self.fixedRoles(holders, scope: scope)
    }

    public func grants(
        on table: TableRef, _ server: any ActivityQuerying, scope: AccessScope
    ) async throws -> [AccessGrant] {
        let schema = "AND s.name = \(stringLiteral(table.database ?? "dbo"))"
        var found = scope.product == .sqlServer ? try await serverGrants(server, where: "1 = 1") : []
        found += try await databaseGrants(
            server, scope: scope, where: "1 = 1", schema: schema, object: "\(schema) AND o.name = \(stringLiteral(table.name))"
        )
        let roles = Self.fixedServerRoles.keys.map { AccountName($0) }
            + Self.fixedDatabaseRoles.keys.map { AccountName($0, database: scope.database) } + [AccountName("dbo", database: scope.database)]
        return AccessGrant.gathered(found) + Self.fixedRoles(roles, scope: scope)
    }

    /// Who gave the permission `p`, where it was not the owner of its object.
    /// What an administrator grants is recorded under the owner, and the plain
    /// REVOKE of an administrator takes that one back and leaves the one of
    /// anybody else (observed on SQL Server 2022 and 2025).
    ///
    /// The name `r` is missing where the reader is not shown that principal,
    /// and its number then says that it was somebody else. So does an owner
    /// that is not known.
    /// - Parameter owner: the principal that owns the object. The server and a
    ///   database belong to the principal 1, `sa` and `dbo`, and a login or a
    ///   user to itself.
    private static func grantor(unless owner: String) -> String {
        "CASE WHEN p.grantor_principal_id = \(owner) THEN NULL ELSE COALESCE(r.name, CONCAT('#', p.grantor_principal_id)) END AS grantor"
    }

    /// The owner of the login, user or role `t`.
    private static let ownerOfPrincipal = "CASE WHEN t.type IN ('R', 'A') THEN t.owning_principal_id ELSE t.principal_id END"

    /// Permissions on the server and on its logins and server roles, the
    /// classes 100 and 101
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-server-permissions-transact-sql).
    /// IMPERSONATE on a login gives all that the login has. The same permission
    /// from two grantors is two rows.
    static func serverPermissions(where isHolder: String) -> String {
        """
        SELECT g.name AS holder, p.permission_name AS privilege, RTRIM(p.state) AS state, t.name AS target,
               CASE WHEN t.type = 'R' THEN 'SERVER ROLE' ELSE 'LOGIN' END AS word,
               \(grantor(unless: "CASE WHEN p.class = 100 THEN 1 ELSE \(ownerOfPrincipal) END"))
        FROM sys.server_permissions p JOIN sys.server_principals g ON g.principal_id = p.grantee_principal_id
        LEFT JOIN sys.server_principals r ON r.principal_id = p.grantor_principal_id
        LEFT JOIN sys.server_principals t ON p.class = 101 AND t.principal_id = p.major_id
        WHERE (p.class = 100 OR t.principal_id IS NOT NULL) AND p.state <> 'R' AND \(isHolder)
        """
    }

    static func serverGrant(_ row: AccountRow) -> AccessGrant? {
        let target = row.text("target").map { AccessObject(.principal, name: $0, classWord: row.text("word")) }
        return grant(row, on: target ?? .server)
    }

    private func serverGrants(_ server: any ActivityQuerying, where isHolder: String) async throws -> [AccessGrant] {
        try await rows(Self.serverPermissions(where: isHolder), server).compactMap(Self.serverGrant)
    }

    /// `database` is the one the holder is in, nil for a login.
    static func grant(_ row: AccountRow, in database: String? = nil, on object: AccessObject) -> AccessGrant? {
        guard let name = row.text("holder") else { return nil }
        let state = row.text("state")
        return AccessGrant(
            name == "public" ? everyone(in: database) : AccountName(name, database: database),
            row.text("privilege").map { [$0] } ?? [], on: object,
            kind: state == "D" ? .denied : state == "O" ? .owned : .granted, isGrantable: state == "W",
            grantor: row.text("grantor").map { AccountName($0, database: database) }
        )
    }

    /// Permissions on users and roles of the database, class 4.
    func principalPermissions(_ scope: AccessScope, where isHolder: String) -> String {
        let sys = catalog(scope)
        return """
            SELECT g.name AS holder, p.permission_name AS privilege, RTRIM(p.state) AS state, t.name AS target,
                   CASE t.type WHEN 'R' THEN 'ROLE' WHEN 'A' THEN 'APPLICATION ROLE' ELSE 'USER' END AS word,
                   \(Self.grantor(unless: Self.ownerOfPrincipal))
            FROM \(sys).database_permissions p JOIN \(sys).database_principals g ON g.principal_id = p.grantee_principal_id
            LEFT JOIN \(sys).database_principals r ON r.principal_id = p.grantor_principal_id
            JOIN \(sys).database_principals t ON t.principal_id = p.major_id
            WHERE p.class = 4 AND p.state <> 'R' AND \(isHolder)
            """
    }

    static func principalGrant(_ row: AccountRow, _ scope: AccessScope) -> AccessGrant? {
        let target = AccessObject(.principal, database: scope.database, name: row.text("target"), classWord: row.text("word"))
        return grant(row, in: scope.database, on: target)
    }

    private func principalGrants(_ server: any ActivityQuerying, scope: AccessScope, where isHolder: String) async throws -> [AccessGrant] {
        try await rows(principalPermissions(scope, where: isHolder), server).compactMap { Self.principalGrant($0, scope) }
    }

    /// The objects that EXECUTE is for. A function that gives a table is read
    /// with SELECT.
    private static let routineTypes = "'P', 'PC', 'X', 'FN', 'FS', 'AF'"

    /// Permissions on the database, its schemas and its objects, and who owns
    /// a schema or an object. An object without an owner of its own belongs
    /// to the owner of its schema. The same permission from two grantors is
    /// two rows. Schemas with an id from 16384 on are those of the fixed roles.
    func databasePermissions(_ scope: AccessScope, where isHolder: String, schema: String = "", object: String = "") -> String {
        let sys = catalog(scope)
        return """
            SELECT CASE WHEN p.class = 0 THEN 'database' WHEN p.class = 3 THEN 'schema' WHEN p.minor_id > 0 THEN 'column'
                        WHEN o.type IN (\(Self.routineTypes)) THEN 'routine' ELSE 'table' END AS level,
                   s.name AS [schema], o.name AS name, c.name AS col, g.name AS holder, p.permission_name AS privilege, RTRIM(p.state) AS state,
                   \(Self.grantor(unless: "CASE WHEN p.class = 0 THEN 1 ELSE COALESCE(o.principal_id, s.principal_id) END"))
            FROM \(sys).database_permissions p JOIN \(sys).database_principals g ON g.principal_id = p.grantee_principal_id
            LEFT JOIN \(sys).database_principals r ON r.principal_id = p.grantor_principal_id
            LEFT JOIN \(sys).objects o ON p.class = 1 AND o.object_id = p.major_id
            LEFT JOIN \(sys).schemas s ON s.schema_id = CASE WHEN p.class = 3 THEN p.major_id ELSE o.schema_id END
            LEFT JOIN \(sys).columns c ON p.class = 1 AND p.minor_id > 0 AND c.object_id = p.major_id AND c.column_id = p.minor_id
            WHERE p.state <> 'R' AND \(isHolder)
              AND (p.class = 0 OR (p.class = 3 \(schema)) OR (p.class = 1 AND o.object_id IS NOT NULL \(object)))
            """
    }

    /// - Parameter everyKind: routines, sequences and the like too, and not
    ///   only tables and views. Constraints and triggers have no owner of
    ///   their own
    ///   (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-objects-transact-sql).
    func databaseOwners(
        _ scope: AccessScope, where isHolder: String, schema: String = "", object: String = "", everyKind: Bool = false
    ) -> String {
        let sys = catalog(scope)
        let level = everyKind ? "CASE WHEN o.type IN (\(Self.routineTypes)) THEN 'routine' ELSE 'table' END" : "'table'"
        let isListed = everyKind ? "1 = 1" : "o.type IN ('U', 'V')"
        return """
            SELECT 'schema' AS level, s.name AS [schema], NULL AS name, NULL AS col, g.name AS holder, NULL AS privilege, 'O' AS state
            FROM \(sys).schemas s JOIN \(sys).database_principals g ON g.principal_id = s.principal_id
            WHERE s.schema_id < 16384 AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA', 'guest') AND \(isHolder) \(schema)
            UNION ALL
            SELECT \(level), s.name, o.name, NULL, g.name, NULL, 'O'
            FROM \(sys).objects o JOIN \(sys).schemas s ON s.schema_id = o.schema_id
            JOIN \(sys).database_principals g ON g.principal_id = o.principal_id
            WHERE \(isListed) AND \(isHolder) \(object)
            """
    }

    static func databaseGrant(_ row: AccountRow, _ scope: AccessScope) -> AccessGrant? {
        let level: AccessObject.Level = switch row.text("level") {
        case "database": .database
        case "schema": .schema
        case "column": .column
        case "routine": .routine
        default: .table
        }
        let object = AccessObject(
            level, database: scope.database, schema: row.text("schema"), name: row.text("name"), column: row.text("col")
        )
        return grant(row, in: scope.database, on: object)
    }

    private func databaseGrants(
        _ server: any ActivityQuerying, scope: AccessScope, where isHolder: String, schema: String, object: String
    ) async throws -> [AccessGrant] {
        let permissions = databasePermissions(scope, where: isHolder, schema: schema, object: object)
        let owners = databaseOwners(scope, where: isHolder, schema: schema, object: object)
        return try await (rows(permissions, server) + rows(owners, server)).compactMap { Self.databaseGrant($0, scope) }
    }

    /// The rights of the fixed roles, which `sys.database_permissions` and
    /// `sys.server_permissions` do not list
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/database-level-roles,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/server-level-roles).
    static let fixedDatabaseRoles: [String: (AccessGrant.Kind, [String])] = [
        "db_owner": (.granted, ["CONTROL"]),
        "db_datareader": (.granted, ["SELECT"]),
        "db_datawriter": (.granted, ["INSERT", "UPDATE", "DELETE"]),
        "db_denydatareader": (.denied, ["SELECT"]),
        "db_denydatawriter": (.denied, ["INSERT", "UPDATE", "DELETE"]),
        "db_ddladmin": (.granted, ["ALTER ANY SCHEMA", "CREATE TABLE", "CREATE VIEW", "CREATE PROCEDURE", "CREATE FUNCTION"]),
        "db_securityadmin": (.granted, ["ALTER ANY ROLE", "VIEW DEFINITION"]),
        "db_accessadmin": (.granted, ["ALTER ANY USER"]),
        "db_backupoperator": (.granted, ["BACKUP DATABASE", "BACKUP LOG", "CHECKPOINT"]),
    ]

    /// Those with `##` in the name are there from SQL Server 2022 on. What
    /// their members get in each database is not among these.
    static let fixedServerRoles: [String: [String]] = [
        "sysadmin": ["CONTROL SERVER"],
        "securityadmin": ["ALTER ANY LOGIN"],
        "serveradmin": ["ALTER SETTINGS", "ALTER SERVER STATE", "SHUTDOWN"],
        "setupadmin": ["ALTER ANY LINKED SERVER"],
        "processadmin": ["ALTER ANY CONNECTION", "ALTER SERVER STATE"],
        "diskadmin": ["ALTER RESOURCES"],
        "dbcreator": ["CREATE ANY DATABASE", "ALTER ANY DATABASE"],
        "bulkadmin": ["ADMINISTER BULK OPERATIONS"],
        "##MS_DatabaseConnector##": ["CONNECT ANY DATABASE"],
        "##MS_LoginManager##": ["CREATE LOGIN", "ALTER ANY LOGIN"],
        "##MS_DatabaseManager##": ["CREATE ANY DATABASE", "ALTER ANY DATABASE"],
        "##MS_ServerStateManager##": [
            "ALTER SERVER STATE", "VIEW SERVER STATE", "VIEW SERVER PERFORMANCE STATE", "VIEW SERVER SECURITY STATE",
        ],
        "##MS_ServerStateReader##": ["VIEW SERVER STATE", "VIEW SERVER PERFORMANCE STATE", "VIEW SERVER SECURITY STATE"],
        "##MS_ServerPerformanceStateReader##": ["VIEW SERVER PERFORMANCE STATE"],
        "##MS_ServerSecurityStateReader##": ["VIEW SERVER SECURITY STATE"],
        "##MS_DefinitionReader##": [
            "VIEW ANY DATABASE", "VIEW ANY DEFINITION", "VIEW ANY PERFORMANCE DEFINITION", "VIEW ANY SECURITY DEFINITION",
        ],
        "##MS_PerformanceDefinitionReader##": ["VIEW ANY PERFORMANCE DEFINITION"],
        "##MS_SecurityDefinitionReader##": ["VIEW ANY SECURITY DEFINITION", "VIEW ANY CRYPTOGRAPHICALLY SECURED DEFINITION"],
    ]

    static func fixedRoles(_ holders: [AccountName], scope: AccessScope) -> [AccessGrant] {
        holders.compactMap { holder in
            guard holder.database != nil else {
                return fixedServerRoles[holder.name].map { AccessGrant(holder, $0, on: .server) }
            }
            let database = AccessObject(.database, database: scope.database)
            if holder.name == "dbo" { return AccessGrant(holder, [], on: database, kind: .owned) }
            return fixedDatabaseRoles[holder.name].map { AccessGrant(holder, $0.1, on: database, kind: $0.0) }
        }
    }

    // MARK: Statements

    public func statement(for grant: AccessGrant, scope: AccessScope) -> String? {
        let object = grant.object
        let holder = quoteIdentifier(grant.holder.name)
        let schema = quoteIdentifier(object.schema ?? "")
        // The server refuses a grant to `dbo`, which has every right.
        if grant.holder.database != nil, grant.holder.name == "dbo" { return nil }
        if grant.kind == .owned {
            switch object.level {
            case .schema: return "ALTER AUTHORIZATION ON SCHEMA::\(schema) TO \(holder)"
            case .table: return "ALTER AUTHORIZATION ON OBJECT::\(schema).\(quoteIdentifier(object.name ?? "")) TO \(holder)"
            default: return nil
            }
        }
        guard !grant.privileges.isEmpty, !Self.isFixed(grant.holder) else { return nil }
        let place = clause(on: object)
        let option = grant.isGrantable ? " WITH GRANT OPTION" : ""
        let verb = grant.kind == .denied ? "DENY" : "GRANT"
        return "\(verb) \(grant.privileges.joined(separator: ", "))\(place) TO \(holder)\(option)"
    }

    /// A fixed role holds its rights without a statement.
    private static func isFixed(_ holder: AccountName) -> Bool {
        holder.database == nil ? fixedServerRoles[holder.name] != nil : fixedDatabaseRoles[holder.name] != nil
    }

    /// ` ON …`, empty for the server and the database.
    func clause(on object: AccessObject) -> String {
        let schema = quoteIdentifier(object.schema ?? "")
        return switch object.level {
        case .server, .database: ""
        case .schema: " ON SCHEMA::\(schema)"
        case .table, .routine: " ON OBJECT::\(schema).\(quoteIdentifier(object.name ?? ""))"
        case .column: " ON OBJECT::\(schema).\(quoteIdentifier(object.name ?? "")) (\(quoteIdentifier(object.column ?? "")))"
        case .principal: " ON \(object.classWord ?? "USER")::\(quoteIdentifier(object.name ?? ""))"
        }
    }

    /// `dbo` is in `db_owner` and stays there, and it comes with owning the
    /// database, as `guest` comes with having no user.
    public func statements(for memberships: [RoleMembership]) -> [String] {
        let fixed: Set<String> = ["dbo", "guest"]
        return memberships.compactMap { membership in
            let member = quoteIdentifier(membership.member.name), role = quoteIdentifier(membership.role.name)
            guard !membership.role.isEveryone else { return nil }
            if membership.role.database == nil { return "ALTER SERVER ROLE \(role) ADD MEMBER \(member)" }
            if membership.member.database != nil {
                return fixed.contains(membership.member.name) ? nil : "ALTER ROLE \(role) ADD MEMBER \(member)"
            }
            // The database user that belongs to a login.
            return fixed.contains(membership.role.name) ? nil : "CREATE USER \(role) FOR LOGIN \(member)"
        }
    }

    public func dropStatement(for account: AccountInfo) -> String? {
        guard !account.isPermanent, account.name.database == nil else { return nil }
        if account.kind == .role { return "DROP SERVER ROLE \(quoteIdentifier(account.name.name))" }
        return dropUserSQL(username: account.name.name, host: nil)
    }
}

extension SQLServerDialect: AccessRevoking {
    package func revokeStatement(for grant: AccessGrant, scope: AccessScope) -> String? {
        let isOwner = grant.holder.database != nil && grant.holder.name == "dbo"
        guard grant.kind == .granted, !grant.privileges.isEmpty, !isOwner, !Self.isFixed(grant.holder) else { return nil }
        return revoke(grant)
    }

    /// REVOKE removes a DENY of the same permission as well
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/revoke-transact-sql).
    func revoke(_ grant: AccessGrant) -> String {
        "REVOKE \(grant.privileges.joined(separator: ", "))\(clause(on: grant.object)) FROM \(quoteIdentifier(grant.holder.name))"
    }

    package func revokeStatement(for membership: RoleMembership) -> String? { leave(membership) }

    func leave(_ membership: RoleMembership) -> String {
        let word = membership.role.database == nil ? "SERVER ROLE" : "ROLE"
        return "ALTER \(word) \(quoteIdentifier(membership.role.name)) DROP MEMBER \(quoteIdentifier(membership.member.name))"
    }
}
