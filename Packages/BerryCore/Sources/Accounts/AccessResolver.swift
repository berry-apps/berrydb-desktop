import BerryDriverKit

/// Something done to the rows of a table.
public enum AccessVerb: Int, Sendable, Hashable, Comparable, CaseIterable {
    case read, insert, update, delete

    public static func < (one: AccessVerb, other: AccessVerb) -> Bool { one.rawValue < other.rawValue }

    /// What a privilege lets its holder do to the rows of the tables it
    /// reaches. The words are those of all engines: none gives one of them
    /// two meanings.
    public static func verbs(of privilege: String) -> Set<AccessVerb> {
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
    public let account: AccountName
    public let grant: AccessGrant
    /// The principals that lead from the account to the holder, which is the
    /// last one. Empty for a privilege of the account's own, and for one that
    /// everybody has.
    public let path: [AccountName]
    /// False when the account has to change to a role with `SET ROLE` first.
    public let isActive: Bool

    /// Open to every account.
    public var isEveryone: Bool { grant.holder.isEveryone }

    public var roles: [AccountName] { Self.shownRoles(path, of: account) }

    /// The roles of a path from `account`: the database user of a SQL Server
    /// login is the login itself, except `guest`, which it shares. An account
    /// that lives in a database is a user already, and its first step is a
    /// role.
    public static func shownRoles(_ path: [AccountName], of account: AccountName) -> [AccountName] {
        guard account.database == nil, let first = path.first, first.database != nil, !first.isEveryone, first.name != "guest" else {
            return path
        }
        return Array(path.dropFirst())
    }
}

/// The access of one account to one object.
public struct ObjectAccess: Sendable, Identifiable {
    public let object: AccessObject
    public let entries: [AccessEntry]
    /// The privileges that count, in the engine's words and in alphabetical
    /// order: granted, active and not denied here or further up. With them
    /// those on the rows, or to run the routine, that are held on a
    /// containing object. Empty for one with every right.
    public let effective: [String]
    /// The entries on containing objects that give what `entries` do not.
    public let fromAbove: [AccessEntry]
    /// As the owner of the object or of what contains it, or as an
    /// administrator whom nothing else gives a right here.
    public let hasEveryRight: Bool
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
    /// The memberships of the account itself and of its database user, as the
    /// catalog lists them.
    public let memberships: [RoleMembership]
    /// The roles the account is in, each with the path to it.
    public let roles: [MembershipPath]
    /// Who is in the account. On MySQL, and on PostgreSQL, one that can sign
    /// in can have members like a role.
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
    /// Those of `verbs` that are denied on some columns.
    public let deniedColumnVerbs: Set<AccessVerb>
    /// The entries behind it, denials included.
    public let entries: [AccessEntry]
    public let missingGate: AccessGate?
    /// It can do nothing to the table until it changes to a role with
    /// `SET ROLE`.
    public internal(set) var needsSetRole = false

    public var id: AccountName { account.name }

    /// It reaches the table by what everybody has and by nothing else.
    public var isOpenToAll: Bool {
        administrator == nil && missingGate == nil && entries.allSatisfy(\.isEveryone)
    }
}

/// What gives one account access to the rows of a database or a schema.
public struct PlaceAccess: Sendable {
    public struct Source: Sendable, Hashable {
        public let entry: AccessEntry
        public let verbs: Set<AccessVerb>
    }

    public let place: AccessObject
    public let administrator: AdministratorAccess?
    public let sources: [Source]
    /// The active denials that touch rows here.
    public let denials: [AccessEntry]

    /// The ways that let the account do more than `verbs`.
    public func sources(beyond verbs: Set<AccessVerb>) -> [Source] { sources.filter { !$0.verbs.isSubset(of: verbs) } }

    /// Those of `verbs` that nothing gives the account on any table, unless it
    /// changes to a role first.
    func lacking(_ verbs: Set<AccessVerb>) -> Set<AccessVerb> {
        if administrator?.isUnlimited == true { return [] }
        return sources.filter(\.entry.isActive).reduce(into: verbs) { left, source in left.subtract(source.verbs) }
    }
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

    /// Those that can become `role` with `SET ROLE`, which each step has to
    /// allow. None of them is it before.
    func members(settingRole role: AccountName) -> [MembershipPath] {
        walk(from: role) { name in (members[name] ?? []).filter { $0.allowsSetRole != false }.map { ($0.member, false) } }
    }

    func info(_ account: AccountName) -> AccountInfo? { accounts[account] }

