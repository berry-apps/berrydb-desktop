import BerryDriverKit
import Foundation

/// What the accounts of two servers may do, account by account.
///
/// Accounts are matched by name, on MySQL and MariaDB with the host. SQL Server
/// takes `App` and `app` for one login with its usual collation, so letter case
/// is ignored there, unless one of the two servers has both. The same name does
/// not have to be the same person: each server gives a login an identifier of
/// its own.
///
/// Something that is missing on one side is a difference only where that side
/// was read in full. Elsewhere it is `notCompared`, since a server leaves out
/// what its reader may not see and gives no error. What one side is known to
/// have and the other, read in full, lacks is a difference all the same.
public struct AccessComparison: Sendable {
    public enum Side: String, Sendable, CaseIterable { case source, target }

    /// What was read of one server.
    public struct Reading: Sendable {
        public let listing: AccountListing
        public let memberships: [RoleMembership]
        public let held: HeldAccess
        /// The two open databases count as one, whatever they are called. Any
        /// other database is compared by its name.
        public let openDatabase: String?

        /// - Parameter openDatabase: the one of the connection. `AccessScope`
        ///   has none on MySQL and MariaDB, where a reading covers all of
        ///   them, and without it `shop` and `shop_staging` are a difference.
        public init(_ review: AccessReview, openDatabase: String?) {
            self.init(listing: review.listing, memberships: review.memberships, held: review.held, openDatabase: openDatabase)
        }

        init(listing: AccountListing, memberships: [RoleMembership], held: HeldAccess, openDatabase: String?) {
            self.listing = listing
            self.memberships = memberships
            self.held = held
            self.openDatabase = openDatabase ?? listing.scope.database
        }
    }

    /// What was found about one thing that is not the same on both sides.
    public enum Change: Sendable, Equatable {
        case onlyInSource, onlyInTarget
        /// Both have it, and it says something else.
        case different
        /// The same privilege on so many objects of a schema. For equal
        /// numbers only the first names are compared, and the same first name
        /// does not say that the other objects are the same ones.
        case counts(source: Int, target: Int)
        /// The side that lacks it, or has the lower number, may have more than
        /// was read. The cause is why.
        case notCompared(AccessGap.Cause)
    }

    /// One thing as each side has it. Nil on the side that lacks it or was not
    /// read.
    public struct Difference<Value: Sendable & Equatable>: Sendable, Equatable {
        public fileprivate(set) var source: Value?
        public fileprivate(set) var target: Value?
        public let change: Change
    }

    /// What the list of accounts and `SignInFacts` say of one.
    public enum Fact: Sendable, Equatable {
        /// Nil on a side that knows the name and does not list it as an
        /// account: a user of SQL Server that a login opens. The same on both
        /// sides where one user has a login that was not seen and the other is
        /// known to have none: `AccountInfo.hasHiddenLogin` tells them apart.
        case kind(AccountInfo.Kind)
        case isAdministrator(Bool)
        /// Not compared where `AccountInfo.hasHiddenLogin` leaves it open.
        case canSignIn(Bool)
        /// MySQL gives the role to every account: it is in `mandatory_roles`.
        case isForEveryone(Bool)
        case hasEmptyPassword(Bool)
        case expiry(SignInFacts.Expiry)
        case followsPolicy(Bool)
    }

    /// What the settings of a server say about all of its accounts.
    public enum ServerFact: Sendable, Equatable {
        /// `HeldAccess.canStartPrograms`. Only on the side that can where the
        /// other kind of server has no such programs.
        case canStartPrograms(Bool)
        /// `AccessScope.everyoneIsActive`: whether what a mandatory role of
        /// MySQL gives holds without `SET ROLE`.
        case everyoneIsActive(Bool)
        /// Whether `%` and `_` in the database of a grant are wildcards. The
        /// same text of a grant reaches other databases where they are not.
        case matchesWildcards(Bool)
    }

    public enum Outcome: Sendable, Equatable {
        case onlyInSource, onlyInTarget, different
        /// No difference was found, and something could not be compared.
        case notCompared(AccessGap.Cause)
        case equal
    }

    /// A part of one side that was not read, or not in full.
    public struct Gap: Sendable, Equatable {
        public let side: Side
        public let gap: AccessGap
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        /// The name that both sides have in common, the same when the sides
        /// are swapped. It is not one to show: the database is empty for the
        /// open one, and letter case can be lost.
        public let id: AccountName
        /// In the source, or in the target for what is only there.
        public let name: AccountName
        /// Nil where that side does not list it: it is missing there, it stands
        /// for everybody, or it is known by what it holds alone, like an
        /// application role.
        public let source: AccountInfo?
        public let target: AccountInfo?
        /// For a user of SQL Server, the `id` of the login that opens it, so
        /// that the two can be shown together. That user is in no list of
        /// accounts. On Azure SQL Database nothing tells the login. With two
        /// logins that are not the same the user is `different`, whatever it
        /// holds: somebody else gets in.
        public let sourceLogin: AccountName?
        public let targetLogin: AccountName?
        public let outcome: Outcome
        /// Empty, like the other lists, for an account that one side lacks.
        public let facts: [Difference<Fact>]
        /// The role is `RoleMembership.role`. One that is only to be granted on
        /// is among them, as in `HeldAccess.grantableRoles`.
        public let roles: [Difference<RoleMembership>]
        /// Those of one object that differ in their privileges alone are one.
        public let grants: [Difference<HeldGrant>]
        /// `isChangeable` is about the reader and is not compared.
        public let later: [Difference<LaterGrant>]
        /// What could hide more differences of this account. What no reading
        /// covers is in `HeldAccess.gaps` alone: it is the same for each.
        public let gaps: [Gap]
        /// The roles differ, and the privileges that come with them do not,
        /// where those on tables are compared by their number and the first
        /// name. False also when that could not be told.
        public fileprivate(set) var reachesTheSame = false

        /// Made by the server for its own work.
        public var isSystem: Bool { source?.isSystem == true || target?.isSystem == true }
    }

    /// What a list of accounts can leave open about a password.
    public enum Question: Sendable, Hashable, CaseIterable {
        /// Only MySQL and MariaDB answer it without a hash.
        case isEmpty
        case expiry
        /// The default of the server holds, and it does not say for how long.
        case defaultLifetime
        /// Whether SQL Server holds the password to its policy.
        case followsPolicy
    }

    public enum Failure: Error, Equatable {
        /// MySQL and MariaDB are told apart only once a server has answered.
        case differentProducts(AccessScope.Product, AccessScope.Product)
    }

