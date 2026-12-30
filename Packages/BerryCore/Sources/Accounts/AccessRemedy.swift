import BerryDriverKit

/// What can be done about a finding of the review: a statement that a person
/// copies, or the reason why there is none.
package enum AccessRemedy: Sendable, Equatable {
    /// Who has it no more, besides the account of the finding.
    package enum Losing: Sendable, Equatable {
        case nobodyElse
        /// Every account in the role.
        case members(of: AccountName)
        case everyone
        /// Everyone, and only on the tables that are made later.
        case everyoneOnNewTables
    }

    /// Why no single statement is sure to end it without harm.
    package enum Refusal: Error, Sendable, Equatable, CaseIterable {
        /// The account signed in with would lose it as well.
        case ownAccount
        /// It is in no list, so nobody can tell whether it would.
        case unlistedReader
        /// It signs in by Windows or Entra, and a group there loses it.
        case readerInGroup
        /// Nothing proves that another administrator can still sign in.
        case lastAdministrator
        /// The server or its provider keeps the account for its own work.
        case keptByServer
        case ownsObject
        /// It comes with a role of the server, which gives more than this.
        case wholeRole
        /// It comes in more than one way, and one statement leaves the others.
        case severalWays
        case severalStatements
        /// The server counted the grants, so their objects are not known.
        case counted
        /// A plain REVOKE leaves what somebody else gave than the owner.
        case givenByOther
        /// Its holder may have passed it on, and those would lose it too.
        case passedOn
        /// MySQL and MariaDB keep the grant option after the REVOKE, and
        /// everybody has it.
        case grantOptionStays
        /// A REVOKE removes a DENY as well.
        case hasDenial
        /// It is what lets accounts into the database.
        case opensDatabase
        /// Applications can write their own data with it.
        case writesData
        /// It is held by another account that signs in, not by a role.
        case otherAccount
        /// A group of Windows or Entra keeps it, and nobody can tell whether
        /// the account is in that group.
        case heldByGroup
        /// MySQL and MariaDB use one grant for a name at several hosts.
        case sameName
        /// Code in a TRUSTWORTHY database can need it.
        case trustedDatabase
        case emptyHost
        /// sqlcmd would put a value in the place of a part of a name.
        case variableInName
        /// What was read does not say for certain where it comes from.
        case unclear
        /// Accounts were changed after the review was read.
        case outdated
    }

    /// One statement, after the `USE` that it needs on SQL Server.
    ///
    /// - database: the one to be in, where the text cannot go there itself.
    ///   In another one it can succeed, and take something else away.
    /// - leaving: the role that the holder leaves, with all that it gives.
    case statements([String], losing: Losing, database: String? = nil, leaving: AccountName? = nil)
    case refused(Refusal)
}

extension AccessReview {
    /// How to take away what `risk` is about. Nil for how an account signs in,
    /// which is no privilege. It looks a few names up, so a list can ask for
    /// each row that it shows.
    package func remedy(for risk: AccessRisk, dialect: any AccessRevoking) -> AccessRemedy? {
        // An account without a name is itself the way in.
        guard risk.kind.isAboutPrivileges, risk.kind == .administrator || risk.privilege != nil || risk.object != nil else { return nil }
        do throws(AccessRemedy.Refusal) {
            return try RemedySearch(facts: facts, rules: riskRules, risk: risk, dialect: dialect).remedy()
        } catch {
            return .refused(error)
        }
    }
}

/// Looks for the one place that a privilege comes from. Where there are more,
/// or where the lists can be short of one, there is no statement.
private struct RemedySearch {
    let facts: RiskFacts
    let rules: (any RiskRules)?
    let risk: AccessRisk
    let dialect: any AccessRevoking

    private var scope: AccessScope { facts.scope }
    private var resolver: AccessResolver { facts.resolver }
    private var isOfEveryone: Bool { risk.holder == .everyone }
    private var isCountedRole: Bool { if case .role = risk.holder { true } else { false } }
    private var isPostgres: Bool { if case .postgres = scope.product { true } else { false } }
    private var isSQLServer: Bool { scope.product == .sqlServer || scope.product == .azureSQLDatabase }

