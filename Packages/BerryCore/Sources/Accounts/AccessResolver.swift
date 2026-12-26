import BerryDriverKit

/// Something done to the rows of a table.
public enum AccessVerb: Int, Sendable, Hashable, Comparable, CaseIterable {
    case read, insert, update, delete

    public static func < (one: AccessVerb, other: AccessVerb) -> Bool { one.rawValue < other.rawValue }

    /// What a privilege lets its holder do to the rows of the tables it
    /// reaches. The words are those of all engines: none gives one of them
    /// two meanings.
    static func verbs(of privilege: String) -> Set<AccessVerb> {
        switch privilege.uppercased() {
        case "SELECT", "SELECT ALL USER SECURABLES": [.read]
        case "INSERT": [.insert]
        case "UPDATE": [.update]
        case "DELETE", "TRUNCATE": [.delete]
        case "ALL PRIVILEGES", "CONTROL", "CONTROL SERVER": Set(allCases)
        default: []
        }
    }
}

/// One way in which an account holds privileges on an object.
public struct AccessEntry: Sendable, Hashable {
    public let grant: AccessGrant
    /// The principals that lead from the account to the holder, which is the
    /// last one. Empty for a privilege of the account's own, and for one that
    /// everybody has.
    public let path: [AccountName]
    /// False when the account has to change to a role with `SET ROLE` first.
    public let isActive: Bool

    /// Open to every account.
    public var isEveryone: Bool { grant.holder.isEveryone }

    /// The roles of `path`: the database user of a SQL Server login is the
    /// login itself, except `guest`, which it shares.
    public var roles: [AccountName] { Self.shownRoles(path) }

    public static func shownRoles(_ path: [AccountName]) -> [AccountName] {
        guard let first = path.firstIndex(where: { $0.database != nil }), first == 0, !path[0].isEveryone,
              path[0].name != "guest" else { return path }
        return Array(path.dropFirst())
    }
}

/// The access of one account to one object.
public struct ObjectAccess: Sendable, Identifiable {
    public let object: AccessObject
    public let entries: [AccessEntry]
    /// The privileges that count, in the engine's words and in alphabetical
    /// order: granted, active and not denied here or further up. Empty for an
    /// owner, whose rights have no list.
    public let effective: [String]
    public let isOwner: Bool
    /// The privilege that is missing on a containing object, which keeps this
    /// one out of reach.
    public let missingGate: AccessGate?

    public var id: AccessObject { object }
}

public struct AccessGate: Sendable, Hashable {
    public let privilege: String
    public let object: AccessObject
}

/// Whether nothing limits an account.
public enum AdministratorAccess: Sendable, Hashable {
    case itself
    /// Through active roles.
    case through([AccountName])
    /// Once it changes to a role with `SET ROLE`.
    case possible([AccountName])

    var isUnlimited: Bool {
        if case .possible = self { return false }
        return true
    }
}

/// What one account can do and why.
public struct AccountAccess: Sendable {
    public let account: AccountInfo
    public let scope: AccessScope
    public let administrator: AdministratorAccess?
    /// The user a SQL Server login has in the database of `scope`.
    public let databaseUser: AccountName?
    /// The roles the account is in, each with the path to it.
    public let roles: [MembershipPath]
    /// Who is in the account, when it is a role.
    public let members: [MembershipPath]
    public let objects: [ObjectAccess]
}

/// A role or a member and how it is reached, itself included.
public struct MembershipPath: Sendable, Hashable {
    public let path: [AccountName]
    public let isActive: Bool
    public var name: AccountName { path[path.count - 1] }
}

/// What one account can do to one table.
public struct TableAccess: Sendable, Identifiable {
    public let account: AccountInfo
    public let administrator: AdministratorAccess?
    public let verbs: Set<AccessVerb>
    /// Only on some columns.
    public let columnVerbs: Set<AccessVerb>
    /// The entries behind it, denials included.
    public let entries: [AccessEntry]
    public let missingGate: AccessGate?

    public var id: AccountName { account.name }
}