    public let source: Reading
    public let target: Reading
    /// By name, so that the accounts of one user for several hosts are beside
    /// each other.
    public let entries: [Entry]
    /// Settings that are not the same.
    public let serverFacts: [Difference<ServerFact>]
    /// Of `HeldAccess.trustedDatabases`, by name. Trusted on both, it is
    /// `different` where the owner is an administrator on one side alone: only
    /// there does the trust lead to every right. Empty where one kind of server
    /// has no such property.
    public let trustedDatabases: [Difference<TrustedDatabase>]
    /// The releases, such as `16` or `8.4`, where they differ: one privilege
    /// can reach further in one of them. That is no difference of the accounts
    /// and leaves `isClean` alone. SQL Server has the first number of its
    /// version, which is 16 for SQL Server 2022. Nil as well where neither is
    /// known, which `haveSameRelease` tells apart.
    public let releases: Difference<String>?
    /// Nil where the release of one of them is not known.
    public let haveSameRelease: Bool?
    /// What neither side knows, with the number of accounts: those that sign in
    /// with a password on both. Such an account is `equal` all the same, since
    /// no other try would tell more.
    public let unanswered: [Question: Int]
    /// Whether neither reading has a gap of its own. Those that every reading
    /// has do not count.
    public let isReadInFull: Bool
    private let sourceDatabases: KnownDatabases
    private let targetDatabases: KnownDatabases

    /// Whether the two can be called the same, as far as readings go. What
    /// none covers has to be said beside it: it is in `HeldAccess.gaps` and in
    /// `unanswered`.
    public var isClean: Bool {
        isReadInFull && !entries.isEmpty && serverFacts.isEmpty && trustedDatabases.isEmpty && entries.allSatisfy { $0.outcome == .equal }
    }

    public init(_ source: Reading, _ target: Reading) throws {
        guard source.listing.scope.product.isComparable(to: target.listing.scope.product) else {
            throw Failure.differentProducts(source.listing.scope.product, target.listing.scope.product)
        }
        self.source = source
        self.target = target
        let names = CommonNames.ofBoth(source, target)
        let matching = AccessMatching(source: AccessSide(source, names.source), target: AccessSide(target, names.target))
        var found: [(key: CommonName, entry: Entry)] = []
        for key in Set(matching.source.accounts.keys).union(matching.target.accounts.keys).sorted(by: CommonName.isInOrder) {
            try Task.checkCancellation()
            found.append((key, matching.entry(key)))
        }
        var reach = AccessReach(matching, outcomes: found)
        for index in found.indices where reach.isWorthAsking(found[index].entry) {
            try Task.checkCancellation()
            found[index].entry.reachesTheSame = reach.isTheSame(for: found[index].key)
        }
        entries = found.map(\.entry)
        serverFacts = matching.serverFacts()
        trustedDatabases = matching.trustedDatabases()
        releases = matching.releases()
        haveSameRelease = matching.haveSameRelease()
        unanswered = matching.unanswered()
        sourceDatabases = KnownDatabases(source)
        targetDatabases = KnownDatabases(target)
        isReadInFull = (matching.source.gaps + matching.target.gaps).allSatisfy { !$0.cause.isOfOneReading }
    }

    /// Whether `side` has a database that the other side calls `name`, the open
    /// ones being a pair. PostgreSQL gives everybody rights on each database,
    /// so one that only one server has makes accounts differ that nobody
    /// changed. Nil where it is not known: MySQL and MariaDB are not asked for
    /// the list, and on Azure SQL Database it is in `master`.
    public func hasDatabase(_ name: String, on side: Side) -> Bool? {
        let (own, other) = side == .source ? (sourceDatabases, targetDatabases) : (targetDatabases, sourceDatabases)
        return name == other.open ? true : own.has(name)
    }
}

/// The databases that a reading has the names of.
private struct KnownDatabases: Sendable {
    let open: String?
    private let names: Set<String>
    private let areAll: Bool
    private let ignoresCase: Bool

    init(_ reading: AccessComparison.Reading) {
        let held = reading.held
        var names = Set(held.gaps.compactMap { gap -> String? in
            if case .database(let name) = gap.subject { name } else { nil }
        })
        names.formUnion([reading.openDatabase].compactMap { $0 })
        // PostgreSQL lists only those that take connections, and each of them
        // has an owner among the grants.
        names.formUnion(held.grants.compactMap { $0.grant.object.level == .database ? $0.grant.object.database : nil })
        names.formUnion(held.trustedDatabases.map(\.name))
        open = reading.openDatabase
        switch reading.listing.scope.product {
        case .postgres:
            areAll = !held.gaps.contains { [.otherDatabases, .grants].contains($0.subject) }
            ignoresCase = false
        case .sqlServer, .azureSQLDatabase:
            // Both are on each server, and no gap names them.
            names.formUnion(["model", "tempdb"])
            areAll = !held.gaps.contains { $0.subject == .otherDatabases }
            ignoresCase = true
        case .mysql, .mariadb:
            areAll = false
            ignoresCase = false
        }
        self.names = ignoresCase ? Set(names.map { $0.lowercased() }) : names
    }

    func has(_ name: String) -> Bool? {
        if names.contains(ignoresCase ? name.lowercased() : name) { return true }
        return areAll ? false : nil
    }
}

extension AccessScope.Product {
    /// - Parameter version: `HeldAccess.version`.
    fileprivate func release(_ version: String?) -> String? {
        switch self {
        // The reading has 0 for a version that the server did not give.
        case .postgres(...0): nil
        // Two numbers name a release before 10, and one from then on
        // (https://www.postgresql.org/support/versioning/).
        case .postgres(let number): number >= 100_000 ? "\(number / 10_000)" : "\(number / 10_000).\(number / 100 % 100)"
        case .mysql, .mariadb: MySQLVersion.release(version)
        // The major version names one, as in 16.0.4135.4
        // (https://learn.microsoft.com/en-us/sql/t-sql/functions/serverproperty-transact-sql).
        case .sqlServer: version.flatMap { text in Int(text.prefix { $0 != "." }) }.map { "\($0)" }
        case .azureSQLDatabase: nil
        }
    }

    fileprivate func isComparable(to other: AccessScope.Product) -> Bool {
        switch (self, other) {
        case (.postgres, .postgres), (.mysql, .mysql), (.mariadb, .mariadb): true
        case (.sqlServer, .sqlServer), (.sqlServer, .azureSQLDatabase): true
        case (.azureSQLDatabase, .sqlServer), (.azureSQLDatabase, .azureSQLDatabase): true
        default: false
        }
    }
}

