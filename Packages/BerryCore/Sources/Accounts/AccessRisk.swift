import BerryDriverKit

/// A privilege or a setting of an account that reaches further than its name
/// says, or that leaves the account open.
public struct AccessRisk: Sendable, Identifiable, Equatable {
    /// In the order in which a person should look at them.
    public enum Kind: Int, Sendable, CaseIterable, Comparable {
        case administrator, canBecomeAdministrator, changesAccounts, reachesFiles, runsPrograms
        case openToEveryone, passesRowSecurity, emptyPassword, neverExpires, orphaned

        public static func < (one: Kind, other: Kind) -> Bool { one.rawValue < other.rawValue }
    }

    /// Whom one risk is about.
    public enum Holder: Sendable, Equatable {
        case account
        /// Every account there is.
        case everyone
        /// A role with so many members that they are not listed. Those for whom
        /// it is active are one entry and the others another. They are counted
        /// without those that are administrators anyway, and what the role
        /// itself can do, if somebody signs in as it, is an entry of its own.
        case role(members: Int)
        /// In no list of accounts, so who uses it is not known: an application
        /// role, or a user or a role of a database that was not read.
        case unlisted
    }

    public struct ID: Sendable, Hashable {
        let kind: Kind
        let account: AccountName
        let privilege: String?
        let object: AccessObject?
        let reach: AccessObject?
        /// For the members of a role that are counted: whether it is active for
        /// them.
        let isActiveForMembers: Bool?
    }

    /// How many objects of the level of `object` it is about, where the server
    /// counted them.
    public struct Counted: Sendable, Equatable {
        public let count: Int
        /// The first of them by name. For columns, their table.
        public let example: String?
    }

    public let kind: Kind
    public let account: AccountName
    public let holder: Holder
    /// How the account comes to it, with the holder of the privilege last.
    /// Empty for its own.
    public let path: [AccountName]
    /// False when it takes a `SET ROLE` first, or a GRANT of the role, which the
    /// account may give itself.
    public let isActive: Bool
    public let privilege: String?
    /// What the privilege is on. Without one it is the role whose members the
    /// server gives more than its list of permissions says, or the database
    /// whose code the server trusts.
    public let object: AccessObject?
    /// What the account gets power over: the server, or one database.
    public let reach: AccessObject
    /// The settings of the server keep it from working at present. Whoever may
    /// change them can switch it on.
    public let isSwitchedOff: Bool
    /// Made and kept by the provider of a managed server.
    public let isProviders: Bool
    /// Nil where `object` is the one that the privilege is on.
    public internal(set) var counted: Counted?
    /// It comes with owning `object`, and no grant says so.
    public internal(set) var isOwned = false
    /// Those that `Holder.role` counts, to find the role by one of them.
    package internal(set) var members: [AccountName] = []

    /// It works only where the setting `external scripts enabled` of SQL Server
    /// is on, which it is not by default. The review does not read it
    /// (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/external-scripts-enabled-server-configuration-option).
    public var needsExternalScripts: Bool { kind == .runsPrograms && privilege?.hasSuffix("EXTERNAL SCRIPT") == true }

    /// An administrator is one once, by whatever privilege.
    public var id: ID {
        let ofMembers: Bool? = if case .role = holder { isActive } else { nil }
        return kind == .administrator
            ? ID(kind: kind, account: account, privilege: nil, object: nil, reach: reach, isActiveForMembers: ofMembers)
            : ID(kind: kind, account: account, privilege: privilege, object: object, reach: nil, isActiveForMembers: ofMembers)
    }
}

/// What a rule found: `holder` has it, and so have the members of `holder`,
/// whom `AccessReview` looks up.
struct RiskFinding: Sendable, Equatable {
    var kind: AccessRisk.Kind
    var holder: AccountName
    var privilege: String?
    var object: AccessObject?
    /// `server`, or the database in which alone it gives power.
    var reach = AccessObject.server
    /// False for what a member of the holder only has after `SET ROLE`: an
    /// attribute of a PostgreSQL role.
    var isInherited = true
    var isSwitchedOff = false
    /// False for what `holder` itself only has after `SET ROLE`.
    var isActive = true
    var counted: AccessRisk.Counted?
    var isOwned = false
}

extension RiskFinding {
    init(_ kind: AccessRisk.Kind, _ grant: AccessGrant, _ privilege: String?, reach: AccessObject = .server) {
        self.init(kind: kind, holder: grant.holder, privilege: privilege, object: grant.object, reach: reach, isOwned: grant.kind == .owned)
    }

    init(_ kind: AccessRisk.Kind, _ held: HeldGrant, reach: AccessObject) {
        self.init(kind, held.grant, held.grant.privileges.joined(separator: ", "), reach: reach)
        counted = held.count.map { AccessRisk.Counted(count: $0, example: held.example) }
    }

    /// For what no grant says: the documentation gives it to who is in `role`.
    init(_ kind: AccessRisk.Kind, membersOf role: AccountName, word: String = "ROLE", reach: AccessObject = .server) {
        let object = AccessObject(.principal, database: role.database, name: role.name, classWord: word)
        self.init(kind: kind, holder: role, object: object, reach: reach)
    }
}

