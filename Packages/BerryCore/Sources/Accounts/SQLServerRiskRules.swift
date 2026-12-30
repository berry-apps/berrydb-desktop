import BerryDriverKit

/// What a login or a user of SQL Server can do beyond the tables. On Azure SQL
/// Database only what is inside the database is known, and the reading has gaps
/// for the rest.
struct SQLServerRiskRules: RiskRules {
    let kinds: Set<AccessRisk.Kind> = [
        .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone, .passesRowSecurity,
    ]

    func findings(_ facts: RiskFacts) -> [RiskFinding] {
        // CONTROL "confers ownership-like capabilities", so an owner counts as
        // one who holds it
        // (https://learn.microsoft.com/en-us/sql/relational-databases/security/permissions-database-engine).
        let held = facts.held.grants.filter { $0.grant.kind != .denied }.map { given -> HeldGrant in
            var held = given
            if held.grant.kind == .owned { held.grant.privileges = ["CONTROL"] }
            return held
        }
        let grants = held.map(\.grant)
        let database = AccessObject(.database, database: facts.scope.database)
        let programs: Programs = facts.held.gaps.contains(AccessGap(.programs, .reason(.engineHasNone))) ? .absent
            : facts.held.canStartPrograms == false ? .switchedOff : .there
        let found = grants.flatMap { Self.findings(in: $0, programs: programs) }
        let ofServer = found.filter { $0.kind == .administrator && $0.reach == .server }.map(\.holder)
        let ofDatabase = found.filter { $0.kind == .administrator && $0.reach == database }.map(\.holder)
        // Those of the server first: one who can take over both an
        // administrator of the server and one of the database is listed for
        // the wider reach.
        let takeovers = Takeovers(grants, facts), roles = Self.roles(facts)
        func leading(to reach: AccessObject) -> [AccountName] { roles.filter { $0.reach == reach }.map(\.holder) }
        let ofWholeServer: [AccountName] = Array(facts.administrators) + ofServer + leading(to: .server)
        var all: [RiskFinding] = found + roles
        all += Self.trusted(facts, administrators: ofDatabase)
        all += takeovers.findings(from: ofWholeServer, reach: .server)
        all += takeovers.findings(from: ofDatabase + leading(to: database), reach: database)
        all += Self.openToAll(held, facts)
        return all
    }

    /// A user without a login that `msdb` comes with, in `dc_admin` (observed
    /// on SQL Server 2022).
    func isInternal(_ account: AccountInfo) -> Bool {
        account.name == AccountName("MS_DataCollectorInternalUser", database: "msdb") && !account.canSignIn
    }

    func alternatives(on object: AccessObject, for kind: AccessRisk.Kind) -> Set<String> {
        switch kind {
        case .canBecomeAdministrator: Takeovers.words(on: object).union(object.level == .database ? ["TAKE OWNERSHIP"] : [])
        // See `starts`.
        case .runsPrograms: object.database == "master" ? ["EXECUTE", "CONTROL"] : []
        case .administrator, .changesAccounts, .reachesFiles, .openToEveryone, .passesRowSecurity, .emptyPassword, .neverExpires, .orphaned: []
        }
    }

    // MARK: Grants

    private static func findings(in grant: AccessGrant, programs: Programs) -> [RiskFinding] {
        switch grant.object.level {
        case .server:
            return grant.privileges.compactMap { privilege in kind(onServer: privilege).map { RiskFinding($0, grant, privilege) } }
        case .database: return ofDatabase(grant) + starts(programs, grant)
        case .routine:
            guard grant.object.schema == "sys", let name = grant.object.name, Programs.names.contains(name) else { return [] }
            return starts(programs, grant)
        case .schema, .table, .column, .principal: return []
        }
    }

    private static func kind(onServer privilege: String) -> AccessRisk.Kind? {
        switch privilege {
        // "Identical to sysadmin-members", as the page puts it
        // (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/server-level-roles).
        case "CONTROL SERVER": .administrator
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-server-permissions-transact-sql
        case "IMPERSONATE ANY LOGIN": .canBecomeAdministrator
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-login-transact-sql#permissions
        case "ALTER ANY LOGIN": .changesAccounts
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/bulk-insert-transact-sql#permissions
        case "ADMINISTER BULK OPERATIONS": .reachesFiles
        // Such code runs as the account of the service, and the two are
        // "identical" for security
        // (https://learn.microsoft.com/en-us/sql/relational-databases/clr-integration/security/clr-integration-code-access-security).
        case "UNSAFE ASSEMBLY", "EXTERNAL ACCESS ASSEMBLY": .runsPrograms
        default: nil
        }
    }

    /// The first gives a command to Windows, and the second makes any object
    /// of OLE in the server
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-cmdshell-transact-sql#permissions,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-oacreate-transact-sql#permissions).
    private enum Programs {
        case there, switchedOff
        /// A server on Linux has neither.
        case absent

        static let names: Set<String> = ["xp_cmdshell", "sp_OACreate"]
    }