extension AccessGap.Cause {
    /// Whether another account or another try could close the gap. The others
    /// belong to every reading of the engine.
    fileprivate var isOfOneReading: Bool {
        switch self {
        case .reason, .beyond: true
        case .notChosen, .notRead, .keptIn: false
        }
    }

    /// The one to name where there are several: what a person can change comes
    /// first. It depends on no order, so swapped sides give the same one.
    fileprivate static func foremost(_ causes: [AccessGap.Cause]) -> AccessGap.Cause? {
        func rank(_ cause: AccessGap.Cause) -> Int {
            switch cause {
            case .reason(.missingRight): 0
            case .reason(.notGiven), .reason(.cannotCompare), .reason(.engineHasNone): 3
            case .reason: 1
            case .beyond: 2
            case .notChosen, .keptIn: 4
            case .notRead: 5
            }
        }
        return causes.map { (rank: rank($0), text: String(describing: $0), cause: $0) }.min { ($0.rank, $0.text) < ($1.rank, $1.text) }?.cause
    }
}

// MARK: One side

/// The name of a principal as both sides write it.
private struct CommonName: Hashable {
    let name: AccountName

    /// Of two with one text, the one of the whole server first.
    static func isInOrder(_ one: CommonName, _ other: CommonName) -> Bool {
        let (first, second) = (one.name.text, other.name.text)
        let order = first.localizedStandardCompare(second)
        if order != .orderedSame { return order == .orderedAscending }
        if !first.utf8.elementsEqual(second.utf8) { return first.utf8.lexicographicallyPrecedes(second.utf8) }
        if one.name.database != other.name.database {
            guard let database = one.name.database, let another = other.name.database else { return one.name.database == nil }
            return database.utf8.lexicographicallyPrecedes(another.utf8)
        }
        return one.name.isEveryone && !other.name.isEveryone
    }
}

/// One privilege of a holder, as both sides write it.
private struct AccessUnit: Hashable {
    /// The object apart from its level, byte by byte: `String` takes two
    /// spellings of an accented letter for one, and a server does not.
    let place: [UInt8]
    let level: AccessObject.Level
    let kind: AccessGrant.Kind
    var isGrantable: Bool
    let isCounted: Bool
    /// Empty for an owner.
    var privilege: String

    static func isInOrder(_ one: AccessUnit, _ other: AccessUnit) -> Bool {
        func rank(_ kind: AccessGrant.Kind) -> Int {
            switch kind {
            case .granted: 0
            case .denied: 1
            case .owned: 2
            }
        }
        if one.level != other.level { return one.level < other.level }
        if one.place != other.place { return one.place.lexicographicallyPrecedes(other.place) }
        if one.privilege != other.privilege { return one.privilege < other.privilege }
        if one.kind != other.kind { return rank(one.kind) < rank(other.kind) }
        if one.isGrantable != other.isGrantable { return other.isGrantable }
        return !one.isCounted && other.isCounted
    }
}

/// One privilege that comes with objects made later.
private struct LaterUnit: Hashable {
    let maker: CommonName
    let schema: [UInt8]?
    let isForSequences: Bool
    var privilege: String

    static func isInOrder(_ one: LaterUnit, _ other: LaterUnit) -> Bool {
        let (first, second) = (Array(one.maker.name.name.utf8), Array(other.maker.name.name.utf8))
        if first != second { return first.lexicographicallyPrecedes(second) }
        if one.schema != other.schema {
            guard let schema = one.schema, let second = other.schema else { return one.schema == nil }
            return schema.lexicographicallyPrecedes(second)
        }
        if one.isForSequences != other.isForSequences { return other.isForSequences }
        return one.privilege < other.privilege
    }
}

/// Writes the names of one side in the form that both have in common.
private struct CommonNames {
    let product: AccessScope.Product
    let open: String?
    /// Whether the database of a grant can be the open one with its wildcards
    /// escaped. Under one name on both sides the texts compare as they are.
    let unescapes: Bool
    /// In lower case, what SQL Server has on one side in two spellings: with
    /// such a collation they are two principals, or two databases.
    private var doubled: Set<AccountName> = []
    private var doubledDatabases: Set<String> = []

    static func ofBoth(
        _ source: AccessComparison.Reading, _ target: AccessComparison.Reading
    ) -> (source: CommonNames, target: CommonNames) {
        var (one, other) = (CommonNames(source, beside: target), CommonNames(target, beside: source))
        guard one.ignoresCase else { return (one, other) }
        one.doubled = one.doubledPrincipals(of: source).union(other.doubledPrincipals(of: target))
        one.doubledDatabases = Self.doubled(source.held.trustedDatabases.map(\.name)) { $0.lowercased() }
            .union(Self.doubled(target.held.trustedDatabases.map(\.name)) { $0.lowercased() })
        other.doubled = one.doubled
        other.doubledDatabases = one.doubledDatabases
        return (one, other)
    }

    private func doubledPrincipals(of reading: AccessComparison.Reading) -> Set<AccountName> {
        let held = reading.held
        var names = reading.listing.accounts.map(\.name) + held.signIn.map(\.account) + held.grants.map(\.grant.holder)
        names += held.grants.compactMap { Self.principal($0.grant.object) }
        names += (reading.memberships + held.grantableRoles).flatMap { [$0.member, $0.role] }
        return Self.doubled(names.map(inPair), Self.lowered)
    }

    private static func doubled<Name: Hashable>(_ names: [Name], _ lowered: (Name) -> Name) -> Set<Name> {
        var spellings: [Name: Name] = [:]
        var found: Set<Name> = []
        for name in names {
            let common = lowered(name)
            if let known = spellings[common], known != name { found.insert(common) } else { spellings[common] = name }
        }
        return found
    }

    private static func lowered(_ name: AccountName) -> AccountName {
        var common = name
        common.name = name.name.lowercased()
        return common
    }

    /// The login, user or role that a right is held on.
    private static func principal(_ object: AccessObject) -> AccountName? {
        guard object.level == .principal, let name = object.name else { return nil }
        return AccountName(name, database: object.database)
    }

    private init(_ reading: AccessComparison.Reading, beside other: AccessComparison.Reading) {
        product = reading.listing.scope.product
        open = reading.openDatabase
        unescapes = switch product {
        case .mysql, .mariadb: reading.openDatabase != other.openDatabase
        case .postgres, .sqlServer, .azureSQLDatabase: false
        }
    }