    func remedy() throws(AccessRemedy.Refusal) -> AccessRemedy {
        guard risk.holder != .unlisted, !isCutShort else { throw .unclear }
        try checkIsNotKept(risk.account)
        if risk.isOwned { throw .ownsObject }
        if risk.counted != nil { throw .counted }
        if risk.privilege == nil, let object = risk.object {
            guard object.level == .principal, let name = object.name else { throw .trustedDatabase }
            return try leaving(AccountName(name, database: object.database))
        }
        if let later { return try takingBack(later) }
        return try takingBack()
    }

    /// Whether a list that can have a second way to the privilege was not
    /// read as a whole.
    private var isCutShort: Bool {
        facts.held.gaps.contains { gap in
            guard gap.cause != .reason(.engineHasNone) else { return false }
            return switch gap.subject {
            // The logins of Azure SQL Database are in `master` and hold
            // nothing inside another database. A reader who is not shown all
            // of this one has a gap for another cause.
            case .accounts: if scope.product == .azureSQLDatabase, case .keptIn = gap.cause { false } else { true }
            case .grants: true
            case .tables, .files: risk.object.map { [.table, .column, .routine].contains($0.level) } ?? false
            case .parameters: risk.object?.classWord == "PARAMETER"
            case .laterGrants: later != nil
            case .signIn, .programs, .trustedDatabases, .database, .otherDatabases, .signInRules, .otherKinds: false
            }
        }
    }

    // MARK: Where it comes from

    /// The account, its roles, its user in the database and what everybody is.
    /// Of a role with many members only the role.
    private var holders: Set<AccountName> {
        var own = risk.account
        // `guest` of SQL Server and the account without a name of MySQL stand
        // for everybody in a finding, and for themselves in the lists.
        own.isEveryone = false
        if isOfEveryone { return [risk.account, own] }
        if isCountedRole { return [risk.account] }
        return Set(resolver.holders(for: risk.account))
    }

    /// In the order of the finding.
    private var words: [String] { risk.privilege?.components(separatedBy: ", ") ?? [] }

    /// An administrator is one finding, by whatever privilege.
    private func wanted() throws(AccessRemedy.Refusal) -> (words: [String], object: AccessObject) {
        guard risk.kind == .administrator else { return (words, risk.object ?? .server) }
        switch scope.product {
        case .postgres: return (["SUPERUSER"], .server)
        case .sqlServer, .azureSQLDatabase: return ([risk.reach.level == .server ? "CONTROL SERVER" : "CONTROL"], risk.reach)
        // It takes several privileges together to be one.
        case .mysql, .mariadb: throw .severalStatements
        }
    }

