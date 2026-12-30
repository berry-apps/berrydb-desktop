import BerryDriverKit

/// The rules of MySQL and MariaDB. The two share most names of privileges, and
/// a name that a server does not have is in none of its grants.
struct MySQLRiskRules: RiskRules {
    let kinds: Set<AccessRisk.Kind> = [
        .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone,
    ]

    /// What makes an account an administrator, as `accounts` of the dialect
    /// asks for it.
    private static let ofAdministrator: Set<String> = ["SUPER", "CREATE USER", "SELECT", "INSERT", "UPDATE", "DELETE"]

    /// Whether an administrator with `denial` is none any more. A partial
    /// revoke takes back what its holder has. DENY of MariaDB can name any
    /// privilege on any database, also one that an administrator does without.
    static func limits(_ denial: AccessGrant, on product: AccessScope.Product) -> Bool {
        guard product == .mariadb else { return true }
        let object = denial.object, isOnMySQL = object.level == .database && object.database == "mysql"
        return (object.level == .server || isOnMySQL) && !ofAdministrator.isDisjoint(with: denial.privileges)
    }

    /// Whether a grant on `object` also reaches other accounts than its
    /// holder: one to an empty name every account, and one to a name at `%`
    /// the same name at another host. The server looks up what is granted
    /// below the whole server by name and host
    /// (https://dev.mysql.com/doc/refman/8.4/en/request-access.html).
    static func isSharedByName(_ object: AccessObject, on product: AccessScope.Product) -> Bool {
        switch product {
        case .mysql, .mariadb: object.level != .server
        case .postgres, .sqlServer, .azureSQLDatabase: false
        }
    }

    func findings(_ facts: RiskFacts) -> [RiskFinding] {
        let weighing = MySQLWeighing(facts)
        let granted = facts.held.grants.filter { $0.grant.kind == .granted }
            .compactMap(weighing.withoutDenied).map(weighing.withEveryone)
        return granted.map(\.grant).flatMap(weighing.findings) + weighing.byTwoGrants() + weighing.openToEveryone(granted)
    }

    /// Without the `root` of Cloud SQL, whose name every server has.
    ///
    /// - https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/securing-mysql-connections.html
    /// - https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.MySQL.CommonDBATasks.privilege-model.html
    /// - https://docs.cloud.google.com/sql/docs/mysql/users
    /// - https://learn.microsoft.com/en-us/azure/mysql/security/security-how-to-create-users
    private static let providers: Set<String> = [
        "rdsadmin", "rds_superuser_role", "azure_superuser",
        "cloudiamgroup", "cloudsqlapplier", "cloudsqlexport", "cloudsqlimport", "cloudsqlml", "cloudsqlobservabilityadmin", "cloudsqloneshot",
        "cloudsqlreadonly", "cloudsqlreplica", "cloudsqlreplicaindex", "cloudsqlsuperuser",
    ]

    func isProviders(_ account: AccountName) -> Bool { Self.providers.contains(account.name) }

    /// `mysql.session` has SUPER and SYSTEM_USER from the installation on, and
    /// is locked like the others of its kind
    /// (https://github.com/mysql/mysql-server/blob/8.4/scripts/mysql_system_users.sql).
    func isInternal(_ account: AccountInfo) -> Bool { account.isSystem && !account.canSignIn }
}