    /// The memberships in `role` itself, not in the roles that are in it.
    func memberships(in role: AccountName) -> [RoleMembership] { members[role] ?? [] }

    func hasMembers(_ role: AccountName) -> Bool { members[role] != nil }

    /// `members(of:)` with each person once: the database user of a SQL Server
    /// login is the login itself, except `guest`, which it shares.
    private func listedMembers(of role: AccountName) -> [MembershipPath] {
        func isUserOfLogin(_ name: AccountName) -> Bool {
            name.database != nil && name.name != "guest" && members[name]?.contains { $0.member.database == nil } == true
        }
        return members(of: role).filter { !isUserOfLogin($0.name) }.map { way in
            MembershipPath(path: way.path.filter { !isUserOfLogin($0) }, isActive: way.isActive)
        }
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
        var found = [account]
        found += roles(of: account).map(\.name)
        found += scope.everyone
        for everyone in scope.everyone { found += roles(of: everyone).map(\.name) }
        var seen: Set<AccountName> = []
        return found.filter { seen.insert($0).inserted }
    }

    /// Those of `holders(for:)` that count without `SET ROLE`.
    func activeHolders(for account: AccountName) -> [AccountName] {
        let ways = self.ways(of: account)
        return holders(for: account).filter { ways[$0]?.isActive == true }
    }

    private func ways(of account: AccountName) -> [AccountName: MembershipPath] {
        var ways = [account: MembershipPath(path: [], isActive: true)]
        for role in roles(of: account) { ways[role.name] = role }
        for everyone in scope.everyone where ways[everyone] == nil {
            let isActive = scope.everyoneIsActive
            ways[everyone] = MembershipPath(path: [], isActive: isActive)
            for role in roles(of: everyone) where ways[role.name] == nil {
                ways[role.name] = MembershipPath(path: role.path, isActive: isActive && role.isActive)
            }
        }
        return ways
    }

    // MARK: Access

    public func access(of account: AccountInfo, grants: [AccessGrant]) -> AccountAccess {
        let ways = self.ways(of: account.name)
        let entries = self.entries(of: grants, for: account.name, ways: ways)
        var order: [AccessObject] = []
        var byObject: [AccessObject: [AccessEntry]] = [:]
        for entry in entries {
            if byObject[entry.grant.object] == nil { order.append(entry.grant.object) }
            byObject[entry.grant.object, default: []].append(entry)
        }
        let judge = Judge(rules: rules, scope: scope, entries: entries)
        let administrator = self.administrator(account.name, ways: ways, entries: entries)
        let isUnlimited = administrator?.isUnlimited == true
        let objects = order.map { object -> ObjectAccess in
            let (effective, fromAbove) = judge.effective(on: object, isUnlimited: isUnlimited)
            let hasEveryRight = judge.isOwned(object) || (isUnlimited && effective.isEmpty)
            return ObjectAccess(
                object: object, entries: byObject[object] ?? [], effective: effective, fromAbove: fromAbove,
                hasEveryRight: hasEveryRight, missingGate: isUnlimited ? nil : judge.missingGate(for: object)
            )
        }
        let own = roles[account.name] ?? []
        let databaseUser = own.map(\.role).first { AccessEntry.shownRoles([$0], of: account.name).isEmpty }
        let ofUser = databaseUser.flatMap { roles[$0] } ?? []
        return AccountAccess(
            account: account, scope: scope, administrator: administrator, databaseUser: databaseUser, memberships: own + ofUser,
            roles: roles(of: account.name).filter { !AccessEntry.shownRoles($0.path, of: account.name).isEmpty && !$0.name.isEveryone },
            members: listedMembers(of: account.name), objects: objects.sorted { Self.isInOrder($0.object, $1.object) }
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
            let entries = self.entries(of: ways.keys.flatMap { byHolder[$0] ?? [] }, for: account.name, ways: ways)
            let judge = Judge(rules: rules, scope: scope, entries: entries)
            let reaching = entries.filter { judge.concerns(table, $0) }
            let administrator = self.administrator(account.name, ways: ways, entries: entries)
            guard administrator != nil || reaching.contains(where: { $0.grant.kind != .denied }) else { return nil }
            let isUnlimited = administrator?.isUnlimited == true
            let gate = isUnlimited ? nil : judge.missingGate(for: table)
            var found = judge.verbs(on: table)
            if isUnlimited { found = RowVerbs(table: Set(AccessVerb.allCases)) }
            if gate != nil { found = RowVerbs() }
            let canBecomeOne = if case .possible? = administrator { true } else { false }
            return TableAccess(
                account: account, administrator: administrator, verbs: found.table, columnVerbs: found.columns.subtracting(found.table),
                deniedColumnVerbs: found.deniedColumns, entries: reaching.sorted { Self.isInOrder($0.grant.object, $1.grant.object) },
                missingGate: gate,
                needsSetRole: found.isEmpty && (canBecomeOne || opensAsRole(table, ways: ways, grants: byHolder))
            )
        }.sorted { $0.account.name.text.localizedStandardCompare($1.account.name.text) == .orderedAscending }
    }