    private func takingBack() throws(AccessRemedy.Refusal) -> AccessRemedy {
        let (words, object) = try wanted()
        let isSuperuser = isPostgres && risk.kind == .administrator
        let all = Set(words).union(rules?.alternatives(on: object, for: risk.kind) ?? [])
        var found: [AccountName: [AccessGrant]] = [:]
        for holder in holders {
            // The list of accounts has the superusers, and no grant.
            let grants = isSuperuser
                ? (facts.administrators.contains(holder) ? [AccessGrant(holder, words, on: object)] : [])
                : (facts.grants[holder] ?? []).filter { $0.count == nil }.map(\.grant)
            let matching = grants.filter { Self.gives(all, on: object, $0) }
            if matching.contains(where: { $0.kind == .owned }) { throw .ownsObject }
            if !matching.isEmpty { found[holder] = matching }
        }
        // Before they are counted: such a list can tell of one grant twice.
        for holder in found.keys { try checkIsKnown(holder, object) }
        guard let (holder, grants) = found.first else { throw .unclear }
        guard found.count == 1 else { throw .severalWays }
        let held = all.intersection(grants.flatMap(\.privileges))
        guard held.isSubset(of: words) else { throw .severalWays }

        if !isSuperuser, !holder.isEveryone, let info = resolver.info(holder), info.kind == .role, info.isPermanent {
            // The owner of the database is in this one, and cannot leave it.
            if isPostgres, holder.name == "pg_database_owner" { throw .ownsObject }
            // A role of the server that is an administrator gives nothing
            // besides. From any other one its member would lose more than the
            // finding is about.
            guard isSQLServer, risk.kind == .administrator else { throw .wholeRole }
            return try leaving(holder)
        }
        let losing = try self.losing(by: holder)
        try checkSameName(as: holder, held, on: object)
        if grants.contains(where: \.isGrantable) {
            if !dropsWhatWasPassedOn { throw .passedOn }
            if isOfEveryone { throw .grantOptionStays }
        }
        try checkGrantors(of: holder, grants, held, object)
        if held.contains("CONNECT") { throw .opensDatabase }
        try checkPeopleStayIn(without: holder)
        try checkGroups(in: object.database) { name in
            name != holder && (facts.grants[name] ?? []).contains { Self.gives(all, on: object, $0.grant) }
        }
        let grant = AccessGrant(holder, words.filter(held.contains), on: object)
        let sql = try writesData(grant) ? partlyTakingBack(grant) : dialect.revokeStatement(for: grant, scope: scope)
        let isInside = [.schema, .table, .column, .routine].contains(object.level)
        return try finished(sql, in: holder.database, isInside: isInside, losing: losing)
    }

    private static func gives(_ words: Set<String>, on object: AccessObject, _ grant: AccessGrant) -> Bool {
        grant.object == object && (grant.kind == .owned || grant.kind == .granted && !words.isDisjoint(with: grant.privileges))
    }

    /// Only MySQL and MariaDB: there a REVOKE is about its holder alone.
    private var dropsWhatWasPassedOn: Bool { !isPostgres && !isSQLServer }

    /// What the catalogs say of `holder` is not always what a statement finds.
    private func checkIsKnown(_ holder: AccountName, _ object: AccessObject) throws(AccessRemedy.Refusal) {
        // A login that starts programs by its user in `master`, whose name the
        // review of another database does not have.
        if isSQLServer, object.database != nil, holder.database == nil { throw .unclear }
        // MariaDB lists what a role has from another one as its own.
        let hasRoles = holder.isEveryone || resolver.info(holder)?.kind == .role
        if scope.product == .mariadb, hasRoles, !resolver.roles(of: holder).isEmpty { throw .unclear }
        // The list has the other account of PROXY as one text, in which the
        // host is missing where it is empty.
        if dropsWhatWasPassedOn, object.level == .principal {
            let others = facts.listing.accounts.map(\.name).filter { $0.text == object.name }
            guard others.count == 1, others.first?.host?.isEmpty == false else { throw .unclear }
        }
        // Nobody asked who gave the rights on tables of the system.
        if isPostgres, object.schema == "pg_catalog", [.table, .column].contains(object.level) { throw .unclear }
    }

    private func checkGrantors(
        of holder: AccountName, _ grants: [AccessGrant], _ held: Set<String>, _ object: AccessObject
    ) throws(AccessRemedy.Refusal) {
        let others = grants.filter { $0.grantor != nil } + facts.held.givenByOthers.filter { $0.holder == holder && $0.object == object }
        if others.contains(where: { $0.kind == .granted && !held.isDisjoint(with: $0.privileges) }) { throw .givenByOther }
        let denials = isSQLServer ? (facts.grants[holder] ?? []).map(\.grant).filter { $0.kind == .denied && $0.object == object } : []
        if denials.contains(where: { !held.isDisjoint(with: $0.privileges) }) { throw .hasDenial }
    }

    // MARK: One name at several hosts

    /// After one of them has lost its grant, the server can still use that of
    /// another one.
    private func checkSameName(as holder: AccountName, _ held: Set<String>, on object: AccessObject) throws(AccessRemedy.Refusal) {
        guard MySQLRiskRules.isSharedByName(object, on: scope.product) else { return }
        // The account without a name can keep what everybody loses.
        try checkIsNotHeldBySameName(as: holder, held, on: object)
        // PUBLIC of MariaDB has no host.
        if !holder.isEveryone, facts.listing.accounts.contains(where: { $0.name != holder && $0.name.name == holder.name }) { throw .sameName }
    }

