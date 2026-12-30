import BerryDriverKit
import Foundation

/// What all accounts of a server can do that a person should know of, and what
/// of it was not looked at.
public struct AccessReview: Sendable {
    /// What one rule came to.
    public enum Outcome: Sendable, Equatable {
        /// So many entries of `risks`. The gaps of `held` can hide more.
        case found(Int)
        /// Among all accounts, with everything read that the rule weighs.
        case nothingFound
        /// In the one database that was read. The others are not checked.
        case nothingFoundIn(database: String)
        /// Among so many accounts, not all that there are. `missing` is the
        /// right without which the server hides the others, and `database` the
        /// only one that was read, where that matters too.
        case nothingFoundAmong(Int, missing: String?, database: String?)
        case notChecked(AccessGap.Cause)
        /// The engine has no such thing.
        case engineHasNone
    }

    /// A role with more members than this is one entry.
    static let mostMembers = 20

    public let listing: AccountListing
    public let memberships: [RoleMembership]
    public let held: HeldAccess
    /// By kind, and by name within one.
    public let risks: [AccessRisk]
    /// Has every kind.
    public let outcomes: [AccessRisk.Kind: Outcome]
    public let readAt: Date
    /// What `remedy(for:dialect:)` looks things up in.
    let facts: RiskFacts
    let riskRules: (any RiskRules)?
    private let judge: OutcomeJudge

    init(listing: AccountListing, memberships: [RoleMembership], held: HeldAccess, rules: AccessRules, readAt: Date) {
        self.init(
            listing: listing, memberships: memberships, held: held, rules: rules, riskRules: listing.scope.product.riskRules, readAt: readAt
        )
    }

    init(
        listing: AccountListing, memberships: [RoleMembership], held: HeldAccess, rules: AccessRules, riskRules: (any RiskRules)?, readAt: Date
    ) {
        self.listing = listing
        self.memberships = memberships
        self.held = held
        self.readAt = readAt
        self.riskRules = riskRules
        let facts = RiskFacts(listing: listing, memberships: memberships, held: held, rules: rules)
        self.facts = facts
        var spread = RiskSpread(facts, riskRules)
        let found = riskRules?.findings(facts) ?? []
        // The administrators first: they are not listed again for what they
        // can do as such, those of one database for what is about it. What is
        // open to everyone is listed all the same: it says who gets in, and an
        // administrator without a name is the worst case. One that is an
        // administrator through a role is found with the members of that role:
        // SQL Server marks both.
        let isInherited = rules.administratorIsInherited
        let marked = facts.administrators.map { RiskFinding(kind: .administrator, holder: $0, isInherited: isInherited) }
        let throughRole: Set<AccountName> = isInherited
            ? Set(memberships.filter { $0.isActive && facts.administrators.contains($0.role) }.map(\.member)) : []
        spread.add(marked.filter { !throughRole.contains($0.holder) })
        spread.add(marked)
        spread.add(found.filter { $0.kind == .administrator && $0.reach == .server })
        spread.add(found.filter { $0.kind == .administrator && $0.reach != .server })
        spread.add(found.filter { $0.kind != .administrator })
        spread.addSignIn()
        risks = Self.inOrder(Array(spread.risks.values))
        let counts = Dictionary(grouping: risks, by: \.kind).mapValues(\.count)
        let judge = OutcomeJudge(listing: listing, held: held, checked: riskRules?.kinds ?? [])
        self.judge = judge
        outcomes = Dictionary(uniqueKeysWithValues: AccessRisk.Kind.allCases.map { kind in
            (kind, counts[kind].map { Outcome.found($0) } ?? judge.outcome(of: kind))
        })
    }

    /// The kinds of risk that `gap` keeps from a whole answer, in their order.
    /// `outcomes` names a gap only where nothing was found, but a kind with
    /// findings can lack more of them for the same reason.
    public func kinds(limitedBy gap: AccessGap) -> [AccessRisk.Kind] {
        AccessRisk.Kind.allCases.filter { outcomes[$0] != .engineHasNone && judge.isLimited($0, by: gap) }
    }

    private static func inOrder(_ risks: [AccessRisk]) -> [AccessRisk] {
        func detail(_ risk: AccessRisk) -> String {
            let object = risk.object
            let parts = [
                risk.account.database, risk.privilege, object?.database, object?.schema, object?.name, object?.column, risk.reach.database,
                risk.id.isActiveForMembers == nil ? "" : "members",
            ]
            return parts.map { $0 ?? "" }.joined(separator: "\n")
        }
        return risks.map { (risk: $0, name: $0.account.text, detail: detail($0)) }.sorted { one, other in
            if one.risk.kind != other.risk.kind { return one.risk.kind < other.risk.kind }
            if one.risk.isActive != other.risk.isActive { return one.risk.isActive }
            if one.name != other.name { return one.name.localizedStandardCompare(other.name) == .orderedAscending }
            return one.detail < other.detail
        }.map { $0.risk }
    }
}