    /// Whether one of the roles in `ways` that take a `SET ROLE` can do
    /// something to `table`. Each is asked alone: on PostgreSQL the account
    /// then has the privileges of the role in place of its own
    /// (https://www.postgresql.org/docs/current/sql-set-role.html).
    private func opensAsRole(
        _ table: AccessObject, ways: [AccountName: MembershipPath], grants: [AccountName: [AccessGrant]]
    ) -> Bool {
        ways.contains { role, way in
            guard !way.isActive else { return false }
            let ofRole = self.ways(of: role)
            let entries = self.entries(of: ofRole.keys.flatMap { grants[$0] ?? [] }, for: role, ways: ofRole)
            let judge = Judge(rules: rules, scope: scope, entries: entries)
            return judge.missingGate(for: table) == nil && !judge.verbs(on: table).isEmpty
        }
    }

    /// What gives `account` access to the rows in `place`, a database or a
    /// schema: held on it, on what contains it or on anything inside it. A
    /// privilege that a denial takes away everywhere it reaches is left out,
    /// and one that takes a `SET ROLE` first is not: it is still there.
    public func access(to place: AccessObject, of account: AccountInfo, grants: [AccessGrant]) -> PlaceAccess {
        let ways = self.ways(of: account.name)
        let entries = self.entries(of: grants, for: account.name, ways: ways)
        let judge = Judge(rules: rules, scope: scope, entries: entries)
        var sources: [PlaceAccess.Source] = []
        var denials: [AccessEntry] = []
        for entry in entries {
            let object = entry.grant.object
            // CONTROL over a routine or a principal is no right to rows.
            guard object.level <= .column, object.level == .server || object.isInside(place) || covers(object, place) else { continue }
            if entry.grant.kind == .denied {
                if entry.isActive, entry.grant.privileges.contains(where: { !AccessVerb.verbs(of: $0).isEmpty }) { denials.append(entry) }
                continue
            }
            let verbs = judge.verbs(given: entry, in: object.isInside(place) ? object : place)
            if !verbs.isEmpty { sources.append(PlaceAccess.Source(entry: entry, verbs: verbs)) }
        }
        return PlaceAccess(
            place: place, administrator: administrator(account.name, ways: ways, entries: entries), sources: sources, denials: denials
        )
    }

    private func covers(_ object: AccessObject, _ place: AccessObject) -> Bool {
        switch object.level {
        case .database: object.database.map { scope.covers($0, database: place.database ?? "") } ?? true
        case .schema: object == place
        default: false
        }
    }

    private func entries(of grants: [AccessGrant], for account: AccountName, ways: [AccountName: MembershipPath]) -> [AccessEntry] {
        grants.compactMap { grant in
            ways[grant.holder].map { AccessEntry(account: account, grant: grant, path: $0.path, isActive: $0.isActive) }
        }
    }

    private func administrator(
        _ account: AccountName, ways: [AccountName: MembershipPath], entries: [AccessEntry]
    ) -> AdministratorAccess? {
        // One that a restriction limits cannot do everything.
        var limited: Set<AccountName> = []
        if rules.denials == .ownServerGrant {
            for entry in entries where entry.grant.kind == .denied { limited.insert(entry.grant.holder) }
        }
        func isAdministrator(_ name: AccountName) -> Bool {
            accounts[name]?.isAdministrator == true && !limited.contains(name)
        }
        if isAdministrator(account) { return .itself }
        if rules.administratorIsInherited {
            let through = ways.values.filter { !$0.path.isEmpty && isAdministrator($0.name) }
            if let way = Self.shortest(through.filter(\.isActive)) { return .through(way.path) }
            return Self.shortest(through).map { .possible($0.path) }
        }
        // `SET ROLE` needs a membership that allows it at each step
        // (https://www.postgresql.org/docs/16/sql-set-role.html).
        let settable = walk(from: account) { name in
            (roles[name] ?? []).filter { $0.allowsSetRole != false }.map { ($0.role, true) }
        }
        return Self.shortest(settable.filter { isAdministrator($0.name) }).map { .possible($0.path) }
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
    func isColumn(of table: AccessObject) -> Bool {
        level == .column && database == table.database && schema == table.schema && name == table.name
    }
}

/// What can be done to the rows of one table.
struct RowVerbs {
    /// To all of it, or to all but the columns of `deniedColumns`.
    var table: Set<AccessVerb> = []
    /// To some of its columns.
    var columns: Set<AccessVerb> = []
    var deniedColumns: Set<AccessVerb> = []