    private func checkIsNotHeldBySameName(
        as holder: AccountName, _ held: Set<String>, on object: AccessObject
    ) throws(AccessRemedy.Refusal) {
        // What it has by a role or like everybody is added to its own.
        let ways = Set(resolver.holders(for: holder))
        for (other, grants) in facts.grants where other != holder {
            guard other.name == holder.name || other.name.isEmpty || ways.contains(other) else { continue }
            let holdsIt = grants.map(\.grant).contains { grant in
                guard grant.kind == .granted, MySQLRiskRules.isSharedByName(grant.object, on: scope.product),
                      !held.isDisjoint(with: grant.privileges) else { return false }
                let isAround = grant.object.level == .database && scope.covers(grant.object.database ?? "", database: object.database ?? "")
                return grant.object == object || isAround
            }
            if holdsIt { throw .severalWays }
        }
    }

    // MARK: Data that applications write

    /// INSERT or UPDATE on more than the database `mysql`, which it reaches
    /// too.
    private func writesData(_ grant: AccessGrant) -> Bool {
        guard dropsWhatWasPassedOn, risk.kind != .openToEveryone, !Set(grant.privileges).isDisjoint(with: ["INSERT", "UPDATE"]) else { return false }
        return grant.object.level == .server || grant.object.level == .database && scope.isPattern(grant.object.database ?? "")
    }

    /// With `partial_revokes` an account can keep a privilege everywhere but
    /// in `mysql`. A grant on that database itself would be what the statement
    /// takes, and the wider one would stay
    /// (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
    private func partlyTakingBack(_ grant: AccessGrant) throws(AccessRemedy.Refusal) -> String? {
        guard scope.product == .mysql(matchesWildcards: false), grant.object.level == .server, resolver.info(grant.holder)?.kind != .role else {
            throw .writesData
        }
        let accounts = AccessObject(.database, database: "mysql")
        let isGivenThere = (facts.grants[grant.holder] ?? []).map(\.grant).contains {
            $0.kind == .granted && $0.object == accounts && !Set($0.privileges).isDisjoint(with: grant.privileges)
        }
        if isGivenThere { throw .severalWays }
        try checkIsNotHeldBySameName(as: grant.holder, Set(grant.privileges), on: accounts)
        return dialect.statement(for: AccessGrant(grant.holder, grant.privileges, on: accounts, kind: .denied), scope: scope)
    }

    // MARK: Out of a role

    /// For a role that keeps what it has, or whose members the server gives
    /// more than any grant says.
    private func leaving(_ role: AccountName) throws(AccessRemedy.Refusal) -> AccessRemedy {
        guard !isCountedRole else { throw .severalStatements }
        guard resolver.info(role) != nil else { throw .unclear }
        let holders = self.holders
        let ways = resolver.memberships(in: role).filter { holders.contains($0.member) }
        guard let way = ways.first else { throw .unclear }
        let member = way.member
        guard ways.allSatisfy({ $0.member == member }) else { throw .severalWays }
        if member.database != nil, member.name == "dbo" { throw .ownsObject }
        let losing = try self.losing(by: member)
        // A second row of the same role, whose grantor was not asked for.
        if facts.held.grantableRoles.contains(where: { $0.role == role && $0.member == member }) { throw .unclear }
        if isPostgres, tracksMemberships {
            if ways.contains(where: \.isGrantable) { throw .passedOn }
            if way.giver == .several { throw .severalStatements }
            if way.giver == nil { throw .unclear }
        }
        if facts.grants[role]?.contains(where: { $0.grant.kind == .denied }) == true { throw .hasDenial }
        try checkPeopleStayIn(without: member)
        let others = Set(resolver.memberships(in: role).map(\.member)).subtracting([member])
        try checkGroups(in: role.database, leaving: role) { others.contains($0) }
        return try finished(dialect.revokeStatement(for: way), in: role.database, isInside: false, losing: losing, leaving: role)
    }