// MARK: From the holder of a privilege to accounts

/// Finds who has what a rule found.
private struct RiskSpread {
    private struct Way {
        let account: AccountName
        let holder: AccessRisk.Holder
        let path: [AccountName]
        let isActive: Bool
        var members: [AccountName] = []
    }

    private struct Source: Hashable {
        let holder: AccountName
        let isInherited: Bool
    }

    private let facts: RiskFacts
    private let rules: (any RiskRules)?
    private let accounts: [AccountName: AccountInfo]
    /// A role can hold many privileges, and its members are looked up once.
    private var ways: [Source: [Way]] = [:]
    /// What each administrator has every right over.
    private var domains: [AccountName: Set<AccessObject>] = [:]
    private(set) var risks: [AccessRisk.ID: AccessRisk] = [:]

    init(_ facts: RiskFacts, _ rules: (any RiskRules)?) {
        self.facts = facts
        self.rules = rules
        accounts = Dictionary(facts.listing.accounts.map { ($0.name, $0) }) { first, _ in first }
    }

    mutating func add(_ findings: [RiskFinding]) {
        var found: [AccountName: Set<AccessObject>] = [:]
        for finding in findings {
            let reached = ways(to: Source(holder: finding.holder, isInherited: finding.isInherited))
                .filter { finding.kind == .openToEveryone || !isAdministrator($0.account, over: finding.reach) }
            if finding.kind == .administrator {
                for way in reached { found[way.account, default: []].insert(finding.reach) }
            }
            let members = reached.filter { $0.account != finding.holder }
            guard members.count > AccessReview.mostMembers else {
                for way in reached { add(finding, to: way) }
                continue
            }
            for own in reached where own.account == finding.holder { add(finding, to: own) }
            for (isActive, part) in Dictionary(grouping: members, by: { $0.isActive && finding.isActive }) {
                add(finding, to: Way(
                    account: finding.holder, holder: .role(members: part.count), path: [], isActive: isActive, members: part.map(\.account)
                ))
            }
        }
        domains.merge(found) { $0.union($1) }
    }

    /// Signing in is about the account itself, so an administrator is listed
    /// here as well: one with an empty password is the worst case.
    mutating func addSignIn() {
        func add(_ kind: AccessRisk.Kind, _ account: AccountName) {
            self.add(RiskFinding(kind: kind, holder: account), to: Way(account: account, holder: .account, path: [], isActive: true))
        }
        for answer in facts.held.signIn where accounts[answer.account]?.canSignIn != false {
            if answer.hasEmptyPassword == true { add(.emptyPassword, answer.account) }
            switch answer.expiry {
            case .never?, .byServerDefault(days: 0?)?: add(.neverExpires, answer.account)
            case .on?, .after?, .byServerDefault?, .expired?, nil: break
            }
        }
        for account in facts.listing.accounts where account.kind == .databaseUser(orphaned: true) { add(.orphaned, account.name) }
    }

    private mutating func add(_ finding: RiskFinding, to way: Way) {
        let risk = AccessRisk(
            kind: finding.kind, account: way.account, holder: way.holder, path: way.path, isActive: way.isActive && finding.isActive,
            privilege: finding.privilege, object: finding.object, reach: finding.reach, isSwitchedOff: finding.isSwitchedOff,
            isProviders: rules?.isProviders(way.account) ?? false, counted: finding.counted, isOwned: finding.isOwned, members: way.members
        )
        if let known = risks[risk.id], (known.isActive ? 0 : 1, known.path.count) <= (risk.isActive ? 0 : 1, risk.path.count) { return }
        risks[risk.id] = risk
    }

    private func isAdministrator(_ account: AccountName, over reach: AccessObject) -> Bool {
        guard let domain = domains[account] else { return false }
        return domain.contains(.server) || domain.contains(reach)
    }