/// Follows memberships from accounts to the privileges their roles hold.
/// One for all engines; `AccessRules` says where they differ.
public struct AccessResolver: Sendable {
    let scope: AccessScope
    let rules: AccessRules
    private let accounts: [AccountName: AccountInfo]
    private let roles: [AccountName: [RoleMembership]]
    private let members: [AccountName: [RoleMembership]]

    public init(scope: AccessScope, rules: AccessRules, accounts: [AccountInfo], memberships: [RoleMembership]) {
        self.scope = scope
        self.rules = rules
        self.accounts = Dictionary(accounts.map { ($0.name, $0) }) { first, _ in first }
        roles = Dictionary(grouping: memberships, by: \.member)
        members = Dictionary(grouping: memberships, by: \.role)
    }

    // MARK: Memberships

    /// Every role `account` is in, each by the shortest path, one of active
    /// memberships where there is one. A circle, which MariaDB and SQL Server
    /// refuse, would end at the first role met twice.
    func roles(of account: AccountName) -> [MembershipPath] {
        walk(from: account) { name in (roles[name] ?? []).map { ($0.role, $0.isActive) } }
    }

    func members(of role: AccountName) -> [MembershipPath] {
        walk(from: role) { name in (members[name] ?? []).map { ($0.member, $0.isActive) } }
    }

    private func walk(from start: AccountName, _ next: (AccountName) -> [(AccountName, Bool)]) -> [MembershipPath] {
        var found: [MembershipPath] = []
        var seen: Set<AccountName> = [start]
        for onlyActive in [true, false] {
            // The second round starts from all that the first one reached.
            var queue = [MembershipPath(path: [], isActive: true)] + (onlyActive ? [] : found)
            var position = 0
            while position < queue.count {
                let current = queue[position]
                position += 1
                for (name, isActive) in next(current.path.last ?? start) where isActive || !onlyActive {
                    guard seen.insert(name).inserted else { continue }
                    let step = MembershipPath(path: current.path + [name], isActive: current.isActive && isActive)
                    found.append(step)
                    queue.append(step)
                }
            }
        }
        return found
    }

    /// Whose grants count for `account`: its own, its roles' and everybody's.
    public func holders(for account: AccountName) -> [AccountName] {
        var seen: Set<AccountName> = []
        return ([account] + roles(of: account).map(\.name) + scope.everyone + scope.everyone.flatMap { roles(of: $0).map(\.name) })
            .filter { seen.insert($0).inserted }
    }

    private func ways(of account: AccountName) -> [AccountName: MembershipPath] {
        var ways = [account: MembershipPath(path: [], isActive: true)]
        for role in roles(of: account) { ways[role.name] = role }
        for everyone in scope.everyone where ways[everyone] == nil {
            ways[everyone] = MembershipPath(path: [], isActive: true)
            for role in roles(of: everyone) where ways[role.name] == nil { ways[role.name] = role }
        }
        return ways
    }

    // MARK: Access

    public func access(of account: AccountInfo, grants: [AccessGrant]) -> AccountAccess {
        let ways = self.ways(of: account.name)
        let entries = self.entries(of: grants, ways: ways)
        var order: [AccessObject] = []
        var byObject: [AccessObject: [AccessEntry]] = [:]
        for entry in entries {
            if byObject[entry.grant.object] == nil { order.append(entry.grant.object) }
            byObject[entry.grant.object, default: []].append(entry)
        }
        let judge = Judge(rules: rules, scope: scope, entries: entries)
        let administrator = self.administrator(account.name, ways: ways)
        let isUnlimited = administrator?.isUnlimited == true
        let objects = order.map { object in
            let own = byObject[object] ?? []
            let isOwner = own.contains { $0.grant.kind == .owned && $0.isActive }
            return ObjectAccess(
                object: object, entries: own, effective: judge.effective(own, on: object), isOwner: isOwner,
                missingGate: isUnlimited ? nil : judge.missingGate(for: object)
            )
        }
        return AccountAccess(
            account: account, scope: scope, administrator: administrator,
            databaseUser: (roles[account.name] ?? []).map(\.role).first { AccessEntry.shownRoles([$0]).isEmpty },
            roles: roles(of: account.name).filter { !AccessEntry.shownRoles($0.path).isEmpty && !$0.name.isEveryone },
            members: account.kind == .role ? members(of: account.name) : [],
            objects: objects.sorted { Self.isInOrder($0.object, $1.object) }
        )
    }