    /// By a grant on one of them, or on all of `master`, where they are.
    private static func starts(_ programs: Programs, _ grant: AccessGrant) -> [RiskFinding] {
        guard programs != .absent, grant.object.database == "master",
              let privilege = grant.privileges.first(where: { $0 == "EXECUTE" || $0 == "CONTROL" }) else { return [] }
        var finding = RiskFinding(.runsPrograms, grant, privilege)
        finding.isSwitchedOff = programs == .switchedOff
        return [finding]
    }

    private static func ofDatabase(_ grant: AccessGrant) -> [RiskFinding] {
        let place = grant.object.place
        return grant.privileges.compactMap { privilege -> RiskFinding? in
            switch privilege {
            // `db_owner` holds it, and `dbo` owns the database.
            case "CONTROL": RiskFinding(.administrator, grant, privilege, reach: place)
            // The new owner of the database is its `dbo`
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-authorization-transact-sql#permissions).
            case "TAKE OWNERSHIP": RiskFinding(.canBecomeAdministrator, grant, privilege, reach: place)
            // Scripts in R and Python are programs of the server's computer
            // (https://learn.microsoft.com/en-us/sql/machine-learning/security/user-permission).
            case "EXECUTE ANY EXTERNAL SCRIPT", "EXECUTE EXTERNAL SCRIPT": RiskFinding(.runsPrograms, grant, privilege)
            // Enough to change a policy or to switch it off. To make or drop
            // one takes ALTER on its schema too
            // (https://learn.microsoft.com/en-us/sql/relational-databases/security/row-level-security#permissions).
            case "ALTER ANY SECURITY POLICY": RiskFinding(.passesRowSecurity, grant, privilege, reach: place)
            default: nil
            }
        }
    }

    // MARK: Roles

    /// The first is to be treated "as equivalent to the sysadmin role". The
    /// members of the others "can potentially elevate their privileges"
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/server-level-roles,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/database-level-roles).
    /// None of the permissions that these roles are listed with says so.
    ///
    /// The second page says of three roles of `msdb` that they lead to
    /// `sysadmin`: they change what the server or its agent runs.
    private static func roles(_ facts: RiskFacts) -> [RiskFinding] {
        func findings(_ names: [String], in database: String? = nil, reach: AccessObject = .server) -> [RiskFinding] {
            names.map { AccountName($0, database: database) }.filter(facts.joined.contains).map {
                RiskFinding(.canBecomeAdministrator, membersOf: $0, word: database == nil ? "SERVER ROLE" : "ROLE", reach: reach)
            }
        }
        let ofServer = findings(["securityadmin", "bulkadmin", "##MS_DatabaseManager##"])
        guard let database = facts.scope.database else { return ofServer }
        return ofServer + findings(["db_securityadmin", "db_ddladmin"], in: database, reach: AccessObject(.database, database: database))
            + (database == "msdb" ? findings(["db_ssisadmin", "dc_admin", "db_datawriter"], in: database) : [])
    }

    /// An administrator of a TRUSTWORTHY database that belongs to one of the
    /// server can run code as that owner
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/trustworthy-database-property).
    /// The object is the database; no privilege is behind it.
    ///
    /// `msdb` is one on every server, so it counts only where its
    /// administrators are known. Of another database they are not, and its
    /// `db_owner` stands for them.
    private static func trusted(_ facts: RiskFacts, administrators: [AccountName]) -> [RiskFinding] {
        facts.held.trustedDatabases.filter { $0.isOwnerAdministrator == true }.map(\.name).flatMap { name -> [RiskFinding] in
            let holders = name == facts.scope.database ? administrators
                : name == "msdb" ? [] : [AccountName("db_owner", database: name)]
            return holders.map { RiskFinding(kind: .canBecomeAdministrator, holder: $0, object: AccessObject(.database, database: name)) }
        }
    }

    // MARK: Everybody

    /// What `public` holds from the installation on: seeing the names of the
    /// databases
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-databases-transact-sql#permissions),
    /// entering a database it has a user in
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/database-level-roles),
    /// and what a client of Always Encrypted asks for
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/encryption/always-encrypted-database-engine),
    /// which Azure SQL Database does not give.
    private static func installed(on product: AccessScope.Product) -> Set<String> {
        let usual: Set<String> = ["VIEW ANY DATABASE", "CONNECT"]
        guard product == .sqlServer else { return usual }
        return usual.union(["VIEW ANY COLUMN MASTER KEY DEFINITION", "VIEW ANY COLUMN ENCRYPTION KEY DEFINITION"])
    }

    /// `guest` cannot be shut out of these, so it needs no look there
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/policy-based-management/guest-permissions-on-user-databases).
    private static let openToGuests: Set<String> = ["master", "tempdb", "msdb"]

    /// Whoever has no user in a database comes in as `guest`, if that one may
    /// connect, so what it holds is everybody's, and so is what a role holds
    /// that it is in.
    private static func openToAll(_ grants: [HeldGrant], _ facts: RiskFacts) -> [RiskFinding] {
        let guest = AccountName("guest", database: facts.scope.database)
        let mayConnect = (facts.grants[guest] ?? []).contains {
            $0.grant.kind == .granted && $0.grant.object.level == .database && $0.grant.privileges.contains("CONNECT")
        }
        let installed = self.installed(on: facts.scope.product)
        let isOpen = mayConnect || openToGuests.contains(facts.scope.database ?? "")
        let roles = isOpen ? facts.resolver.roles(of: guest).map(\.name).filter { !$0.isEveryone } : []
        let ofRoles = roles.filter { role in facts.grants[role]?.contains { $0.grant.kind != .denied } == true }.map { role -> RiskFinding in
            var finding = RiskFinding(.openToEveryone, membersOf: role, reach: AccessObject(.database, database: role.database))
            finding.holder = guest
            finding.holder.isEveryone = true
            return finding
        }
        return ofRoles + grants.compactMap { given -> HeldGrant? in
            let usual: Set<String>
            var held = given, holder = given.grant.holder
            if holder.isEveryone {
                usual = installed
            } else if holder.name == "guest", let database = holder.database, openToGuests.contains(database) || mayConnect {
                usual = openToGuests.contains(database) ? ["CONNECT"] : []
                holder.isEveryone = true
            } else {
                return nil
            }
            held.grant.holder = holder
            held.grant.privileges.removeAll(where: usual.contains)
            return held.grant.privileges.isEmpty ? nil : held
        }.addingCounts().map { RiskFinding(.openToEveryone, $0, reach: $0.grant.object.place) }
    }
}