    private mutating func ways(to source: Source) -> [Way] {
        if let known = ways[source] { return known }
        let holder = source.holder
        var found: [Way] = []
        if let own = self.holder(holder) { found.append(Way(account: holder, holder: own, path: [], isActive: isActive(holder))) }
        if !holder.isEveryone {
            for member in source.isInherited ? facts.resolver.members(of: holder) : facts.resolver.members(settingRole: holder) {
                guard let own = self.holder(member.name) else { continue }
                let path = Array(member.path.dropLast().reversed()) + [holder]
                found.append(Way(
                    account: member.name, holder: own, path: AccessEntry.shownRoles(path, of: member.name),
                    isActive: member.isActive && isActive(member.name)
                ))
            }
        }
        // A role whose members are unknown as well still has the privilege.
        if found.isEmpty, accounts[holder] == nil { found.append(Way(account: holder, holder: .unlisted, path: [], isActive: true)) }
        ways[source] = found
        return found
    }

    /// Everybody has a mandatory role of MySQL, which can still take a
    /// `SET ROLE`.
    private func isActive(_ name: AccountName) -> Bool {
        facts.scope.everyoneIsActive || !facts.scope.everyone.contains(name)
    }

    /// Nil for a role, which nobody uses but its members, for the user of a
    /// login, which is listed itself, and for an account of the server's own.
    private func holder(_ name: AccountName) -> AccessRisk.Holder? {
        if name.isEveryone { return .everyone }
        if let account = accounts[name] { return account.kind == .role || rules?.isInternal(account) == true ? nil : .account }
        if facts.resolver.hasMembers(name) { return nil }
        return .unlisted
    }
}

// MARK: From gaps to outcomes

/// Says what a rule without a finding came to. "Nothing found" takes that
/// nothing it weighs was left out.
private struct OutcomeJudge {
    /// What a gap means for one kind.
    private enum Effect {
        case none
        /// What the kind weighs was not read.
        case unread
        case someAccounts
        /// It was read in one database and not in the others.
        case oneDatabase
    }

    let listing: AccountListing
    let held: HeldAccess
    /// By the rules of the engine.
    let checked: Set<AccessRisk.Kind>

    private var product: AccessScope.Product { listing.scope.product }

    func outcome(of kind: AccessRisk.Kind) -> AccessReview.Outcome {
        if isAbsent(kind) { return .engineHasNone }
        if !isChecked(kind) { return .notChecked(.notRead) }
        var among: (count: Int, missing: String?)?, database: String?
        switch kind {
        case .emptyPassword, .neverExpires:
            let asked = signInAnswers(kind)
            if asked.count < asked.of { among = (asked.count, nil) }
        default: break
        }
        for gap in held.gaps {
            let effect = self.effect(of: gap, on: kind)
            if effect == .none { continue }
            // Nothing is hidden where there is nothing.
            if gap.cause == .reason(.engineHasNone) {
                // A server without these programs can still run others, as an
                // assembly or a script.
                if gap.subject == .programs, product == .azureSQLDatabase { return .engineHasNone }
                continue
            }
            switch effect {
            case .none: break
            case .unread: return .notChecked(gap.cause)
            case .someAccounts:
                var missing: String?
                if case .reason(.missingRight(let right)) = gap.cause { missing = right }
                among = (among?.count ?? listing.accounts.filter { $0.kind != .role }.count, among?.missing ?? missing)
            case .oneDatabase:
                guard let read = listing.scope.database else { return .notChecked(gap.cause) }
                database = read
            }
        }
        if let among {
            return among.count == 0 && !kind.isAboutPrivileges && kind != .orphaned
                ? .notChecked(.notRead) : .nothingFoundAmong(among.count, missing: among.missing, database: database)
        }
        return database.map { .nothingFoundIn(database: $0) } ?? .nothingFound
    }

    func isLimited(_ kind: AccessRisk.Kind, by gap: AccessGap) -> Bool {
        // Nothing is hidden where there is nothing.
        gap.cause != .reason(.engineHasNone) && isChecked(kind) && effect(of: gap, on: kind) != .none
    }

    /// Whether anything looks for the kind.
    private func isChecked(_ kind: AccessRisk.Kind) -> Bool { !kind.isAboutPrivileges || checked.contains(kind) }

    /// How many of the accounts that sign in with a password have an answer.
    private func signInAnswers(_ kind: AccessRisk.Kind) -> (count: Int, of: Int) {
        let answered = Set(held.signIn.filter { kind == .emptyPassword ? $0.hasEmptyPassword != nil : $0.expiry != nil }.map(\.account))
        let asked = listing.accounts.filter { $0.kind == .password && $0.canSignIn }
        return (asked.filter { answered.contains($0.name) }.count, asked.count)
    }