    /// The open database has the empty name, which no database can have.
    func database(_ name: String?, isPattern: Bool = false) -> String? {
        guard let name, let open else { return name }
        let written = isPattern && unescapes ? name.replacing("\\_", with: "_").replacing("\\%", with: "%") : name
        return written.utf8.elementsEqual(open.utf8) ? "" : name
    }

    func account(_ name: AccountName) -> CommonName {
        let common = inPair(name)
        guard ignoresCase else { return CommonName(name: common) }
        let lowered = Self.lowered(common)
        return CommonName(name: doubled.contains(lowered) ? common : lowered)
    }

    func trustedDatabase(_ name: String) -> String {
        guard let common = database(name), !common.isEmpty else { return "" }
        let lowered = common.lowercased()
        return doubledDatabases.contains(lowered) ? common : lowered
    }

    /// With the open databases as one. A role of MySQL is the same account
    /// whether or not the server gives it to everybody.
    private func inPair(_ name: AccountName) -> AccountName {
        var common = name
        common.database = database(name.database)
        if case .mysql = product { common.isEveryone = false }
        return common
    }

    private var ignoresCase: Bool {
        switch product {
        case .sqlServer, .azureSQLDatabase: true
        case .postgres, .mysql, .mariadb: false
        }
    }

    /// Whether two names of tables or routines can be one. Most databases of
    /// SQL Server ignore letter case.
    func areSame(_ one: String?, _ other: String?) -> Bool { example(one) == example(other) }

    func example(_ name: String?) -> [UInt8]? { name.map { Array((ignoresCase ? $0.lowercased() : $0).utf8) } }

    /// Whether the grant is one of `AccessGap.Subject.programs`: on a program,
    /// or on all of `master`. The second kind alone is a grant on a database
    /// whose holder is a login or `public` of the server.
    func isOnPrograms(_ grant: AccessGrant) -> Bool {
        switch product {
        case .sqlServer, .azureSQLDatabase:
            grant.object.level == .routine && grant.object.name != nil || grant.object.level == .database && grant.holder.database == nil
        case .postgres, .mysql, .mariadb: false
        }
    }

    /// The word of a privilege that a later release of MariaDB has renamed:
    /// `REPLICATION CLIENT` until 10.5.2 (https://mariadb.com/kb/en/grant/).
    func privilege(_ word: String) -> String {
        product == .mariadb && word == "REPLICATION CLIENT" ? "BINLOG MONITOR" : word
    }

    func place(of grant: AccessGrant) -> [UInt8] {
        let object = grant.object
        // Programs belong to the server, also when `master` is open.
        let database = isOnPrograms(grant) ? object.database : self.database(object.database, isPattern: object.level == .database)
        let name = Self.principal(object).map { account($0).name.name } ?? object.name
        let parts = [database, object.schema, name, object.column, object.classWord]
        return Array(parts.map { $0.map { "+\($0)" } ?? "" }.joined(separator: "\u{0}").utf8)
    }
}

/// What one side says of one principal.
private struct AccessContent {
    let name: AccountName
    var info: AccountInfo?
    var signIn: SignInFacts?
    /// Without their privileges, which are in the units.
    var grants: [AccessUnit: HeldGrant] = [:]
    /// The word of this side where the unit has another one.
    var ownWords: [AccessUnit: String] = [:]
    var later: [LaterUnit: LaterGrant] = [:]
    var roles: [CommonName: RoleMembership] = [:]

    init(_ name: AccountName) { self.name = name }

    mutating func add(_ held: HeldGrant, _ names: CommonNames) {
        let grant = held.grant, place = names.place(of: grant)
        var bare = held
        bare.grant.privileges = []
        bare.grant.grantor = nil
        for word in grant.privileges.isEmpty ? [""] : grant.privileges {
            let privilege = names.privilege(word)
            let unit = AccessUnit(
                place: place, level: grant.object.level, kind: grant.kind, isGrantable: grant.isGrantable && grant.kind != .owned,
                isCounted: held.count != nil, privilege: privilege
            )
            if privilege != word { ownWords[unit] = word }
            // Two grantors can give one privilege with and without the right to
            // hand it on, and the first says it all.
            if held.count == nil, grant.kind == .granted {
                var other = unit
                other.isGrantable.toggle()
                if grants[other] != nil {
                    guard unit.isGrantable else { continue }
                    grants[other] = nil
                }
            }
            guard let known = grants[unit] else {
                grants[unit] = bare
                continue
            }
            // PostgreSQL counts the tables that have one list of privileges,
            // so one privilege is in several counts, each of other tables.
            guard let count = held.count, let counted = known.count else { continue }
            grants[unit]?.count = counted + count
            grants[unit]?.example = [known.example, held.example].compactMap { $0 }.min()
        }
    }

    /// Several rows can tell of one membership.
    mutating func add(_ membership: RoleMembership, as role: CommonName) {
        guard var known = roles[role] else {
            roles[role] = membership
            return
        }
        known.isActive = known.isActive || membership.isActive
        known.isGrantable = known.isGrantable || membership.isGrantable
        known.isDefault = known.isDefault || membership.isDefault
        if let allows = membership.allowsSetRole { known.allowsSetRole = allows || known.allowsSetRole == true }
        roles[role] = known
    }
}

/// One side, ordered by who holds what, so that no account looks through the
/// grants of the others.
private struct AccessSide {
    let reading: AccessComparison.Reading
    let names: CommonNames
    let accounts: [CommonName: AccessContent]
    let everyone: Set<CommonName>
    /// The login that opens a user of SQL Server.
    let logins: [CommonName: CommonName]
    /// Those that can hide something of what is compared. Other databases and
    /// kinds are not compared.
    let gaps: [AccessGap]