/// Finds who can act as an administrator, or can enter a role that is one or
/// that leads there, also over several steps: who may impersonate somebody that
/// may impersonate `sa` gets there too.
private struct Takeovers {
    private let takers: [AccountName: [AccessGrant]]
    /// Who may alter each role of a database, or of the server under nil, but
    /// the fixed ones.
    private let takersOfRoles: [String?: [AccessGrant]]
    private let madeRoles: Set<AccountName>
    private let members: [AccountName: [RoleMembership]]

    /// `db_securityadmin` is not among those who may alter each role: it is
    /// found by its name.
    init(_ grants: [AccessGrant], _ facts: RiskFacts) {
        let roles = Dictionary(grouping: facts.listing.accounts.filter { $0.kind == .role }, by: \.isPermanent).mapValues { Set($0.map(\.name)) }
        let fixedRoles = roles[true] ?? []
        madeRoles = roles[false] ?? []
        let taking = grants.filter { Self.privilege(in: $0) != nil }
        takers = Dictionary(grouping: taking.filter { $0.object.level == .principal }) {
            AccountName($0.object.name ?? "", database: $0.object.database)
        }
        let onPlaces = taking.filter { $0.object.level != .principal && !fixedRoles.contains($0.holder) }
        takersOfRoles = Dictionary(grouping: onPlaces, by: \.object.database)
        members = Dictionary(grouping: facts.memberships, by: \.role)
    }

    /// IMPERSONATE on a login or a user, which CONTROL includes
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-server-principal-permissions-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-database-principal-permissions-transact-sql).
    /// ALTER on a user changes its default schema and language alone
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-user-transact-sql#permissions).
    /// Who may alter a role can add itself to it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-role-transact-sql#permissions),
    /// and so can its owner. ALTER ANY ROLE, which ALTER on the database
    /// includes, does it for each role that is not fixed, and ALTER ANY SERVER
    /// ROLE for those of the server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-database-permissions-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-server-role-transact-sql#permissions).
    static func words(on object: AccessObject) -> Set<String> {
        switch object.level {
        case .server: ["ALTER ANY SERVER ROLE"]
        case .database: ["ALTER ANY ROLE", "ALTER", "CONTROL"]
        case .principal where object.classWord?.hasSuffix("ROLE") == true: ["ALTER", "CONTROL", "TAKE OWNERSHIP"]
        case .principal: ["IMPERSONATE", "CONTROL"]
        case .schema, .table, .column, .routine: []
        }
    }

    private static func privilege(in grant: AccessGrant) -> String? {
        let words = self.words(on: grant.object)
        return grant.privileges.first(where: words.contains)
    }

    /// Each account and role is looked at once, and so are those who may alter
    /// each role of one place.
    ///
    /// - Parameter administrators: with the roles whose members can become one.
    func findings(from administrators: [AccountName], reach: AccessObject) -> [RiskFinding] {
        var found: [RiskFinding] = []
        var seen = Set(administrators)
        var queue = Array(seen), position = 0
        var places: Set<String?> = []
        while position < queue.count {
            let name = queue[position]
            position += 1
            var grants = takers[name] ?? []
            if madeRoles.contains(name), places.insert(name.database).inserted { grants += takersOfRoles[name.database] ?? [] }
            found += grants.map { RiskFinding(.canBecomeAdministrator, $0, Self.privilege(in: $0), reach: reach) }
            // What everybody can do is one finding, and says it of all.
            for next in (members[name] ?? []).map(\.member) + grants.map(\.holder) where !next.isEveryone && seen.insert(next).inserted {
                queue.append(next)
            }
        }
        return found
    }
}