    /// The accounts of the list that reach `table`, or are kept from it by a
    /// denial or a missing gate alone. Roles are left out: their members are
    /// listed.
    public func access(to table: AccessObject, grants: [AccessGrant]) -> [TableAccess] {
        let byHolder = Dictionary(grouping: grants, by: \.holder)
        return accounts.values.compactMap { account -> TableAccess? in
            guard account.kind != .role else { return nil }
            let ways = self.ways(of: account.name)
            let entries = self.entries(of: ways.keys.flatMap { byHolder[$0] ?? [] }, ways: ways)
            let judge = Judge(rules: rules, scope: scope, entries: entries)
            let reaching = entries.filter { judge.concernsRows($0) }
            let administrator = self.administrator(account.name, ways: ways)
            guard administrator != nil || reaching.contains(where: { $0.grant.kind != .denied }) else { return nil }
            let gate = judge.missingGate(for: table)
            let (verbs, columnVerbs) = judge.verbs(on: table)
            let isUnlimited = administrator?.isUnlimited == true
            return TableAccess(
                account: account, administrator: administrator,
                verbs: isUnlimited ? Set(AccessVerb.allCases) : gate == nil ? verbs : [],
                columnVerbs: isUnlimited || gate != nil ? [] : columnVerbs.subtracting(verbs),
                entries: reaching.sorted { Self.isInOrder($0.grant.object, $1.grant.object) },
                missingGate: isUnlimited ? nil : gate
            )
        }.sorted { $0.account.name.text.localizedStandardCompare($1.account.name.text) == .orderedAscending }
    }

    private func entries(of grants: [AccessGrant], ways: [AccountName: MembershipPath]) -> [AccessEntry] {
        grants.compactMap { grant in
            ways[grant.holder].map { AccessEntry(grant: grant, path: $0.path, isActive: $0.isActive) }
        }
    }

    private func administrator(_ account: AccountName, ways: [AccountName: MembershipPath]) -> AdministratorAccess? {
        if accounts[account]?.isAdministrator == true { return .itself }
        let through = ways.values.filter { !$0.path.isEmpty && accounts[$0.name]?.isAdministrator == true }
        if rules.administratorIsInherited, let way = Self.shortest(through.filter(\.isActive)) { return .through(way.path) }
        return Self.shortest(through).map { .possible($0.path) }
    }

    private static func shortest(_ ways: [MembershipPath]) -> MembershipPath? {
        ways.min { ($0.path.count, $0.name.name) < ($1.path.count, $1.name.name) }
    }

    /// From the whole server down, and by name.
    private static func isInOrder(_ one: AccessObject, _ other: AccessObject) -> Bool {
        func key(_ object: AccessObject) -> [String] {
            [object.database ?? "", object.schema ?? "", object.name ?? "", object.column ?? ""]
        }
        if one.level == .server || other.level == .server { return one.level < other.level }
        if (one.level == .database) != (other.level == .database) { return one.level == .database }
        for (first, second) in zip(key(one), key(other)) where first != second {
            return first.localizedStandardCompare(second) == .orderedAscending
        }
        return one.level < other.level
    }
}

extension AccessObject {
    /// Whether what is held on this object reaches `other`. The database of a
    /// MySQL grant is a pattern, matched before the grants get here.
    func contains(_ other: AccessObject) -> Bool {
        guard level != other.level else { return self == other }
        switch level {
        case .server: return true
        case .database: return other.level != .server && (database == other.database || database == nil)
        case .schema: return other.level > .schema && database == other.database && schema == other.schema
        case .table: return other.level == .column && database == other.database && schema == other.schema && name == other.name
        case .column, .routine: return false
        }
    }
}

/// Weighs the entries of one account against each other.
private struct Judge {
    let rules: AccessRules
    let entries: [AccessEntry]
    /// Entries above the tables and denials: the few that are asked about for
    /// each of thousands of objects.
    private let containing: [AccessEntry]
    private let denials: [AccessEntry]
    private let hasPatterns: Bool