    init(_ reading: AccessComparison.Reading, _ names: CommonNames) {
        var accounts: [CommonName: AccessContent] = [:]
        for info in reading.listing.accounts { accounts[names.account(info.name), default: AccessContent(info.name)].info = info }
        for facts in reading.held.signIn { accounts[names.account(facts.account), default: AccessContent(facts.account)].signIn = facts }
        for held in reading.held.grants {
            let holder = held.grant.holder
            accounts[names.account(holder), default: AccessContent(holder)].add(held, names)
        }
        for membership in reading.memberships + reading.held.grantableRoles {
            let member = membership.member
            accounts[names.account(member), default: AccessContent(member)].add(membership, as: names.account(membership.role))
        }
        for later in reading.held.later {
            var bare = later
            bare.privileges = []
            for privilege in later.privileges {
                let unit = LaterUnit(
                    maker: names.account(later.maker), schema: later.schema.map { Array($0.utf8) }, isForSequences: later.isForSequences,
                    privilege: privilege
                )
                accounts[names.account(later.holder), default: AccessContent(later.holder)].later[unit] = bare
            }
        }
        self.reading = reading
        self.names = names
        self.accounts = accounts
        everyone = Set(reading.listing.scope.everyone.map(names.account))
        // A login is a member of its user and of nothing else in a database.
        // `dbo` is there for the owner, and `guest` for any login.
        let users = reading.memberships.filter { membership in
            membership.member.database == nil && membership.role.database != nil && !membership.role.isEveryone
                && !["dbo", "guest"].contains(membership.role.name)
        }
        logins = Dictionary(users.map { (names.account($0.role), names.account($0.member)) }) { first, _ in first }
        gaps = reading.held.gaps.filter { gap in
            switch gap.subject {
            case .database, .otherDatabases, .signInRules, .otherKinds: false
            // What an engine does not have hides nothing.
            case .accounts, .signIn, .grants, .tables, .programs, .files, .parameters, .trustedDatabases, .laterGrants:
                gap.cause != .reason(.engineHasNone)
            }
        }
    }

    /// Why something that this side does not show can be there all the same,
    /// nil when it is known to be missing.
    /// - Parameters:
    ///   - subject: what it is a part of, nil for an account.
    ///   - inDatabase: whether it belongs to a database of SQL Server and not
    ///     to the server.
    func hiding(_ subject: AccessGap.Subject? = nil, inDatabase: Bool) -> AccessGap.Cause? {
        gaps.first { gap in
            gap.subject == .accounts ? Self.hidesAccounts(gap.cause, inDatabase: inDatabase, of: names.product) : gap.subject == subject
        }?.cause
    }

    private static func hidesAccounts(_ cause: AccessGap.Cause, inDatabase: Bool, of product: AccessScope.Product) -> Bool {
        switch (product, cause) {
        // The right to see what is in one database, which hides no login.
        case (.sqlServer, .reason(.missingRight("VIEW DEFINITION"))): inDatabase
        // Only the logins are in `master`.
        case (.azureSQLDatabase, .keptIn), (.azureSQLDatabase, .notRead): !inDatabase
        default: true
        }
    }

    /// Why a login of `account`, a user of this side, can be there without
    /// being seen. Nil where there is none, or where it would be listed. For
    /// one of Microsoft Entra ID the server does not say which.
    func hidingLogin(of account: AccountInfo) -> AccessGap.Cause? {
        guard account.name.database != nil else { return nil }
        let isOpen = switch account.kind {
        case .entraUser, .entraGroup: true
        case .password, .windowsUser, .windowsGroup, .external, .role, .databaseUser: false
        }
        let cause = isOpen || account.hasHiddenLogin ? hiding(inDatabase: false) : nil
        return cause ?? (account.hasHiddenLogin ? .reason(.notGiven) : nil)
    }

    /// Memberships that could not be read are a gap of `grants` and an empty
    /// list, since one statement gives them all.
    var roleSubject: AccessGap.Subject? { reading.memberships.isEmpty ? .grants : nil }

    /// Whether `key` is an account of this side: one of the list, or a user
    /// that a login opens.
    func lists(_ key: CommonName) -> Bool { accounts[key]?.info != nil || logins[key] != nil }

    /// Whether the kind of server does not have the subject at all.
    func hasNone(of subject: AccessGap.Subject) -> Bool {
        reading.held.gaps.contains(AccessGap(subject, .reason(.engineHasNone)))
    }

    /// Why a part that concerns no single account was not read in full.
    func cause(of subject: AccessGap.Subject) -> AccessGap.Cause? { gaps.first { $0.subject == subject }?.cause }

    var release: String? { names.product.release(reading.held.version) }

    /// Why a grant that the other side has can be here all the same, or more
    /// objects of a count.
    func hiding(_ grant: AccessGrant, inDatabase: Bool) -> AccessGap.Cause? {
        let subject = self.subject(of: grant)
        // A server without the programs still has `master`, and nobody asks
        // there who holds rights on all of it.
        if subject == .programs, grant.object.level == .database, hasNone(of: .programs) { return .reason(.engineHasNone) }
        return hiding(subject, inDatabase: inDatabase)
    }

    private func subject(of grant: AccessGrant) -> AccessGap.Subject {
        if names.isOnPrograms(grant) { return .programs }
        let object = grant.object
        switch object.level {
        case .server: return object.classWord == "PARAMETER" ? .parameters : .grants
        case .database, .schema, .principal: return .grants
        case .table, .column: return .tables
        case .routine:
            guard object.name != nil, case .postgres = names.product else { return .tables }
            return .files
        }
    }
}

// MARK: Both sides

private struct AccessMatching {
    typealias Comparison = AccessComparison
    typealias Side = AccessComparison.Side
    typealias Change = AccessComparison.Change
    typealias Difference = AccessComparison.Difference

    let source: AccessSide
    let target: AccessSide

    func side(_ side: Side) -> AccessSide { side == .source ? source : target }

    func entry(_ key: CommonName) -> Comparison.Entry {
        let name = (source.accounts[key] ?? target.accounts[key])?.name ?? key.name
        let one = source.accounts[key] ?? AccessContent(name), other = target.accounts[key] ?? AccessContent(name)
        let inDatabase = key.name.database != nil
        let logins = (source: source.logins[key]?.name, target: target.logins[key]?.name)
        // Of a holder that no list has, only what it holds can be missing.
        // Everybody is on each server.
        if !key.name.isEveryone, source.lists(key) && target.accounts[key] == nil || target.lists(key) && source.accounts[key] == nil {
            let lacking: Side = source.accounts[key] == nil ? .source : .target
            let outcome: Comparison.Outcome = side(lacking).hiding(inDatabase: inDatabase).map { .notCompared($0) }
                ?? (lacking == .target ? .onlyInSource : .onlyInTarget)
            return Comparison.Entry(
                id: key.name, name: name, source: one.info, target: other.info, sourceLogin: logins.source, targetLogin: logins.target,
                outcome: outcome, facts: [], roles: [], grants: [], later: [], gaps: []
            )
        }
        let facts = self.facts(key, one, other), roles = self.roles(one, other, inDatabase: inDatabase)
        let grants = self.grants(one, other, inDatabase: inDatabase), later = self.later(one, other)
        let signsIn = one.info?.canSignIn == true || other.info?.canSignIn == true
        let gaps = Side.allCases.flatMap { side in
            self.side(side).gaps.filter { gap in
                guard gap.cause.isOfOneReading, gap.subject != .trustedDatabases else { return false }
                return gap.subject != .signIn || signsIn
            }.map { Comparison.Gap(side: side, gap: $0) }
        }
        let changes = facts.map(\.change) + roles.map(\.change) + grants.map(\.change) + later.map(\.change)
        let isOpenedByAnother = if let one = logins.source, let other = logins.target { one != other } else { false }
        return Comparison.Entry(
            id: key.name, name: name, source: one.info, target: other.info, sourceLogin: logins.source, targetLogin: logins.target,
            outcome: isOpenedByAnother ? .different : Self.outcome(changes, gaps), facts: facts, roles: roles, grants: grants, later: later, gaps: gaps
        )
    }