    /// Only what the engine does not have. What nobody looks at is not checked.
    private func isAbsent(_ kind: AccessRisk.Kind) -> Bool {
        switch product {
        // A user of a database without its login is one of SQL Server.
        case .postgres: kind == .orphaned
        // Neither has rules for single rows.
        case .mysql, .mariadb: kind == .orphaned || kind == .passesRowSecurity
        case .sqlServer, .azureSQLDatabase: false
        }
    }

    private func effect(of gap: AccessGap, on kind: AccessRisk.Kind) -> Effect {
        switch gap.subject {
        case .accounts: isLostWithAccounts(kind, gap.cause) ? .unread : hidesAccounts ? .someAccounts : .none
        case .signIn: kind == .emptyPassword || kind == .neverExpires ? .unread : .none
        case .grants: kind.isAboutPrivileges ? .unread : .none
        case .tables: isGivenByTables(kind) ? .unread : .none
        case .programs: kind == .runsPrograms ? .unread : .none
        // Who reaches the files of the server can become a superuser by them
        // (https://www.postgresql.org/docs/current/predefined-roles.html).
        case .files: kind == .reachesFiles || kind == .canBecomeAdministrator ? .unread : .none
        // Some settings are a command that the server gives to a shell, and
        // others a library that it loads
        // (https://www.postgresql.org/docs/current/runtime-config-wal.html#GUC-ARCHIVE-COMMAND).
        case .parameters: kind == .runsPrograms || kind == .canBecomeAdministrator ? .unread : .none
        case .trustedDatabases: kind == .canBecomeAdministrator ? .unread : .none
        case .laterGrants: kind == .openToEveryone ? .unread : .none
        case .database, .otherDatabases: isHeldInDatabases(kind) ? .oneDatabase : .none
        // Always there, and shown by themselves: no rule weighs them.
        case .signInRules, .otherKinds: .none
        }
    }

    /// Whether a gap about the accounts means that some are missing.
    /// PostgreSQL lists every role to everybody
    /// (https://www.postgresql.org/docs/current/view-pg-roles.html).
    private var hidesAccounts: Bool { if case .postgres = product { false } else { true } }

    /// Whether the kind cannot be told of any account while some are missing.
    private func isLostWithAccounts(_ kind: AccessRisk.Kind, _ cause: AccessGap.Cause) -> Bool {
        switch product {
        // Every role is there. What is missing is which roles an account may
        // grant itself, or which catalogs the server hides.
        case .postgres: kind.isAboutPrivileges
        case .mysql, .mariadb: false
        // A user whose login is hidden looks the same as one that lost it. In
        // Azure SQL Database no login is seen at all.
        case .sqlServer: kind == .orphaned && cause == .reason(.missingRight("VIEW ANY DEFINITION"))
        case .azureSQLDatabase: kind == .orphaned
        }
    }

    /// On MySQL and MariaDB the accounts and the libraries of functions are in
    /// tables of `mysql`, so a grant on one of them can be enough
    /// (https://dev.mysql.com/doc/refman/8.4/en/system-schema.html).
    private func isGivenByTables(_ kind: AccessRisk.Kind) -> Bool {
        switch product {
        case .mysql, .mariadb: kind == .openToEveryone || kind == .canBecomeAdministrator || kind == .runsPrograms
        // `pg_authid` has the hashes of the passwords.
        case .postgres: kind == .openToEveryone || kind == .canBecomeAdministrator
        case .sqlServer, .azureSQLDatabase: kind == .openToEveryone
        }
    }

    /// Whether the kind also weighs what is held inside a database, which was
    /// read in one alone.
    private func isHeldInDatabases(_ kind: AccessRisk.Kind) -> Bool {
        switch product {
        // Roles and their attributes belong to the whole server. The functions
        // that open files are granted in each database.
        case .postgres: kind == .openToEveryone || kind == .reachesFiles || kind == .canBecomeAdministrator
        case .mysql, .mariadb: false
        case .sqlServer, .azureSQLDatabase:
            switch kind {
            // The right to run external scripts is one of each database.
            case .administrator, .canBecomeAdministrator, .runsPrograms, .openToEveryone, .passesRowSecurity, .orphaned: true
            case .changesAccounts, .reachesFiles, .emptyPassword, .neverExpires: false
            }
        }
    }
}

extension AccessRisk.Kind {
    /// The others are about how an account signs in.
    var isAboutPrivileges: Bool {
        switch self {
        case .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone, .passesRowSecurity: true
        case .emptyPassword, .neverExpires, .orphaned: false
        }
    }
}