    init(rules: AccessRules, scope: AccessScope, entries: [AccessEntry]) {
        self.rules = rules
        self.entries = entries
        containing = entries.filter { $0.isActive && $0.grant.object.level <= .schema }
        denials = entries.filter { $0.isActive && $0.grant.kind == .denied }
        hasPatterns = switch scope.product {
        case .mysql, .mariadb: true
        default: false
        }
    }

    /// Only the grants that reach the table were read, so a database whose
    /// name is a pattern reaches it too.
    private func reaches(_ object: AccessObject, _ target: AccessObject) -> Bool {
        if hasPatterns, object.level == .database, target.level > .database { return true }
        return object.contains(target)
    }

    func concernsRows(_ entry: AccessEntry) -> Bool {
        if entry.grant.kind == .owned { return rules.owningCovers.contains(entry.grant.object.level) }
        return entry.grant.privileges.contains { !AccessVerb.verbs(of: $0).isEmpty }
    }

    /// A denial counts for everyone but the owner. One on a table does not
    /// reach a grant on its column, a rule SQL Server keeps for the sake of
    /// old applications
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/deny-transact-sql).
    private func isDenied(_ privilege: String, on object: AccessObject) -> Bool {
        denials.contains { denial in
            let place = denial.grant.object
            guard place.contains(object), !(place.level == .table && object.level == .column) else { return false }
            return denial.grant.privileges.contains { $0 == privilege || $0 == "CONTROL" }
        }
    }

    private func isOwned(_ object: AccessObject) -> Bool {
        entries.contains { entry in
            entry.isActive && entry.grant.kind == .owned && (entry.grant.object == object
                || (rules.owningCovers.contains(entry.grant.object.level) && entry.grant.object.contains(object)))
        }
    }

    func effective(_ own: [AccessEntry], on object: AccessObject) -> [String] {
        let granted = own.filter { $0.isActive && $0.grant.kind == .granted }.flatMap(\.grant.privileges)
        guard !denials.isEmpty, !isOwned(object) else { return Set(granted).sorted() }
        return Set(granted).filter { !isDenied($0, on: object) }.sorted()
    }

    func missingGate(for object: AccessObject) -> AccessGate? {
        for (level, privilege) in rules.gates.sorted(by: { $0.key < $1.key }) where level < object.level {
            let gate = AccessObject(level, database: object.database, schema: level == .schema ? object.schema : nil)
            let isOpen = containing.contains { entry in
                guard entry.grant.object.contains(gate) else { return false }
                if entry.grant.kind == .owned { return entry.grant.object == gate }
                return entry.grant.privileges.contains(privilege)
            }
            if !isOpen { return AccessGate(privilege: privilege, object: gate) }
        }
        return nil
    }

    /// What can be done to all of `table`, and to some of its columns.
    func verbs(on table: AccessObject) -> (table: Set<AccessVerb>, columns: Set<AccessVerb>) {
        if isOwned(table) { return (Set(AccessVerb.allCases), []) }
        var whole: Set<AccessVerb> = [], columns: Set<AccessVerb> = []
        for entry in entries where entry.isActive && entry.grant.kind == .granted {
            let verbs = entry.grant.privileges.map(AccessVerb.verbs).reduce(into: Set<AccessVerb>()) { $0.formUnion($1) }
            if reaches(entry.grant.object, table) {
                whole.formUnion(verbs)
            } else if entry.grant.object.level == .column {
                columns.formUnion(verbs.filter { !isDeniedVerb($0, on: entry.grant.object) })
            }
        }
        return (whole.filter { !isDeniedVerb($0, on: table) }, columns)
    }

    private func isDeniedVerb(_ verb: AccessVerb, on object: AccessObject) -> Bool {
        denials.contains { denial in
            let place = denial.grant.object
            guard place.contains(object), !(place.level == .table && object.level == .column) else { return false }
            return denial.grant.privileges.contains { AccessVerb.verbs(of: $0).contains(verb) }
        }
    }
}