    private static func outcome(_ changes: [Change], _ gaps: [Comparison.Gap]) -> Comparison.Outcome {
        var open: [AccessGap.Cause] = []
        for change in changes {
            guard case .notCompared(let cause) = change else { return .different }
            open.append(cause)
        }
        return AccessGap.Cause.foremost(open.isEmpty ? gaps.map(\.gap.cause) : open).map { .notCompared($0) } ?? .equal
    }

    /// For what `lacking` does not show, with the cause why it can be there.
    private static func missing(from lacking: Side, unless cause: AccessGap.Cause?) -> Change {
        if let cause { return .notCompared(cause) }
        return lacking == .target ? .onlyInSource : .onlyInTarget
    }

    // MARK: The account itself

    private func facts(_ key: CommonName, _ one: AccessContent, _ other: AccessContent) -> [Difference<Comparison.Fact>] {
        guard !key.name.isEveryone, one.info != nil || other.info != nil else { return [] }
        var found: [Difference<Comparison.Fact>] = []
        func add(_ source: Comparison.Fact?, _ target: Comparison.Fact?, unless cause: AccessGap.Cause?) {
            guard source != target else { return }
            found.append(Difference(source: source, target: target, change: cause.map { .notCompared($0) } ?? .different))
        }
        guard let first = one.info, let second = other.info else {
            let (listing, lacking) = one.info == nil ? (target, source) : (source, target)
            // A side that cannot see the logins lists every user, also one
            // that a login opens. The list of the other side leaves that out.
            add(
                one.info.map { .kind($0.kind) }, other.info.map { .kind($0.kind) },
                unless: (one.info ?? other.info).flatMap(listing.hidingLogin(of:)) ?? lacking.hiding(inDatabase: key.name.database != nil)
            )
            return found
        }

        // Without a view of the logins nobody can tell who is in `sysadmin`.
        // Only the answer yes is certain then.
        func doubt(_ isYes: Bool) -> AccessGap.Cause? { side(isYes ? .target : .source).hiding(inDatabase: false) }
        let hidden = first.hasHiddenLogin ? source.hidingLogin(of: first) : second.hasHiddenLogin ? target.hidingLogin(of: second) : nil
        let areUsers = if case .databaseUser = first.kind, case .databaseUser = second.kind { true } else { false }
        if areUsers, first.kind == second.kind, first.hasHiddenLogin != second.hasHiddenLogin {
            // One was made without a login, which every reader is told.
            found.append(Difference(source: .kind(first.kind), target: .kind(second.kind), change: .different))
        } else {
            add(.kind(first.kind), .kind(second.kind), unless: areUsers ? hidden : nil)
        }
        add(.isAdministrator(first.isAdministrator), .isAdministrator(second.isAdministrator), unless: doubt(first.isAdministrator))
        add(.canSignIn(first.canSignIn), .canSignIn(second.canSignIn), unless: hidden)
        if case .mysql = source.names.product {
            add(.isForEveryone(source.everyone.contains(key)), .isForEveryone(target.everyone.contains(key)), unless: nil)
        }

        let areAlike = first.kind == second.kind && first.canSignIn && second.canSignIn
        /// What one side did not ask is no difference. Where nobody signs in,
        /// or in another way, there was nothing to ask.
        func addAnswers(_ source: Comparison.Fact?, _ target: Comparison.Fact?) {
            let lacking: Side? = source == nil || source == .expiry(.byServerDefault(days: nil)) ? .source
                : target == nil || target == .expiry(.byServerDefault(days: nil)) ? .target : nil
            guard let lacking, Self.isOpen(source, target) else { return add(source, target, unless: nil) }
            guard areAlike else { return }
            add(source, target, unless: side(lacking).hiding(.signIn, inDatabase: key.name.database != nil) ?? .reason(.notGiven))
        }
        let (asked, answered) = (one.signIn, other.signIn)
        addAnswers(asked?.hasEmptyPassword.map { .hasEmptyPassword($0) }, answered?.hasEmptyPassword.map { .hasEmptyPassword($0) })
        addAnswers(asked?.expiry.map { .expiry($0) }, answered?.expiry.map { .expiry($0) })
        addAnswers(asked?.followsPolicy.map { .followsPolicy($0) }, answered?.followsPolicy.map { .followsPolicy($0) })
        return found
    }

    func unanswered() -> [Comparison.Question: Int] {
        func hasPassword(_ content: AccessContent) -> Bool { content.info.map { $0.kind == .password && $0.canSignIn } ?? false }
        // `HeldAccess` has no answer about a policy on other engines.
        let hasPolicy = switch source.names.product {
        case .sqlServer, .azureSQLDatabase: true
        case .postgres, .mysql, .mariadb: false
        }
        let unknownDefault = SignInFacts.Expiry.byServerDefault(days: nil)
        var counts: [Comparison.Question: Int] = [:]
        for (key, one) in source.accounts where hasPassword(one) {
            guard let other = target.accounts[key], hasPassword(other) else { continue }
            let (asked, answered) = (one.signIn, other.signIn)
            if asked?.hasEmptyPassword == nil, answered?.hasEmptyPassword == nil { counts[.isEmpty, default: 0] += 1 }
            if asked?.expiry == nil, answered?.expiry == nil { counts[.expiry, default: 0] += 1 }
            if asked?.expiry == unknownDefault, answered?.expiry == unknownDefault { counts[.defaultLifetime, default: 0] += 1 }
            if hasPolicy, asked?.followsPolicy == nil, answered?.followsPolicy == nil { counts[.followsPolicy, default: 0] += 1 }
        }
        return counts
    }

    /// Whether one of the two says too little to be compared: nothing, or that
    /// the default of the server holds and not how long it is.
    private static func isOpen(_ source: Comparison.Fact?, _ target: Comparison.Fact?) -> Bool {
        switch (source, target) {
        case (nil, _), (_, nil): true
        case (.expiry(.byServerDefault)?, .expiry(.byServerDefault)?): true
        default: false
        }
    }

