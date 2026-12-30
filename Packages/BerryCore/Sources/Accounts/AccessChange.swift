import BerryDriverKit

/// The facts about one account from which every change of its access is
/// planned, without asking the server again.
public struct AccessChangePlanner: Sendable {
    public let account: AccountInfo
    public let scope: AccessScope
    public let basis: AccessChangeBasis
    private let dialect: any AccessChanging

    public init(account: AccountInfo, scope: AccessScope, basis: AccessChangeBasis, dialect: any AccessChanging) {
        self.account = account
        self.scope = scope
        self.basis = basis
        self.dialect = dialect
    }

    public var places: [AccessObject] { basis.facts.places }
    public var asksAboutLaterTables: Bool { dialect.asksAboutLaterTables }

    /// The reader signed in with the account, or has rights through it.
    public var concernsReader: Bool {
        if scope.isReader(account.name) { return true }
        return resolver(basis).members(of: account.name).contains { $0.name == scope.reader }
    }

    public func access(to place: AccessObject) -> PlaceAccess {
        resolver(basis).access(to: place, of: account, grants: basis.grants)
    }

    public func change(_ preset: AccessPreset, in place: AccessObject, includesLater: Bool = false) -> AccessChange {
        let request = AccessRequest(account: account, place: place, preset: preset, includesLater: includesLater)
        let proposal = dialect.proposal(for: request, basis: basis, scope: scope)
        let after = proposal.edits.reduce(basis) { $0.applying($1) }
        let resolved = resolver(after)
        let result = resolved.access(to: place, of: account, grants: after.grants)
        // The database user of a login is the login itself.
        let users = resolved.roles(of: account.name).filter { AccessEntry.shownRoles($0.path, of: account.name).isEmpty }.map(\.name)
        let replaced = Set(proposal.replaced.map(GrantKey.init))
        let own = after.grants.filter { grant in
            guard grant.kind == .granted, grant.holder == account.name || users.contains(grant.holder) else { return false }
            if grant.object.isInside(place) || grant.object == place { return true }
            // MySQL keeps a grant with its wildcards or with them escaped.
            guard place.level == .database, grant.object.level == .database, !replaced.contains(GrantKey(grant)) else { return false }
            return scope.covers(grant.object.database ?? "", database: place.database ?? "")
        }
        return AccessChange(
            request: request, proposal: proposal, before: access(to: place), after: result,
            lacking: hasTables(in: place) ? result.lacking(AccessChange.wanted(preset)) : [], own: own, members: members
        )
    }

    /// Who has the rights of the account too, because it is a role for them.
    /// The login of a database user is not one of them.
    private var members: [AccountName] {
        resolver(basis).members(of: account.name).map(\.name).filter { account.name.database == nil || $0.database != nil }
    }

    /// Whether there is a table to have access to, as far as it is known:
    /// where grants on a database or a schema hold for later tables too, its
    /// tables are not read.
    private func hasTables(in place: AccessObject) -> Bool {
        guard dialect.asksAboutLaterTables else { return true }
        return basis.facts.relations.contains { relation in
            !relation.isSequence && (place.schema == nil || relation.schema == place.schema)
        }
    }

    private func resolver(_ basis: AccessChangeBasis) -> AccessResolver {
        AccessResolver(scope: scope, rules: dialect.accessRules, accounts: basis.accounts, memberships: basis.memberships)
    }
}

/// A change of one account's access as it is shown before it is made.
public struct AccessChange: Sendable {
    public let request: AccessRequest
    public let proposal: AccessProposal
    /// The access as it was read, and as it is once every statement ran.
    public let before: PlaceAccess
    public let after: PlaceAccess
    /// What the account was to be able to do and cannot do to any table here.
    public let lacking: Set<AccessVerb>
    /// What the account holds itself here afterwards, on routines too.
    public let own: [AccessGrant]
    /// The accounts the change reaches with this one.
    public let members: [AccountName]

    public var statements: [String] { proposal.edits.map(\.sql) }

    public var canApply: Bool { proposal.refusal == nil && proposal.missing.isEmpty && !proposal.edits.isEmpty }

    /// Something of the account's own is taken away, or may be.
    public var takesAccess: Bool {
        if !proposal.doubtful.isEmpty || !proposal.replaced.isEmpty || !proposal.takenLater.isEmpty { return true }
        return proposal.edits.contains { !$0.takes.isEmpty || !$0.leaves.isEmpty }
    }

    /// The ways to more than is wanted that are there afterwards, and those
    /// of them that a statement names and may take away after all. Without
    /// the grants that come into use, or go out of it, only by the change.
    public var staying: (certain: [PlaceAccess.Source], doubtful: [PlaceAccess.Source]) {
        let apart = Set((proposal.uncovered + proposal.replaced).map(GrantKey.init))
        let (certain, doubtful) = remaining
        return (certain.filter { !apart.contains(GrantKey($0.entry.grant)) }, doubtful)
    }

