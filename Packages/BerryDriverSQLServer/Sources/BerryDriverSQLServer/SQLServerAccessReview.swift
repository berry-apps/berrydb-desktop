import BerryDriverKit

/// Logins, server roles and the permissions on the server are those of the
/// whole server. Users, roles and permissions of a database are read in the
/// database of the scope alone.
extension SQLServerDialect: AccessReviewing {
    /// A catalog view leaves out the rows that its reader may not see, without
    /// an error
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/metadata-visibility-configuration),
    /// so each part asks for the right that shows all of them.
    ///
    /// Whether a password is empty stays unknown: only a comparison with its
    /// hash tells, and no hash is read.
    public func readHeldAccess(_ server: any ActivityQuerying, scope: AccessScope) async throws -> HeldAccess {
        var gaps = [AccessGap(.signInRules, .notRead), AccessGap(.otherKinds, .notRead)], held = HeldAccess()
        var listed = Self.fixedRoles(
            (Self.fixedDatabaseRoles.keys.sorted() + ["dbo"]).map { AccountName($0, database: scope.database) }, scope: scope
        )
        var programs: [HeldGrant] = [], isClosed = false

        if scope.product == .azureSQLDatabase {
            // Logins and server roles are in `master`
            // (https://learn.microsoft.com/en-us/azure/azure-sql/database/logins-create-manage),
            // and so is the list of all databases
            // (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-databases-transact-sql#remarks).
            // Only SQL Server has `xp_cmdshell`
            // (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-cmdshell-transact-sql),
            // and Azure SQL Database has no TRUSTWORTHY
            // (https://learn.microsoft.com/en-us/azure/azure-sql/database/transact-sql-tsql-differences-sql-server).
            let elsewhere: AccessGap.Cause = scope.database == "master" ? .notRead : .keptIn(database: "master")
            gaps += [AccessGap.Subject.accounts, .signIn, .otherDatabases].map { AccessGap($0, elsewhere) }
                + [AccessGap.Subject.programs, .trustedDatabases].map { AccessGap($0, .reason(.engineHasNone)) }
        } else {
            held.version = try await version(server)
            listed += try await grantsOnServer(server, scope: scope, gaps: &gaps)
            held.signIn = try await signInFacts(server, scope: scope, gaps: &gaps)
            isClosed = try await addOtherDatabases(server, scope: scope, gaps: &gaps)
            held.trustedDatabases = try await trustedDatabases(server, scope: scope, gaps: &gaps)
            (programs, held.canStartPrograms) = try await self.programs(server, scope: scope, gaps: &gaps)
        }

        let right = isClosed ? "CONNECT" : Self.seesDatabase
        held.signIn += try await containedUsers(server, scope: scope, needing: right, gaps: &gaps)
        listed += try await grantsOnContainers(server, scope: scope, needing: right, gaps: &gaps)
        held.grants = AccessGrant.withoutGrantors(listed).map { HeldGrant($0) } + programs
        held.givenByOthers = listed.filter { $0.grantor != nil }
        held.grants += try await grantsInside(server, scope: scope, needing: right, gaps: &gaps)
        held.gaps = gaps
        return held
    }

    public func reviewedMemberships(_ server: any ActivityQuerying, scope: AccessScope) async throws -> [RoleMembership] {
        try await memberships(server, scope: scope, withSigners: false)
    }

    // MARK: Parts that only a whole server has

    /// Nil on SQL Managed Instance, and Azure SQL Database is not even asked:
    /// `SQLServerVersionGate.onPremisesVersion` says why their number is of no
    /// use.
    ///
    /// Without an answer the version is not known. That is no gap, since no
    /// part of the review needs it.
    private func version(_ server: any ActivityQuerying) async throws -> String? {
        do {
            let row = try await server.rows(SQLServerVersionGate.probeSQL, within: .seconds(5))?.rows.first ?? []
            guard row.count == 2 else { return nil }
            return SQLServerVersionGate.onPremisesVersion(productVersion: row[0].displayString, engineEdition: row[1].displayString)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    /// With the rights of the fixed roles that this version has, and the
    /// owners of the others: an owner can put itself into its role.
    private func grantsOnServer(
        _ server: any ActivityQuerying, scope: AccessScope, gaps: inout [AccessGap]
    ) async throws -> [AccessGrant] {
        let answer = try await gaps.answer(about: .grants, needing: Self.seesServer, on: .sqlserver) {
            (
                permissions: try await rows(Self.first(of: Self.serverPermissions(where: Self.isNotSignIn)), server),
                roles: try await rows(Self.serverRoles, server)
            )
        }
        let roles = answer?.roles ?? []
        return gaps.bounded(answer?.permissions ?? [], about: .grants).compactMap(Self.serverGrant)
            + roles.compactMap(Self.serverGrant)
            + Self.fixedRoles(roles.compactMap { $0.text("target") }.map { AccountName($0) }, scope: scope)
    }

    private func signInFacts(
        _ server: any ActivityQuerying, scope: AccessScope, gaps: inout [AccessGap]
    ) async throws -> [SignInFacts] {
        let answer = try await gaps.answer(about: .signIn, needing: Self.seesServer, on: .sqlserver) {
            try await rows(Self.passwordRules, server)
        }
        if answer != nil, scope.missingPrivilege == Self.seesServer {
            gaps.add(AccessGap(.signIn, .reason(.missingRight(Self.seesServer))))
        }
        return gaps.bounded(answer ?? [], about: .signIn).compactMap { row in
            guard let name = row.text("name") else { return nil }
            return SignInFacts(
                AccountName(name), expiry: row.flag("expires") ? .byServerDefault(days: nil) : .never, followsPolicy: row.flag("follows_policy")
            )
        }
    }

    /// Whether the database of the scope is closed to the reader. The server
    /// refuses its catalog then, whatever else the reader holds.
    private func addOtherDatabases(
        _ server: any ActivityQuerying, scope: AccessScope, gaps: inout [AccessGap]
    ) async throws -> Bool {
        let answer = try await gaps.answer(about: .otherDatabases, needing: Self.seesDatabases, on: .sqlserver) {
            try await rows(otherDatabases(scope), server)
        }
        guard let answer else { return false }
        // Neither of these holds data to keep: `tempdb` is made anew at each
        // start, and `model` is what a new database is copied from.
        let empty: Set<String> = ["model", "tempdb"]
        gaps += answer.filter { !$0.flag("is_open") }.compactMap { $0.text("name") }.filter { !empty.contains($0) }
            .map { AccessGap(.database($0), .notChosen) }
        let missing: String? = answer.first?.flag("sees_all") != true ? Self.seesDatabases
            : answer.first?.flag("sees_offline") != true ? Self.seesOfflineDatabases : nil
        if let missing { gaps.add(AccessGap(.otherDatabases, .reason(.missingRight(missing)))) }
        return answer.contains { $0.flag("is_open") && $0.text("opens") == "0" }
    }

    /// A database that is offline can be missing here without a gap: nobody
    /// runs code in it.
    private func trustedDatabases(
        _ server: any ActivityQuerying, scope: AccessScope, gaps: inout [AccessGap]
    ) async throws -> [TrustedDatabase] {
        let answer = try await gaps.answer(about: .trustedDatabases, needing: Self.seesServer, on: .sqlserver) {
            try await rows(Self.trusted, server)
        }
        guard let answer else { return [] }
        // Both the owner and the database can be hidden.
        let hidesLogins = scope.missingPrivilege == Self.seesServer
        let missing: String? = hidesLogins ? Self.seesServer : answer.first?.flag("sees_all") == true ? nil : Self.seesDatabases
        if let missing { gaps.add(AccessGap(.trustedDatabases, .reason(.missingRight(missing)))) }
        let found = answer.compactMap { row -> TrustedDatabase? in
            guard let name = row.text("name") else { return nil }
            let isAdministrator = row.text("is_administrator").map { $0 != "0" }
            return TrustedDatabase(name, isOwnerAdministrator: hidesLogins && isAdministrator == false ? nil : isAdministrator)
        }
        if !hidesLogins, found.contains(where: { $0.isOwnerAdministrator == nil }) {
            gaps.add(AccessGap(.trustedDatabases, .reason(.notGiven)))
        }
        return found
    }

    /// Who may run `xp_cmdshell` and `sp_OACreate`: by a grant on one of them,
    /// or by EXECUTE or CONTROL on all of `master`, which `db_owner` there has.
    /// The second kind is given as the grant on the database that it is.
    ///
    /// The holders are users of `master` and the members of its roles. One that
    /// a login opens is given as that login, since the review of another
    /// database does not know the user. A role that nobody is in lets nobody in.
    ///
    /// `public` there is every login: `guest` cannot be shut out of `master`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/principals-database-engine#the-guest-user).
    /// - Returns: the grants, and `HeldAccess.canStartPrograms`.
    private func programs(
        _ server: any ActivityQuerying, scope: AccessScope, gaps: inout [AccessGap]
    ) async throws -> ([HeldGrant], Bool?) {
        let answer = try await gaps.answer(about: .programs, needing: Self.seesMaster, on: .sqlserver) {
            try await rows(Self.programRights, server)
        }
        guard let answer else { return ([], nil) }
        let first = answer.first
        guard first?.flag("has_none") != true else {
            gaps.add(AccessGap(.programs, .reason(.engineHasNone)))
            return ([], nil)
        }
        if first?.flag("sees_master") != true {
            gaps.add(AccessGap(.programs, .reason(.missingRight(Self.seesMaster))))
        } else if first?.flag("is_found") != true {
            gaps.add(AccessGap(.programs, .reason(.notGiven)))
        }
        var isLoginMissing = false
        let found = gaps.bounded(answer, about: .programs).compactMap { row -> AccessGrant? in
            let program = row.text("program").map { AccessObject(.routine, database: "master", schema: "sys", name: $0) }
            guard var grant = Self.grant(row, in: "master", on: program ?? AccessObject(.database, database: "master")) else { return nil }
            guard !grant.holder.isEveryone else {
                grant.holder = Self.everyone()
                return grant
            }
            // `dbo` is always in `db_owner`.
            guard row.text("type") != "R", grant.holder.name != "dbo" else { return nil }
            if let login = row.text("login") { grant.holder = AccountName(login) } else { isLoginMissing = true }
            return grant
        }
        if isLoginMissing {
            let hidesLogins = scope.missingPrivilege == Self.seesServer
            gaps.add(AccessGap(.programs, .reason(hidesLogins ? .missingRight(Self.seesServer) : .notGiven)))
        }
        return (AccessGrant.withoutGrantors(found).map { HeldGrant($0) }, first?.text("is_on").map { $0 != "0" })
    }

    // MARK: Parts of one database

    /// The users who sign in to the database itself. Nothing says by which
    /// rules, so each is there without an answer.
    private func containedUsers(
        _ server: any ActivityQuerying, scope: AccessScope, needing right: String, gaps: inout [AccessGap]
    ) async throws -> [SignInFacts] {
        let answer = try await gaps.answer(about: .signIn, needing: right, on: .sqlserver) {
            try await rows(containedUsers(scope), server)
        }
        if answer != nil, let missing = scope.missingPrivilege { gaps.add(AccessGap(.signIn, .reason(.missingRight(missing)))) }
        return gaps.bounded(answer ?? [], about: .signIn).compactMap { row in
            row.text("name").map { SignInFacts(AccountName($0, database: scope.database)) }
        }
    }

    /// Those on the database, its schemas, its users and its roles.
    private func grantsOnContainers(
        _ server: any ActivityQuerying, scope: AccessScope, needing right: String, gaps: inout [AccessGap]
    ) async throws -> [AccessGrant] {
        let answer = try await gaps.answer(about: .grants, needing: right, on: .sqlserver) {
            (
                containers: try await rows(Self.containers(of: databasePermissions(scope, where: Self.isNoSigner())), server)
                    + rows(Self.containers(of: databaseOwners(scope, where: Self.isNoSigner())), server),
                principals: try await rows(
                    Self.first(of: "\(principalPermissions(scope, where: Self.isNoSigner()))\nUNION ALL\n\(roleOwners(scope))"), server
                )
            )
        }
        let containers = gaps.bounded(answer?.containers ?? [], about: .grants)
        let named = containers.filter { $0.text("level") != "schema" || $0.text("schema") != nil }
        if named.count < containers.count { gaps.add(AccessGap(.grants, .reason(.missingRight(right)))) }
        return named.compactMap { Self.databaseGrant($0, scope) }
            + gaps.bounded(answer?.principals ?? [], about: .grants).compactMap { Self.principalGrant($0, scope) }
    }

    /// Those on tables, columns and routines, counted. They are read last and
    /// within limits of their own: a caller that ends the whole review for them
    /// loses the other parts too, and SQL Server has no limit for a statement.
    private func grantsInside(
        _ server: any ActivityQuerying, scope: AccessScope, needing right: String, gaps: inout [AccessGap]
    ) async throws -> [HeldGrant] {
        var found: [HeldGrant] = []
        let permissions = databasePermissions(scope, where: Self.isNotInstalled)
        let owners = databaseOwners(scope, where: Self.isNoSigner(), everyKind: true)
        for sql in [Self.counted(permissions), Self.counted(owners), hiddenObjects(scope)] {
            let answer: [AccountRow]?? = try await gaps.answer(about: .tables, needing: right, on: .sqlserver) {
                try await rows(sql, server, within: Self.limitForTables)
            }
            guard let inTime = answer else { continue }
            guard let counted = inTime else {
                gaps.add(AccessGap(.tables, .reason(.tookTooLong)))
                break
            }
            if counted.first?.flag("hides_objects") == true { gaps.add(AccessGap(.tables, .reason(.missingRight(right)))) }
            found += gaps.bounded(counted, about: .tables).compactMap { row in
                Self.databaseGrant(row, scope).map {
                    HeldGrant($0, count: row.text("objects").flatMap { Int($0) }, example: row.text("example"))
                }
            }
        }
        return found
    }

    /// For each of three statements, so that they end well within a minute.
    private static let limitForTables: Duration = .seconds(15)

    // MARK: Statements

    private static let seesServer = "VIEW ANY DEFINITION", seesDatabase = "VIEW DEFINITION"
    private static let seesDatabases = "VIEW ANY DATABASE", seesOfflineDatabases = "ALTER ANY DATABASE"
    private static let seesMaster = "VIEW DEFINITION ON DATABASE::master"
    private static let most = "TOP (\(HeldAccess.mostRows + 1))"

    /// Every login is given CONNECT SQL when it is made. Those rows say nothing
    /// and could fill the answer. A denial does say something.
    static let isNotSignIn = "NOT (p.permission_name = 'CONNECT SQL' AND p.state = 'G') AND \(isNoSigner())"

    /// `public` holds rights on objects that come with the server: 5 in
    /// `master` and 38 in `msdb` (observed on SQL Server 2022). A count does
    /// not tell them from what somebody granted, so they are part of
    /// `otherKinds`.
    static let isNotInstalled = "(g.name <> 'public' OR o.is_ms_shipped = 0) AND \(isNoSigner())"

    static func first(of grants: String) -> String {
        """
        SELECT \(most) g.* FROM (
        \(grants)
        ) g
        ORDER BY g.holder, g.privilege, g.target
        """
    }

    /// The part of `grants` that is on the database and its schemas.
    static func containers(of grants: String) -> String {
        """
        SELECT \(most) g.* FROM (
        \(grants)
        ) g
        WHERE g.level IN ('database', 'schema')
        ORDER BY g.level, g.[schema], g.holder, g.privilege
        """
    }

    /// The rest of `grants`, counted. A permission that two granted on one
    /// table is one.
    static func counted(_ grants: String) -> String {
        """
        SELECT \(most) o.level, o.[schema], o.holder, o.privilege, o.state, COUNT(*) AS objects, MIN(o.name) AS example
        FROM (
        SELECT DISTINCT g.level, g.[schema], g.name, g.col, g.holder, g.privilege, g.state FROM (
        \(grants)
        ) g
        WHERE g.level IN ('table', 'column', 'routine')
        ) o
        GROUP BY o.level, o.[schema], o.holder, o.privilege, o.state
        ORDER BY o.level, o.[schema], o.holder, o.privilege, o.state
        """
    }

    /// With the owner of each role but the fixed ones, which belong to the
    /// server. Every login sees the fixed ones
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-server-principals-transact-sql#permissions).
    /// The login with the identifier 1 is `sa`.
    static let serverRoles = """
        SELECT r.name AS target, 'SERVER ROLE' AS word, g.name AS holder, 'O' AS state
        FROM sys.server_principals r
        LEFT JOIN sys.server_principals g ON g.principal_id = r.owning_principal_id AND r.is_fixed_role = 0 AND g.principal_id <> 1
            AND \(isNoSigner())
        WHERE r.type = 'R'
        ORDER BY r.name
        """

    /// The owners of the roles of the database, in the columns of
    /// `principalPermissions`. The principal 1 is `dbo`.
    func roleOwners(_ scope: AccessScope) -> String {
        let sys = catalog(scope)
        return """
            SELECT g.name AS holder, NULL AS privilege, 'O' AS state, t.name AS target, 'ROLE' AS word, NULL AS grantor
            FROM \(sys).database_principals t JOIN \(sys).database_principals g ON g.principal_id = t.owning_principal_id
            WHERE t.type = 'R' AND g.principal_id <> 1 AND \(Self.isNoSigner())
            """
    }

    /// Without the right to see them all, a login is shown itself and `sa`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-sql-logins-transact-sql#permissions).
    static let passwordRules = """
        SELECT \(most) l.name, l.is_policy_checked AS follows_policy, l.is_expiration_checked AS expires
        FROM sys.sql_logins l
        ORDER BY l.name
        """

    /// Authentication type 2 is a password kept in the database
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-database-principals-transact-sql).
    func containedUsers(_ scope: AccessScope) -> String {
        """
        SELECT \(Self.most) d.name
        FROM \(catalog(scope)).database_principals d
        WHERE d.authentication_type = 2
        ORDER BY d.name
        """
    }

    /// Whether there are permissions on objects that the reader is not shown.
    /// VIEW ANY SECURITY DEFINITION shows the permissions alone (observed on
    /// SQL Server 2022). A negative number is an object of the system
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-database-permissions-transact-sql).
    func hiddenObjects(_ scope: AccessScope) -> String {
        let sys = catalog(scope)
        return """
            SELECT CASE WHEN EXISTS (
                SELECT 1 FROM \(sys).database_permissions p
                WHERE p.class = 1 AND p.major_id > 0 AND p.state <> 'R'
                  AND NOT EXISTS (SELECT 1 FROM \(sys).objects o WHERE o.object_id = p.major_id)) THEN 1 ELSE 0 END AS hides_objects
            """
    }

    /// Either right shows every database but those that are offline, for which
    /// it takes the second
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-databases-transact-sql#permissions).
    private static let seesAll = """
        CASE WHEN 1 IN (HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW ANY DATABASE'),
                        HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY DATABASE')) THEN 1 ELSE 0 END AS sees_all
        """

    /// The open database is in the answer too, so that there is always a row
    /// which says whether the reader sees them all.
    func otherDatabases(_ scope: AccessScope) -> String {
        let isOpen = "b.database_id = DB_ID(\(scope.database.map(stringLiteral) ?? ""))"
        return """
            SELECT b.name, CASE WHEN \(isOpen) THEN 1 ELSE 0 END AS is_open,
                   CASE WHEN \(isOpen) THEN HAS_DBACCESS(b.name) END AS opens,
                   HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY DATABASE') AS sees_offline,
                   \(Self.seesAll)
            FROM sys.databases b
            ORDER BY b.name
            """
    }

    /// A row without a name says that there is none. The owner is found by
    /// its identifier, since a name can have been given to another login.
    ///
    /// Administrators are `sysadmin`, whoever holds CONTROL SERVER, and all
    /// that are in one of these. A server role can be in another
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-server-role-transact-sql).
    /// Who is in a group of Windows or Entra is not known here, so it stays
    /// open whether the owner is, where such a group is an administrator. An
    /// owner without a login can be a person who comes in through a group.
    static let trusted = """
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
        FROM (SELECT \(seesAll)) v
        LEFT JOIN sys.databases b ON b.is_trustworthy_on = 1
        LEFT JOIN sys.server_principals o ON o.sid = b.owner_sid
        ORDER BY b.name
        """

    /// Both are objects of the server, so they are not in `sys.objects` and
    /// not among the other grants. `sp_OACreate` makes any OLE object in the
    /// server
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-cmdshell-transact-sql#permissions,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-oacreate-transact-sql#permissions).
    /// Neither is on Linux and on Azure SQL Managed Instance, the edition 8
    /// (https://learn.microsoft.com/en-us/sql/linux/sql-server-linux-editions-and-components-2022,
    /// https://learn.microsoft.com/en-us/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server).
    /// `@@VERSION` names the system on every version and to everybody
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/version-transact-sql-configuration-functions).
    ///
    /// The first row is there without a grant too: it says whether the reader
    /// sees the permissions in `master` and whether the names are known.
    /// Certificates are left out in the join, which keeps that row.
    static let programRights = """
        WITH inside (role_id, member_id) AS (
            SELECT m.role_principal_id, m.member_principal_id FROM master.sys.database_role_members m
            UNION ALL
            SELECT i.role_id, m.member_principal_id
            FROM inside i JOIN master.sys.database_role_members m ON m.role_principal_id = i.member_id
        )
        SELECT DISTINCT \(most) v.sees_master, v.is_found, v.has_none, v.is_on, p.program,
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
        LEFT JOIN master.sys.database_principals g ON g.principal_id = COALESCE(i.member_id, p.holder_id) AND \(isNoSigner())
        LEFT JOIN sys.server_principals s ON s.sid = g.sid AND g.type IN (\(accountTypes))
        ORDER BY p.program, holder, p.privilege
        """
}