    /// Since version 16 the server knows whose membership rests on whose
    /// (https://www.postgresql.org/docs/current/sql-revoke.html#SQL-REVOKE-NOTES).
    private var tracksMemberships: Bool { if case .postgres(let version) = scope.product { version >= 160_000 } else { false } }

    // MARK: Later tables

    /// The default privileges that the finding is about, by all who make
    /// tables. Nil for one about what is there already.
    private var later: [LaterGrant]? {
        guard isPostgres, isOfEveryone, let object = risk.object, object.level == .database || object.level == .schema,
              !words.contains("CREATE") else { return nil }
        let taken = Set(words)
        return facts.held.later.filter {
            $0.holder == risk.account && !$0.isForSequences && $0.schema == object.schema && !taken.isDisjoint(with: $0.privileges)
        }
    }

    private func takingBack(_ later: [LaterGrant]) throws(AccessRemedy.Refusal) -> AccessRemedy {
        guard var grant = later.first else { throw .unclear }
        guard later.count == 1 else { throw .severalStatements }
        grant.privileges = words
        return try finished(dialect.revokeStatement(for: grant), in: nil, isInside: true, losing: .everyoneOnNewTables)
    }

    // MARK: Who loses it

    private func losing(by holder: AccountName) throws(AccessRemedy.Refusal) -> AccessRemedy.Losing {
        try checkIsNotKept(holder)
        if isOfEveryone { return .everyone }
        guard !holder.isEveryone else { throw .severalWays }
        if holder == risk.account { return resolver.hasMembers(holder) ? .members(of: holder) : .nobodyElse }
        // The user of a login in the database is in no list of accounts.
        let isOwnUser = AccessEntry.shownRoles([holder], of: risk.account).isEmpty
        if isOwnUser, resolver.memberships(in: holder).contains(where: { $0.member == risk.account }) { return .nobodyElse }
        guard let info = resolver.info(holder) else { throw .unclear }
        guard info.kind == .role else { throw .otherAccount }
        return .members(of: holder)
    }

    private func checkIsNotKept(_ name: AccountName) throws(AccessRemedy.Refusal) {
        if rules?.isProviders(name) == true { throw .keptByServer }
        // MariaDB lists PUBLIC as an account that nobody can drop. What it
        // holds can be taken from it all the same.
        guard !name.isEveryone else { return }
        guard let info = resolver.info(name) else {
            // MySQL and MariaDB can have a grant for a name that has no
            // account.
            if name.host?.isEmpty == true { throw .emptyHost }
            return
        }
        if info.hasEmptyHost { throw .emptyHost }
        // A fixed role with many members is one finding, and they are what
        // leaves it.
        if info.isSystem || info.isPermanent, !(info.kind == .role && isCountedRole) { throw .keptByServer }
    }

    /// Whoever runs the statement has to get in afterwards, with every right
    /// that it takes to undo it.
    private func checkPeopleStayIn(without holder: AccountName) throws(AccessRemedy.Refusal) {
        let readers = Set([scope.reader, scope.signIn])
        let isAdministrator = facts.administrators.contains(scope.signIn)
        if !isOfEveryone {
            let isOwn = resolver.info(holder).map(facts.listing.isOwn) == true
            let loses = isOwn || readers.contains { reader in reader == holder || resolver.roles(of: reader).contains { $0.name == holder } }
            // An administrator of these engines has every right without it.
            let needsNone = isAdministrator && !dropsWhatWasPassedOn && risk.kind != .administrator
            if loses, !needsNone { throw .ownAccount }
            if isSQLServer, !isReaderListed, canHoldGroups(holder) { throw .unlistedReader }
            if !isAdministrator, readers.contains(where: canBeInGroup),
               ([holder] + resolver.members(of: holder).map(\.name)).contains(where: isGroup) { throw .readerInGroup }
        }
        guard risk.kind == .administrator else { return }
        let ownsDatabase = risk.reach.level == .database && scope.reader.name == "dbo" && scope.reader.database != nil
        guard isAdministrator || ownsDatabase else { throw .lastAdministrator }
    }