    var isEmpty: Bool { table.isEmpty && columns.isEmpty }
}

/// Weighs the active entries of one account against each other. They are
/// kept by the object they are held on, so that each of thousands of objects
/// looks at those above it alone.
private struct Judge {
    let rules: AccessRules
    let scope: AccessScope
    private let onServer: [AccessEntry]
    /// The entries on databases, whose names are patterns on some engines.
    private let onDatabases: [AccessEntry]
    private var onDatabase: [String: [AccessEntry]] = [:]
    private let byObject: [AccessObject: [AccessEntry]]

    init(rules: AccessRules, scope: AccessScope, entries: [AccessEntry]) {
        self.rules = rules
        self.scope = scope
        let active = entries.filter(\.isActive)
        onServer = active.filter { $0.grant.object.level == .server }
        onDatabases = active.filter { $0.grant.object.level == .database }
        byObject = Dictionary(grouping: active) { $0.grant.object }
        let databases = Set(entries.compactMap(\.grant.object.database))
        for database in databases { onDatabase[database] = Self.covering(database, onDatabases, scope: scope) }
    }

    private static func covering(_ database: String, _ entries: [AccessEntry], scope: AccessScope) -> [AccessEntry] {
        entries.filter { entry in
            guard let pattern = entry.grant.object.database else { return true }
            return scope.covers(pattern, database: database)
        }
    }

    /// What is held on the objects that contain `object`.
    private func above(_ object: AccessObject) -> [AccessEntry] {
        guard object.level != .server else { return [] }
        var found = onServer
        guard object.level != .database else { return found }
        if let database = object.database {
            found += onDatabase[database] ?? Self.covering(database, onDatabases, scope: scope)
        } else {
            found += onDatabases
        }
        if object.level > .schema, let schema = object.schema {
            found += byObject[AccessObject(.schema, database: object.database, schema: schema)] ?? []
        }
        if object.level == .column {
            found += byObject[AccessObject(.table, database: object.database, schema: object.schema, name: object.name)] ?? []
        }
        return found
    }

    /// What is held on `object` and on all that contains it.
    private func reaching(_ object: AccessObject) -> [AccessEntry] { above(object) + (byObject[object] ?? []) }

    func concerns(_ table: AccessObject, _ entry: AccessEntry) -> Bool {
        let place = entry.grant.object
        if place.level == .column, !place.isColumn(of: table) { return false }
        if entry.grant.kind == .owned { return rules.owningCovers.contains(place.level) }
        return entry.grant.privileges.contains { !verbs(of: $0).isEmpty }
    }

    private func verbs(of privilege: String) -> Set<AccessVerb> {
        rules.emptiesTables.contains(privilege) ? [.delete] : AccessVerb.verbs(of: privilege)
    }

    func isOwned(_ object: AccessObject) -> Bool { isOwned(object, by: reaching(object)) }

    private func isOwned(_ object: AccessObject, by reaching: [AccessEntry]) -> Bool {
        reaching.contains { entry in
            guard entry.grant.kind == .owned else { return false }
            return entry.grant.object == object || rules.owningCovers.contains(entry.grant.object.level)
        }
    }

    /// Whether one of `denials`, all of which reach the object asked about,
    /// takes `privilege` away from `entry`. With `verb`, whether it takes
    /// away what the privilege does to rows; emptying a table is denied only
    /// by the word that allows it.
    private func isDenied(_ privilege: String, _ verb: AccessVerb?, of entry: AccessEntry, by denials: [AccessEntry]) -> Bool {
        denials.contains { denial in
            switch rules.denials {
            case .ownServerGrant:
                guard entry.grant.object.level == .server, entry.grant.holder == denial.grant.holder else { return false }
            case .everyGrant:
                // One on a table does not reach a grant on its column, a rule
                // SQL Server keeps for the sake of old applications
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/deny-transact-sql).
                if denial.grant.object.level == .table, entry.grant.object.level == .column { return false }
            }
            return denial.grant.privileges.contains { word in
                if word == privilege || word == "CONTROL" { return true }
                guard let verb, !rules.emptiesTables.contains(privilege) else { return false }
                return AccessVerb.verbs(of: word).contains(verb)
            }
        }
    }