/// What a grant is worth on one server.
private struct MySQLWeighing {
    /// Whoever writes to one of these gives rights to an account
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant-tables.html,
    /// https://mariadb.com/kb/en/the-mysql-database-tables/).
    private static let grantTables: Set<String> = [
        "user", "global_priv", "global_grants", "db", "tables_priv", "columns_priv", "role_edges", "roles_mapping",
    ]
    /// The server loads the libraries that these name
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-function-loadable.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/install-plugin.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/install-component.html).
    private static let libraryTables: Set<String> = ["func", "plugin", "component"]

    /// It is what makes a system account, which only another one can change
    /// (https://dev.mysql.com/doc/refman/8.4/en/account-categories.html).
    /// MariaDB, and MySQL before 8.0.16, do not have it, so that every account
    /// can be changed there.
    private static let systemUser = "SYSTEM_USER"

    private let facts: RiskFacts
    /// Of the privileges on the whole server, what a partial revoke takes back
    /// for `mysql`
    /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html), or a
    /// DENY. One of MariaDB on a pattern does not count: another grant can fit
    /// `mysql` better, and then the server does not look at it.
    private let takenBack: [AccountName: Set<String>]
    /// What MariaDB denies on the whole server, which no grant outweighs
    /// (https://mariadb.com/docs/server/reference/sql-statements/account-management-sql-statements/deny).
    private let deniedOnServer: [AccountName: Set<String>]
    /// What MariaDB denies to PUBLIC on `mysql`. Nobody has it there, whatever
    /// the grant (observed on 13.1.2). A partial revoke of MySQL limits its
    /// own holder alone, also when that is a role that everybody has.
    private let deniedToAll: Set<String>
    /// Each administrator with the members of its role, also one that a partial
    /// revoke limits. Unprotected when one of them does not hold SYSTEM_USER
    /// itself: a role with that privilege does not protect its members. On
    /// 8.4, CREATE USER alone changed the password of an account that had
    /// SYSTEM_USER by its default role.
    private let administrators: [(names: Set<AccountName>, isUnprotected: Bool)]
    private let reachesOthers: Set<String>
    private let changesAccounts: Set<String>
    /// The roles that everybody has and the roles in those, each with the one
    /// that everybody has and whether it is active in it.
    private let everyones: [AccountName: [(role: AccountName, isActive: Bool)]]

    init(_ facts: RiskFacts) {
        self.facts = facts
        let scope = facts.scope
        let takenBack = facts.grants.mapValues { Self.denied($0) { $0.level == .database && $0.database == "mysql" } }
        self.takenBack = takenBack
        deniedToAll = scope.product == .mariadb ? Set(scope.everyone.flatMap { takenBack[$0] ?? [] }) : []
        deniedOnServer = facts.grants.mapValues { Self.denied($0) { $0.level == .server } }

        administrators = facts.listing.accounts.filter(\.isAdministrator).map { account -> (names: Set<AccountName>, isUnprotected: Bool) in
            let members: [AccountName] = facts.resolver.members(of: account.name).map(\.name)
            let names = Set([account.name] + members)
            return (names, names.contains { !Self.holds(Self.systemUser, facts.grants[$0] ?? []) })
        }

        let superPowers = Self.superPowers(facts)
        // CREATE USER changes the password of an account
        // (https://dev.mysql.com/doc/refman/8.4/en/account-categories.html,
        // https://mariadb.com/kb/en/alter-user/). ROLE_ADMIN grants every role
        // and every account like one, with the same limit for system accounts
        // (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-roles,
        // https://dev.mysql.com/doc/refman/8.4/en/roles.html).
        // The others make a view or a routine that runs with the rights of any
        // account
        // (https://dev.mysql.com/doc/refman/8.4/en/stored-objects-security.html,
        // https://dev.mysql.com/doc/refman/8.0/en/privileges-provided.html#priv_set-user-id,
        // https://mariadb.com/kb/en/grant/).
        reachesOthers = Set(["CREATE USER", "ROLE_ADMIN", "SET_ANY_DEFINER", "SET_USER_ID", "SET USER"])
            .union(superPowers.setsDefiner ? ["SUPER"] : [])
        changesAccounts = Set(["CREATE USER", "ROLE_ADMIN"]).union(superPowers.grantsRoles ? ["SUPER"] : [])

        var everyones: [AccountName: [(role: AccountName, isActive: Bool)]] = [:]
        for role in scope.everyone {
            everyones[role, default: []].append((role, true))
            for inner in facts.resolver.roles(of: role) { everyones[inner.name, default: []].append((role, inner.isActive)) }
        }
        self.everyones = everyones
    }

    /// SUPER stands for other privileges as well: on MySQL for those to name
    /// any definer and, from 8.0 on, to grant roles
    /// (https://dev.mysql.com/doc/refman/8.4/en/privileges-provided.html#priv_super),
    /// on MariaDB before 11.0 for SET USER (https://mariadb.com/kb/en/grant/).
    /// A server that does not tell its version is taken for one where it does.
    private static func superPowers(_ facts: RiskFacts) -> (setsDefiner: Bool, grantsRoles: Bool) {
        let release = MySQLVersion.release(facts.held.version)
        let major = release.flatMap { Int($0.prefix { $0 != "." }) }
        if facts.scope.product == .mariadb { return (major.map { $0 < 11 } ?? true, false) }
        return (true, major.map { $0 >= 8 } ?? true)
    }

    /// The privileges that are denied on the objects of `isMeant`.
    private static func denied(_ grants: [HeldGrant], on isMeant: (AccessObject) -> Bool) -> Set<String> {
        var privileges: Set<String> = []
        for held in grants where held.grant.kind == .denied && isMeant(held.grant.object) { privileges.formUnion(held.grant.privileges) }
        return privileges
    }

    private static func holds(_ privilege: String, _ grants: [HeldGrant]) -> Bool {
        grants.contains { $0.grant.kind == .granted && $0.grant.privileges.contains(privilege) }
    }

    /// Whether there is an administrator for `account` to become. It is none
    /// for itself, nor is a role that it is in.
    private func isAdministratorInReach(of account: AccountName, asSystemUser: Bool) -> Bool {
        administrators.contains { ($0.isUnprotected || asSystemUser) && !$0.names.contains(account) }
    }

    // MARK: One grant

    /// Without what is denied to everybody, and of a grant on the server what
    /// is denied to its holder. Nil when nothing is left.
    ///
    /// A denial to the holder does not hold for the other accounts that the
    /// grant reaches (observed on 13.1.2), so the grant stays. A member of a
    /// role can be denied what the role has: that is still found for it, which
    /// is too much and not too little.
    func withoutDenied(_ given: HeldGrant) -> HeldGrant? {
        let own = MySQLRiskRules.isSharedByName(given.grant.object, on: facts.scope.product) ? [] : [given.grant.holder]
        let denied = (own + facts.scope.everyone).reduce(into: Set<String>()) { $0.formUnion(deniedOnServer[$1] ?? []) }
        guard !denied.isDisjoint(with: given.grant.privileges) else { return given }
        var held = given
        held.grant.privileges.removeAll(where: denied.contains)
        return held.grant.privileges.isEmpty ? nil : held
    }

    /// Granted to an empty name, a right on a database holds for every account
    /// (`acl_get` in
    /// https://github.com/mysql/mysql-server/blob/8.4/sql/auth/sql_auth_cache.cc
    /// and https://github.com/MariaDB/server/blob/11.8/sql/sql_acl.cc).
    func withEveryone(_ given: HeldGrant) -> HeldGrant {
        var held = given
        if held.grant.holder.name.isEmpty, held.grant.object.level == .database { held.grant.holder.isEveryone = true }
        return held
    }

    func findings(_ grant: AccessGrant) -> [RiskFinding] {
        grant.privileges.flatMap { privilege in kinds(privilege, grant).map { RiskFinding($0, grant, privilege) } }
    }

    private func kinds(_ privilege: String, _ grant: AccessGrant) -> [AccessRisk.Kind] {
        var kinds: [AccessRisk.Kind] = []
        switch privilege {
        case "INSERT", "UPDATE":
            // https://dev.mysql.com/doc/refman/8.4/en/privileges-provided.html#privileges-provided-guidelines
            if reaches(Self.grantTables, privilege, grant) { kinds.append(.canBecomeAdministrator) }
            if privilege == "INSERT", reaches(Self.libraryTables, privilege, grant) { kinds.append(.runsPrograms) }
        case "FILE":
            // https://dev.mysql.com/doc/refman/8.4/en/privileges-provided.html#priv_file
            kinds.append(.reachesFiles)
        case "PROXY":
            // The holder can act as the other account, where the way it signs
            // in or `check_proxy_users` allows that. An empty name is every
            // account (https://dev.mysql.com/doc/refman/8.4/en/proxy-users.html).
            let other = grant.object.name ?? ""
            let isAdministrator = administrators.contains { administrator in
                !administrator.names.contains(grant.holder)
                    && (other.isEmpty || other.hasPrefix("@") || administrator.names.contains { $0.text == other })
            }
            if isAdministrator { kinds.append(.canBecomeAdministrator) }
        default:
            if reachesOthers.contains(privilege), isAdministratorInReach(of: grant.holder, asSystemUser: false) {
                kinds.append(.canBecomeAdministrator)
            }
            if changesAccounts.contains(privilege) { kinds.append(.changesAccounts) }
        }
        return kinds
    }

    /// Whether the grant is one on `tables` of the database `mysql`.
    private func reaches(_ tables: Set<String>, _ privilege: String, _ grant: AccessGrant) -> Bool {
        let object = grant.object
        guard !deniedToAll.contains(privilege) else { return false }
        return switch object.level {
        case .server: takenBack[grant.holder]?.contains(privilege) != true
        case .database: facts.scope.covers(object.database ?? "", database: "mysql")
        case .table, .column: object.database == "mysql" && object.name.map(tables.contains) == true
        case .schema, .routine, .principal: false
        }
    }

    // MARK: Two grants

    /// To reach an administrator that is a system account, one has to be a
    /// system account as well. The two privileges can come from two places,
    /// such as a role and the account itself.
    func byTwoGrants() -> [RiskFinding] {
        let system = holders(of: Self.systemUser).filter {
            !isAdministratorInReach(of: $0.key, asSystemUser: false) && isAdministratorInReach(of: $0.key, asSystemUser: true)
        }
        return reachesOthers.sorted().flatMap { privilege -> [RiskFinding] in
            let having = holders(of: privilege)
            let byEveryone = having.contains { $0.key.isEveryone } ? facts.scope.everyoneIsActive : nil
            var both: [AccountName: Bool] = [:]
            for (name, isActive) in system {
                if let other = having[name] ?? byEveryone { both[name] = isActive && other }
            }
            // A role that has both is the one to name, and not each member.
            return both.filter { name, isActive in
                !facts.resolver.roles(of: name).contains { both[$0.name] != nil && ($0.isActive || !isActive) }
            }.map { name, isActive in
                RiskFinding(kind: .canBecomeAdministrator, holder: name, privilege: privilege, object: .server, isActive: isActive)
            }
        }
    }

    /// Those with `privilege`, by themselves or by a role, and whether it is
    /// active.
    private func holders(of privilege: String) -> [AccountName: Bool] {
        let found = facts.grants.filter { Self.holds(privilege, $0.value) }.keys.flatMap { holder -> [(AccountName, Bool)] in
            [(holder, true)] + facts.resolver.members(of: holder).map { ($0.name, $0.isActive) }
        }
        return Dictionary(found, uniquingKeysWith: { $0 || $1 })
    }

    // MARK: Everyone

    /// An account with an empty name lets anybody in who gives a name that has
    /// no account
    /// (https://dev.mysql.com/doc/refman/8.4/en/connection-access.html,
    /// https://mariadb.com/kb/en/create-user/#anonymous-accounts). Of what is
    /// granted to everybody, all that one role has on one object is one entry.
    /// Of objects that are counted each privilege is one: two of them need not
    /// be on the same tables.
    func openToEveryone(_ granted: [HeldGrant]) -> [RiskFinding] {
        let nameless = facts.listing.accounts.filter { $0.name.name.isEmpty && $0.canSignIn }
        let open = granted.filter { $0.grant.holder.isEveryone || everyones[$0.grant.holder] != nil }
        let named = AccessGrant.gathered(open.filter { $0.count == nil }.map(\.grant)).map { HeldGrant($0) }
        return nameless.map { RiskFinding(kind: .openToEveryone, holder: $0.name) }
            + (named + open.filter { $0.count != nil }.addingCounts()).flatMap { held -> [RiskFinding] in
                let holder = held.grant.holder
                return (everyones[holder] ?? [(role: holder, isActive: true)]).map { role, isActive in
                    var finding = RiskFinding(.openToEveryone, held, reach: held.grant.object.place)
                    (finding.holder, finding.isActive) = (role, isActive)
                    return finding
                }
            }
    }
}