    /// Who signs in to SQL Server through a group of Windows or Entra is not
    /// among the logins and users. `dbo` is not either, and needs no grant.
    private var isReaderListed: Bool {
        scope.reader.name == "dbo" || [scope.reader, scope.signIn].contains { resolver.info($0) != nil }
    }

    // MARK: Groups of Windows and Entra

    /// The server lists such a group and not who is in it, so an account that
    /// signs in the same way can have by the group what the statement takes
    /// from the account.
    /// - Parameters:
    ///   - database: where the privilege is, nil for the server.
    ///   - role: the one that is left. What it holds is no way of its own.
    ///   - isWay: whether one of the names that count for a group still leads
    ///     to the privilege after the statement.
    private func checkGroups(
        in database: String?, leaving role: AccountName? = nil, _ isWay: (AccountName) -> Bool
    ) throws(AccessRemedy.Refusal) {
        guard !isOfEveryone, (isCountedRole ? risk.members : [risk.account]).contains(where: canBeInGroup) else { return }
        for group in facts.listing.accounts.map(\.name) where isGroup(group) {
            let keepsIt = resolver.holders(for: group).contains { isWay($0) || $0 != role && hasEverything($0, in: database) }
            if keepsIt { throw .heldByGroup }
        }
    }

    private func hasEverything(_ name: AccountName, in database: String?) -> Bool {
        let whole = database.map { AccessObject(.database, database: $0) }
        return (facts.grants[name] ?? []).map(\.grant).contains { grant in
            Self.gives(["CONTROL SERVER"], on: .server, grant) || whole.map { Self.gives(["CONTROL"], on: $0, grant) } == true
        }
    }

    private func isGroup(_ name: AccountName) -> Bool {
        switch resolver.info(name)?.kind {
        case .windowsGroup?, .entraGroup?: true
        case .password?, .windowsUser?, .entraUser?, .external?, .role?, .databaseUser?, nil: false
        }
    }

    private func canBeInGroup(_ name: AccountName) -> Bool {
        switch resolver.info(name)?.kind {
        case .windowsUser?, .entraUser?: true
        case .password?, .windowsGroup?, .entraGroup?, .external?, .role?, .databaseUser?, nil: false
        }
    }

    /// Whether `holder` is such a group, or a role that one can be in.
    private func canHoldGroups(_ holder: AccountName) -> Bool {
        // The user of a login has no line of its own.
        switch (resolver.info(holder) ?? resolver.info(risk.account))?.kind {
        case .password?, .windowsUser?, .entraUser?, .external?, .databaseUser?: false
        case .windowsGroup?, .entraGroup?, .role?, nil: true
        }
    }

    /// PostgreSQL looks up what is inside a database in the one that is open,
    /// and Azure SQL Database has users, roles and permissions of the open one
    /// alone. Neither can change to another one in the text. On SQL Server the
    /// text starts with `USE`, and MySQL and MariaDB write the database with
    /// the name.
    /// - Parameters:
    ///   - database: where the holder is, nil for the server.
    ///   - isInside: whether it is about something in a database.
    private func finished(
        _ sql: String?, in database: String?, isInside: Bool, losing: AccessRemedy.Losing, leaving role: AccountName? = nil
    ) throws(AccessRemedy.Refusal) -> AccessRemedy {
        guard let sql else { throw .unclear }
        var open: String?
        if scope.product == .azureSQLDatabase || isPostgres && isInside {
            guard let name = scope.database else { throw .unclear }
            open = name
        }
        let statements = scope.placed([sql], in: database ?? "master", dialect)
        // sqlcmd replaces `$(name)` before it sends the text, and has values
        // for some names without being told
        // (https://learn.microsoft.com/en-us/sql/tools/sqlcmd/sqlcmd-use-scripting-variables).
        if isSQLServer, statements.contains(where: { $0.contains("$(") }) { throw .variableInName }
        return .statements(statements, losing: losing, database: open, leaving: role)
    }
}