    // MARK: Roles

    private func roles(_ one: AccessContent, _ other: AccessContent, inDatabase: Bool) -> [Difference<RoleMembership>] {
        let keys = Set(one.roles.keys).union(other.roles.keys).sorted(by: CommonName.isInOrder)
        return keys.compactMap { role -> Difference<RoleMembership>? in
            let inDatabase = inDatabase || role.name.database != nil
            let (first, second) = (one.roles[role], other.roles[role])
            let change: Change
            if let first, let second {
                // Before PostgreSQL 16 a membership does not say it.
                let settable = [first, second].compactMap(\.allowsSetRole)
                if first.isActive != second.isActive || first.isDefault != second.isDefault || Set(settable).count > 1 {
                    change = .different
                } else if first.isGrantable != second.isGrantable {
                    // The right to grant can be in a row of its own.
                    let lacking: Side = first.isGrantable ? .target : .source
                    change = side(lacking).hiding(inDatabase: inDatabase).map { .notCompared($0) } ?? .different
                } else {
                    return nil
                }
            } else {
                let lacking: Side = first == nil ? .source : .target
                change = Self.missing(from: lacking, unless: side(lacking).hiding(side(lacking).roleSubject, inDatabase: inDatabase))
            }
            return Difference(source: first, target: second, change: change)
        }
    }

    // MARK: Grants

    private func grants(_ one: AccessContent, _ other: AccessContent, inDatabase: Bool) -> [Difference<HeldGrant>] {
        let changed = Set(one.grants.keys).union(other.grants.keys).compactMap { unit -> (unit: AccessUnit, bare: Difference<HeldGrant>)? in
            let (first, second) = (one.grants[unit], other.grants[unit])
            guard let change = self.change(first, second, inDatabase: inDatabase) else { return nil }
            return (unit, Difference(source: first, target: second, change: change))
        }
        var gathered = GatheredPrivileges<AccessUnit, HeldGrant>()
        for (unit, bare) in changed.sorted(by: { AccessUnit.isInOrder($0.unit, $1.unit) }) {
            var base = unit
            base.privilege = ""
            gathered.add(
                (source: one.ownWords[unit] ?? unit.privilege, target: other.ownWords[unit] ?? unit.privilege), of: base, bare
            )
        }
        return gathered.differences { $0.grant.privileges = $1 }
    }

    private func change(_ one: HeldGrant?, _ other: HeldGrant?, inDatabase: Bool) -> Change? {
        guard let one, let other else {
            guard let grant = (one ?? other)?.grant else { return nil }
            let lacking: Side = one == nil ? .source : .target
            return Self.missing(from: lacking, unless: side(lacking).hiding(grant, inDatabase: inDatabase))
        }
        guard let count = one.count, let counted = other.count else { return nil }
        guard count != counted else {
            guard !source.names.areSame(one.example, other.example) else { return nil }
            let causes = [source, target].compactMap { $0.hiding(one.grant, inDatabase: inDatabase) }
            // Each has one object that the other lacks, unless both have more.
            if count == 1, causes.count < 2 { return .different }
            // Servers that sort text by different rules can put another one of
            // the same objects first.
            return .notCompared(AccessGap.Cause.foremost(causes) ?? .reason(.cannotCompare))
        }
        // A side that was read in part has at least so many.
        let lower = side(count < counted ? .source : .target)
        return lower.hiding(one.grant, inDatabase: inDatabase).map { .notCompared($0) } ?? .counts(source: count, target: counted)
    }

    private func later(_ one: AccessContent, _ other: AccessContent) -> [Difference<LaterGrant>] {
        var gathered = GatheredPrivileges<LaterUnit, LaterGrant>()
        for unit in Set(one.later.keys).union(other.later.keys).sorted(by: LaterUnit.isInOrder) {
            let (first, second) = (one.later[unit], other.later[unit])
            guard first == nil || second == nil else { continue }
            var base = unit
            base.privilege = ""
            let lacking: Side = first == nil ? .source : .target
            let change = Self.missing(from: lacking, unless: side(lacking).hiding(.laterGrants, inDatabase: false))
            gathered.add((source: unit.privilege, target: unit.privilege), of: base, Difference(source: first, target: second, change: change))
        }
        return gathered.differences { $0.privileges = $1 }
    }

    // MARK: The server

    func serverFacts() -> [Difference<Comparison.ServerFact>] {
        var found: [Difference<Comparison.ServerFact>] = []
        func add(_ source: Comparison.ServerFact, _ target: Comparison.ServerFact) {
            if source != target { found.append(Difference(source: source, target: target, change: .different)) }
        }
        let (first, second) = (source.reading.listing.scope, target.reading.listing.scope)
        add(.everyoneIsActive(first.everyoneIsActive), .everyoneIsActive(second.everyoneIsActive))
        if case .mysql(let matches) = first.product, case .mysql(let others) = second.product {
            add(.matchesWildcards(matches), .matchesWildcards(others))
        }

        let (one, other) = (source.reading.held.canStartPrograms, target.reading.held.canStartPrograms)
        if let one, let other {
            add(.canStartPrograms(one), .canStartPrograms(other))
        } else if let known = one ?? other {
            let lacking: Side = one == nil ? .source : .target
            let hasNone = side(lacking).hasNone(of: .programs)
            // Switched off on one side and missing on the other is the same.
            guard known || !hasNone else { return found }
            found.append(Difference(
                source: one.map { .canStartPrograms($0) }, target: other.map { .canStartPrograms($0) },
                change: Self.missing(from: lacking, unless: hasNone ? nil : side(lacking).cause(of: .programs) ?? .reason(.notGiven))
            ))
        }
        return found
    }

    func trustedDatabases() -> [Difference<TrustedDatabase>] {
        guard !source.hasNone(of: .trustedDatabases), !target.hasNone(of: .trustedDatabases) else { return [] }
        func byName(_ side: AccessSide) -> [String: TrustedDatabase] {
            Dictionary(side.reading.held.trustedDatabases.map { (side.names.trustedDatabase($0.name), $0) }) { first, _ in first }
        }
        let (one, other) = (byName(source), byName(target))
        return Set(one.keys).union(other.keys).sorted().compactMap { name in
            let (first, second) = (one[name], other[name])
            let change: Change
            if let first, let second {
                guard first.isOwnerAdministrator != second.isOwnerAdministrator else { return nil }
                let unknown = first.isOwnerAdministrator == nil ? source : second.isOwnerAdministrator == nil ? target : nil
                change = unknown.map { .notCompared($0.cause(of: .trustedDatabases) ?? .reason(.notGiven)) } ?? .different
            } else {
                let lacking: Side = first == nil ? .source : .target
                change = Self.missing(from: lacking, unless: side(lacking).cause(of: .trustedDatabases))
            }
            return Difference(source: first, target: second, change: change)
        }
    }