    /// Every way to more than is wanted that the catalog lists afterwards.
    private var remaining: (certain: [PlaceAccess.Source], doubtful: [PlaceAccess.Source]) {
        let named = Set(proposal.doubtful.map(GrantKey.init))
        let all = after.sources(beyond: wanted)
        return (
            all.filter { !named.contains(GrantKey($0.entry.grant)) }, all.filter { named.contains(GrantKey($0.entry.grant)) }
        )
    }

    /// What `actual`, the access the server has once the change was made,
    /// gives beyond what was said to be there, and what of the wanted access it
    /// does not give although nothing was said. Nil when it is as forecast.
    /// Compared by what can be done with each grant: the server can list the
    /// same grant in other words.
    public func difference(from actual: PlaceAccess) -> AccessDifference? {
        struct Way: Hashable {
            let holder: AccountName
            let object: AccessObject
        }
        var expected: [Way: Set<AccessVerb>] = [:]
        for source in remaining.certain {
            let grant = source.entry.grant
            expected[Way(holder: grant.holder, object: grant.object), default: []].formUnion(source.verbs)
        }
        let kept = actual.sources(beyond: wanted).filter { source in
            let grant = source.entry.grant
            let said = expected[Way(holder: grant.holder, object: grant.object)] ?? []
            return !source.verbs.subtracting(wanted).isSubset(of: said)
        }
        let lacking = actual.lacking(wanted).subtracting(after.lacking(wanted))
        guard !kept.isEmpty || !lacking.isEmpty else { return nil }
        return AccessDifference(kept: kept, lacking: lacking)
    }

    /// What may be done afterwards by this request.
    public var wanted: Set<AccessVerb> { Self.wanted(request.preset) }

    static func wanted(_ preset: AccessPreset) -> Set<AccessVerb> {
        switch preset {
        case .noAccess: []
        case .readOnly: [.read]
        case .readWrite: Set(AccessVerb.allCases)
        }
    }

    /// Runs the statements, in one transaction where the engine has one for
    /// them, after asking as the connection's protection wants it. Returns
    /// false when that was declined. MySQL and MariaDB save each statement
    /// by itself, so a failure after the first is a `PartialApplyError`.
    public func apply(on session: Session, presenter: (any WritePrompter)? = QueryService.writePrompter) async throws -> Bool {
        // The statements of PostgreSQL and SQL Server are about the current
        // database alone. On MySQL they name it.
        let isBound = session.config.driver != .mysql
        let session = session.requiring(database: isBound ? request.place.database : nil)
        try await TransactionScope.checkAccountChange(on: session)
        guard let authorization = await QueryService.authorize(statements, on: session, presenter: presenter) else { return false }
        defer { authorization.finish() }
        try await TransactionScope.runAccountChange(statements, on: session, authorization: authorization)
        return true
    }
}

/// How the access that a change led to differs from its forecast.
public struct AccessDifference: Sendable, Equatable {
    public let kept: [PlaceAccess.Source]
    public let lacking: Set<AccessVerb>
}

/// What tells the grants of one privilege apart.
private struct GrantKey: Hashable {
    let holder: AccountName
    let object: AccessObject
    let kind: AccessGrant.Kind
    let grantor: AccountName?

    init(_ grant: AccessGrant) {
        holder = grant.holder
        object = grant.object
        kind = grant.kind
        grantor = grant.grantor
    }
}

extension AccessChangeBasis {
    /// The facts after `edit`.
    func applying(_ edit: AccessEdit) -> AccessChangeBasis {
        var changed = self
        if !edit.takes.isEmpty {
            var taken: [GrantKey: Set<String>] = [:]
            for grant in edit.takes { taken[GrantKey(grant), default: []].formUnion(grant.privileges) }
            changed.grants = grants.compactMap { grant in
                guard let words = taken[GrantKey(grant)] else { return grant }
                var rest = grant
                rest.privileges.removeAll(where: words.contains)
                return rest.privileges.isEmpty ? nil : rest
            }
        }
        changed.grants += edit.gives
        changed.memberships.removeAll { held in edit.leaves.contains { $0.member == held.member && $0.role == held.role } }
        changed.memberships += edit.joins
        return changed
    }
}

extension AccountDirectory {
    /// Nil where the engine has no such change.
    public func accessChanges(
        of account: AccountInfo, in listing: AccountListing, on session: Session
    ) async throws -> AccessChangePlanner? {
        let scope = listing.scope
        return try await reading(session) { dialect, server in
            guard let changing = dialect as? any AccessChanging else { return nil }
            let memberships = try await changing.memberships(server, scope: scope)
            let resolver = AccessResolver(
                scope: scope, rules: changing.accessRules, accounts: listing.accounts, memberships: memberships
            )
            var holders = resolver.holders(for: account.name)
            for joined in changing.joinedRoles(in: scope) where !holders.contains(joined) { holders.append(joined) }
            let grants = try await changing.grants(to: holders, server, scope: scope)
            let facts = try await changing.changeFacts(server, readerHolders: resolver.activeHolders(for: scope.reader), scope: scope)
            return AccessChangePlanner(
                account: account, scope: scope,
                basis: AccessChangeBasis(
                    accounts: listing.accounts, memberships: memberships, grants: grants, active: Set(resolver.activeHolders(for: account.name)),
                    facts: facts
                ), dialect: changing
            )
        }
    }
}