    /// Whether `word`, held on a containing object, is a right to the rows
    /// or the routine at `level`.
    private func isPassedDown(_ word: String, to level: AccessObject.Level) -> Bool {
        switch level {
        case .routine: word == "EXECUTE"
        case .principal: false
        case .server, .database, .schema, .table, .column: !verbs(of: word).isEmpty
        }
    }

    /// The words that count on `object`, and the entries further up that
    /// give those of them that nothing on the object itself does. What an
    /// administrator holds on the server is said once, not at each object.
    func effective(on object: AccessObject, isUnlimited: Bool) -> (words: [String], fromAbove: [AccessEntry]) {
        let above = self.above(object), here = byObject[object] ?? []
        let owned = isOwned(object, by: above + here)
        let denials: [AccessEntry] = owned ? [] : (above + here).filter { $0.grant.kind == .denied }
        var words: Set<String> = []
        for entry in here where entry.grant.kind == .granted {
            words.formUnion(entry.grant.privileges.filter { !isDenied($0, nil, of: entry, by: denials) })
        }
        guard !owned, !isUnlimited else { return (words.sorted(), []) }
        var fromAbove: [AccessEntry] = []
        for entry in above where entry.grant.kind == .granted {
            let reaching = entry.grant.privileges.filter { word in
                guard isPassedDown(word, to: object.level), !words.contains(word) else { return false }
                return !isDenied(word, nil, of: entry, by: denials)
            }
            guard !reaching.isEmpty else { continue }
            words.formUnion(reaching)
            var part = entry.grant
            part.privileges = reaching
            fromAbove.append(AccessEntry(account: entry.account, grant: part, path: entry.path, isActive: true))
        }
        return (words.sorted(), fromAbove)
    }

    func missingGate(for object: AccessObject) -> AccessGate? {
        for (level, privilege) in rules.gates.sorted(by: { $0.key < $1.key }) where level < object.level {
            let gate = AccessObject(level, database: object.database, schema: level == .schema ? object.schema : nil)
            let isOpen = reaching(gate).contains { entry in
                if entry.grant.kind == .owned { return entry.grant.object == gate }
                return entry.grant.privileges.contains(privilege)
            }
            if !isOpen { return AccessGate(privilege: privilege, object: gate) }
        }
        return nil
    }

    /// What `entry` lets its holder do to the rows of `object`, which it is
    /// held on or which is inside that.
    func verbs(given entry: AccessEntry, in object: AccessObject) -> Set<AccessVerb> {
        if entry.grant.kind == .owned {
            return rules.owningCovers.contains(entry.grant.object.level) ? Set(AccessVerb.allCases) : []
        }
        var denials = above(object)
        if object.level != .server { denials += byObject[object] ?? [] }
        if object.level == .database, let name = object.database { denials += Self.covering(name, onDatabases, scope: scope) }
        return verbs(given: entry, denials.filter { $0.grant.kind == .denied })
    }

    /// What can be done to `table` and to its columns.
    func verbs(on table: AccessObject) -> RowVerbs {
        let reaching = self.reaching(table)
        if isOwned(table, by: reaching) { return RowVerbs(table: Set(AccessVerb.allCases)) }
        var found = RowVerbs()
        let denials = reaching.filter { $0.grant.kind == .denied }
        for entry in reaching where entry.grant.kind == .granted { found.table.formUnion(verbs(given: entry, denials)) }
        for (object, entries) in byObject where object.isColumn(of: table) {
            let onColumn = entries.filter { $0.grant.kind == .denied }
            for entry in entries where entry.grant.kind == .granted {
                found.columns.formUnion(verbs(given: entry, denials + onColumn))
            }
            for denial in onColumn {
                for word in denial.grant.privileges { found.deniedColumns.formUnion(AccessVerb.verbs(of: word)) }
            }
        }
        found.deniedColumns.formIntersection(found.table)
        return found
    }

    private func verbs(given entry: AccessEntry, _ denials: [AccessEntry]) -> Set<AccessVerb> {
        var found: Set<AccessVerb> = []
        for word in entry.grant.privileges {
            for verb in verbs(of: word) where !isDenied(word, verb, of: entry, by: denials) { found.insert(verb) }
        }
        return found
    }
}