    func releases() -> Difference<String>? {
        let (one, other) = (source.release, target.release)
        guard one != other else { return nil }
        // MySQL gives its version with the settings for passwords.
        func cause(_ unknown: AccessSide) -> AccessGap.Cause {
            switch unknown.names.product {
            case .mysql, .mariadb: unknown.cause(of: .signIn) ?? .reason(.notGiven)
            case .postgres, .sqlServer, .azureSQLDatabase: .reason(.notGiven)
            }
        }
        let unknown = one == nil ? source : other == nil ? target : nil
        return Difference(source: one, target: other, change: unknown.map { .notCompared(cause($0)) } ?? .different)
    }

    func haveSameRelease() -> Bool? {
        guard let one = source.release, let other = target.release else { return nil }
        return one == other
    }
}

/// Puts the privileges of one object that came out alike into one difference.
private struct GatheredPrivileges<Base: Hashable, Value: Sendable & Equatable> {
    /// The words of the source and those of the target.
    typealias Words = (source: String, target: String)

    private var groups: [(bare: AccessComparison.Difference<Value>, privileges: [Words])] = []
    private var places: [Base: [Int]] = [:]

    mutating func add(_ privilege: Words, of base: Base, _ bare: AccessComparison.Difference<Value>) {
        let words = privilege.source.isEmpty ? [] : [privilege]
        if let index = places[base]?.first(where: { groups[$0].bare == bare }) {
            groups[index].privileges += words
        } else {
            places[base, default: []].append(groups.count)
            groups.append((bare, words))
        }
    }

    func differences(_ fill: (inout Value, [String]) -> Void) -> [AccessComparison.Difference<Value>] {
        groups.map { group in
            var difference = group.bare
            if var value = difference.source {
                fill(&value, group.privileges.map(\.source))
                difference.source = value
            }
            if var value = difference.target {
                fill(&value, group.privileges.map(\.target))
                difference.target = value
            }
            return difference
        }
    }
}

// MARK: The same by another way

/// Whether an account comes to the same privileges through other roles.
private struct AccessReach {
    /// A role of the server can give more than its grants say, so it only
    /// equals itself.
    private enum Part: Hashable {
        case role(CommonName, isActive: Bool)
        case named(AccessUnit, isOwn: Bool)
        case counted(AccessUnit, Int, first: [UInt8]?, isActive: Bool)
    }

    private let matching: AccessMatching
    private let everyoneIsTheSame: Bool
    private let source: AccessResolver
    private let target: AccessResolver
    /// A role with thousands of grants can have thousands of members, and each
    /// member adds up all of them.
    private var stepsLeft = 2_000_000

    init(_ matching: AccessMatching, outcomes: [(key: CommonName, entry: AccessComparison.Entry)]) {
        self.matching = matching
        // Which roles an account is in depends on no rule of the engine.
        func resolver(_ side: AccessSide) -> AccessResolver {
            AccessResolver(
                scope: side.reading.listing.scope, rules: AccessRules(owningCovers: []), accounts: [], memberships: side.reading.memberships
            )
        }
        source = resolver(matching.source)
        target = resolver(matching.target)
        var shared = matching.source.everyone.union(matching.target.everyone)
        for (side, resolver) in [(matching.source, source), (matching.target, target)] {
            for everyone in side.reading.listing.scope.everyone {
                shared.formUnion(resolver.roles(of: everyone).map { side.names.account($0.name) })
            }
        }
        everyoneIsTheSame = matching.source.everyone == matching.target.everyone
            && matching.source.reading.listing.scope.everyoneIsActive == matching.target.reading.listing.scope.everyoneIsActive
            && outcomes.allSatisfy { $0.entry.outcome == .equal || !shared.contains($0.key) }
    }

    /// Whether nothing but its roles and grants tells the account apart, and
    /// all of them are known. The right to hand a role on, or to change to it,
    /// is one to that role.
    func isWorthAsking(_ entry: AccessComparison.Entry) -> Bool {
        guard everyoneIsTheSame, entry.outcome == .different, !entry.roles.isEmpty, entry.facts.isEmpty, entry.later.isEmpty,
              entry.gaps.isEmpty else { return false }
        let memberships = entry.roles.flatMap { [$0.source, $0.target] }.compactMap { $0 }
        return memberships.allSatisfy { !$0.isGrantable } && Set(memberships.map(\.allowsSetRole)).count == 1
            && (entry.roles.map(\.change) + entry.grants.map(\.change)).allSatisfy {
                if case .notCompared = $0 { false } else { true }
            }
    }

    mutating func isTheSame(for key: CommonName) -> Bool {
        guard let one = parts(of: key, matching.source, source), let other = parts(of: key, matching.target, target) else { return false }
        return one == other
    }

    /// Nil when it cannot be told.
    private mutating func parts(of key: CommonName, _ side: AccessSide, _ resolver: AccessResolver) -> [Part: Int]? {
        guard stepsLeft >= 0, let account = side.accounts[key] else { return nil }
        var parts: [Part: Int] = [:]
        for way in [MembershipPath(path: [account.name], isActive: true)] + resolver.roles(of: account.name) {
            let holder = side.names.account(way.name), isOwn = holder == key
            let content = side.accounts[holder]
            stepsLeft -= 1 + (content?.grants.count ?? 0)
            guard stepsLeft >= 0 else { return nil }
            let info = content?.info
            if !isOwn, info == nil || info?.isSystem == true || info?.isAdministrator == true {
                parts[.role(holder, isActive: way.isActive)] = 1
            }
            for (unit, held) in content?.grants ?? [:] {
                if case .mysql = side.names.product, unit.kind == .denied {
                    // It takes away what the same holder has, and nothing else.
                    return nil
                }
                if let count = held.count {
                    parts[.counted(unit, count, first: side.names.example(held.example), isActive: way.isActive), default: 0] += 1
                } else {
                    // The attributes of a PostgreSQL role are not inherited.
                    var isAttribute = false
                    if case .postgres = side.names.product { isAttribute = unit.level == .server && held.grant.object.classWord == nil }
                    let part = Part.named(unit, isOwn: isAttribute && isOwn)
                    parts[part] = max(parts[part] ?? 0, way.isActive ? 2 : 1)
                }
            }
        }
        return parts
    }
}