extension [HeldGrant] {
    /// One for each holder, object and list of privileges. The server counts
    /// some of them in several rows, each about other objects: by their owner,
    /// or by whether the holder may pass the privilege on.
    func addingCounts() -> [HeldGrant] {
        var sums: [HeldGrant] = []
        var places: [AccessGrant: Int] = [:]
        for held in self {
            var key = held.grant
            (key.isGrantable, key.grantor) = (false, nil)
            guard let place = places[key] else {
                places[key] = sums.count
                sums.append(held)
                continue
            }
            guard let count = held.count, let sum = sums[place].count else { continue }
            sums[place].count = sum + count
            sums[place].example = [sums[place].example, held.example].compactMap(\.self).min()
        }
        return sums
    }
}

extension AccessObject {
    /// The database that it is or is in, or the server.
    var place: AccessObject { database.map { AccessObject(.database, database: $0) } ?? .server }
}

/// What the rules weigh.
struct RiskFacts: Sendable {
    let listing: AccountListing
    /// With the roles that an account may grant to itself, as ones that are
    /// not active.
    let memberships: [RoleMembership]
    let held: HeldAccess
    let rules: AccessRules
    /// Those that nothing limits.
    let administrators: Set<AccountName>
    let grants: [AccountName: [HeldGrant]]
    let resolver: AccessResolver
    /// The roles that somebody is in. A fixed role without members, or one
    /// that this version of the server does not have, gives nobody anything.
    let joined: Set<AccountName>

    var scope: AccessScope { listing.scope }

    init(listing: AccountListing, memberships: [RoleMembership], held: HeldAccess, rules: AccessRules) {
        self.listing = listing
        self.held = held
        self.rules = rules
        grants = Dictionary(grouping: held.grants, by: \.grant.holder)
        // One that a restriction limits cannot do everything.
        let denials = rules.denials == .ownServerGrant ? held.grants.map(\.grant).filter { $0.kind == .denied } : []
        let limited = denials.filter { MySQLRiskRules.limits($0, on: listing.scope.product) }.map(\.holder)
        administrators = Set(listing.accounts.filter(\.isAdministrator).map(\.name)).subtracting(limited)
        let withoutSetRole = memberships.filter { $0.isGrantable && $0.allowsSetRole == false }
        self.memberships = memberships + Self.toGrantItself(held.grantableRoles + withoutSetRole, administrators: administrators)
        joined = Set(self.memberships.map(\.role))
        resolver = AccessResolver(scope: listing.scope, rules: rules, accounts: listing.accounts, memberships: self.memberships)
    }
}

extension RiskFacts {
    /// "Any user who has ADMIN OPTION on a role can grant membership in that
    /// role", to itself with INHERIT or SET as well
    /// (https://www.postgresql.org/docs/16/role-attributes.html). Only a
    /// superuser may grant the role of one (`check_role_membership_authorization`
    /// in https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/user.c).
    private static func toGrantItself(_ roles: [RoleMembership], administrators: Set<AccountName>) -> [RoleMembership] {
        roles.filter { !administrators.contains($0.role) }.map { RoleMembership($0.member, in: $0.role, isActive: false, isGrantable: true) }
    }
}

/// The rules of one engine about privileges. Those about signing in and about
/// `AccountInfo.isAdministrator` are the same for all, in `AccessReview`.
protocol RiskRules: Sendable {
    /// The kinds that `findings` looks for. Any other one about privileges is
    /// shown as not checked.
    var kinds: Set<AccessRisk.Kind> { get }
    /// Each about the account or role that holds the privilege itself. It goes
    /// through the grants once and looks others up in `facts`: a server can
    /// have 10,000 accounts and 50,000 grants.
    func findings(_ facts: RiskFacts) -> [RiskFinding]
    /// Whether the provider of a managed server made `account`, by a name that
    /// its documentation gives.
    func isProviders(_ account: AccountName) -> Bool
    /// Whether the server made `account` for its own work and lets nobody sign
    /// in to it. What it holds is then no risk. An account that a person locked
    /// is none of these: it can be unlocked.
    func isInternal(_ account: AccountInfo) -> Bool
    /// The privileges on `object` that lead to `kind` as well, so that one who
    /// has two of them still gets there without the other.
    func alternatives(on object: AccessObject, for kind: AccessRisk.Kind) -> Set<String>
}

extension RiskRules {
    func isProviders(_ account: AccountName) -> Bool { false }
    func isInternal(_ account: AccountInfo) -> Bool { false }
    func alternatives(on object: AccessObject, for kind: AccessRisk.Kind) -> Set<String> { [] }
}

extension AccessScope.Product {
    /// Nil for an engine without rules of its own.
    var riskRules: (any RiskRules)? {
        switch self {
        case .postgres(let version): PostgresRiskRules(version: version)
        case .mysql, .mariadb: MySQLRiskRules()
        case .sqlServer, .azureSQLDatabase: SQLServerRiskRules()
        }
    }
}
