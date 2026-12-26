import BerryDriverKit

/// A whole database is opened through its fixed roles, a schema by
/// permissions on it. Both hold for later tables too
/// (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/database-level-roles).
extension SQLServerDialect: AccessChanging {
    public var asksAboutLaterTables: Bool { false }

    /// With `public`, which a new user is in from the start.
    public func joinedRoles(in scope: AccessScope) -> [AccountName] {
        ["db_datareader", "db_datawriter"].map { AccountName($0, database: scope.database) } + [Self.everyone(in: scope.database)]
    }

    /// The right to pass on permissions on a schema is CONTROL. Only a member
    /// of `db_owner` changes the members of a fixed role
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-role-transact-sql#permissions).
    /// All are asked about the current database, so on a connection in
    /// another one the answer is NULL: not known.
    public func changeFacts(
        _ server: any ActivityQuerying, readerHolders: [AccountName], scope: AccessScope
    ) async throws -> AccessChangeFacts {
        let name = stringLiteral(scope.database ?? "")
        let database = AccessObject(.database, database: scope.database)
        // `sysadmin` and the owner of a database are `dbo` in it, whichever
        // database the connection is in
        // (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/principals-database-engine).
        let entersAsOwner = scope.product != .sqlServer ? "" : """
             OR IS_SRVROLEMEMBER('sysadmin') = 1
                        OR EXISTS (SELECT 1 FROM sys.databases b WHERE b.name = \(name) AND b.owner_sid = SUSER_SID())
            """
        let rights = """
            SELECT CASE WHEN DB_NAME() = \(name) THEN IS_ROLEMEMBER('db_owner') END AS owner,
                   CASE WHEN DB_NAME() = \(name) THEN HAS_PERMS_BY_NAME(QUOTENAME(\(name)), 'DATABASE', 'ALTER ANY USER') END AS users,
                   CASE WHEN DB_NAME() = \(name) THEN HAS_PERMS_BY_NAME(QUOTENAME(\(name)), 'DATABASE', 'CONTROL') END AS control,
                   CASE WHEN (DB_NAME() = \(name) AND DATABASE_PRINCIPAL_ID() = 1)\(entersAsOwner) THEN 1 ELSE 0 END AS is_dbo
            """
        let schemas = """
            SELECT s.name, CASE WHEN DB_NAME() = \(name) THEN HAS_PERMS_BY_NAME(QUOTENAME(s.name), 'SCHEMA', 'CONTROL') END AS control
            FROM \(catalog(scope)).schemas s
            WHERE s.schema_id < 16384 AND s.name NOT IN ('sys', 'INFORMATION_SCHEMA', 'guest') ORDER BY s.name
            """
        var facts = AccessChangeFacts(places: [database])
        let row = try await rows(rights, server).first
        func note(_ answer: String?, _ word: String, on object: AccessObject) {
            guard let answer else {
                facts.unknown.insert(word)
                return
            }
            if answer == "1" || answer == "true" { facts.passable.append(AccessGrant(scope.reader, [word], on: object, isGrantable: true)) }
        }
        if row?.flag("is_dbo") == true { facts.ownedPlaces.insert(database) }
        note(row?.text("owner"), Self.owning, on: database)
        note(row?.text("users"), Self.makingUsers, on: database)
        note(row?.text("control"), Self.passingOn, on: database)
        for row in try await rows(schemas, server) {
            guard let schema = row.text("name") else { continue }
            let object = AccessObject(.schema, database: scope.database, schema: schema)
            facts.places.append(object)
            note(row.text("control"), Self.passingOn, on: object)
        }
        return facts
    }

    private static let owning = "db_owner", makingUsers = "ALTER ANY USER", passingOn = "CONTROL"
    private static let reading = ["SELECT"], writing = ["SELECT", "INSERT", "UPDATE", "DELETE"]
    /// What changes rows or tables.
    private static let changing: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "ALTER", "CONTROL", "TAKE OWNERSHIP", "ALTER ANY SCHEMA", "CREATE SCHEMA", "CREATE TABLE", "CREATE VIEW",
        "CREATE PROCEDURE", "CREATE FUNCTION", "CREATE SEQUENCE",
    ]

    public func proposal(for request: AccessRequest, basis: AccessChangeBasis, scope: AccessScope) -> AccessProposal {
        var proposal = AccessProposal()
        let database = AccessObject(.database, database: request.place.database)
        func allow(_ word: String, on object: AccessObject, _ text: String) -> Bool {
            let passes = basis.facts.passable.contains {
                $0.privileges.contains(Self.owning) || ($0.object == object && $0.privileges.contains(word))
            }
            if passes || basis.facts.unknown.contains(word) { return true }
            if !proposal.missing.contains(text) { proposal.missing.append(text) }
            return false
        }

        var user = request.account.name
        if user.database == nil {
            let known = basis.memberships.first {
                $0.member == request.account.name && $0.role.database == request.place.database && !$0.role.isEveryone && $0.role.name != "guest"
            }?.role
            if let known {
                user = known
            } else {
                // Without a user of its own nothing of its own can be taken.
                guard request.preset != .noAccess else { return proposal }
                let made = AccountName(user.name, database: request.place.database)
                guard !Self.isTaken(made, in: basis) else {
                    proposal.refusal = .nameIsTaken(made.name)
                    return proposal
                }
                guard allow(Self.makingUsers, on: database, "ALTER ANY USER ON DATABASE::\(quoteIdentifier(request.place.database ?? ""))") else {
                    return proposal
                }
                proposal.edits.append(createUser(made, for: request.account.name))
                user = made
            }
        }
        guard user.name != "dbo" else {
            proposal.refusal = .ownsDatabase
            return proposal
        }
        let name = quoteIdentifier(user.name)
        let own = basis.grants.filter { $0.holder == user && $0.kind != .owned }

        // The fixed roles are about the whole database.
        if request.place.level == .database {
            let wanted: [String: Bool] = ["db_datareader": request.preset != .noAccess, "db_datawriter": request.preset == .readWrite]
            for (role, isWanted) in wanted.sorted(by: { $0.key < $1.key }) {
                let membership = RoleMembership(user, in: AccountName(role, database: request.place.database))
                let isMember = basis.memberships.contains { $0.member == user && $0.role == membership.role }
                guard isMember != isWanted, allow(Self.owning, on: database, "db_owner") else { continue }
                proposal.edits.append(isWanted
                    ? AccessEdit("ALTER ROLE \(quoteIdentifier(role)) ADD MEMBER \(name)", joins: [membership])
                    : AccessEdit("ALTER ROLE \(quoteIdentifier(role)) DROP MEMBER \(name)", leaves: [membership]))
            }
        }
        if request.preset != .readWrite {
            for grant in own where grant.kind == .granted && (grant.object == request.place || grant.object.isInside(request.place)) {
                guard grant.object.level <= .column else { continue }
                var part = grant
                // CONNECT lets the user open the database at all.
                part.privileges = grant.privileges.filter { $0 != "CONNECT" && (request.preset == .noAccess || Self.changing.contains($0)) }
                guard !part.privileges.isEmpty else { continue }
                let object = grant.object.level == .database
                    ? database : AccessObject(.schema, database: request.place.database, schema: grant.object.schema)
                let place = object == database ? " ON DATABASE::\(quoteIdentifier(request.place.database ?? ""))" : clause(on: object)
                guard allow(Self.passingOn, on: object, "CONTROL\(place)") else { continue }
                // What was given with GRANT OPTION is only taken together
                // with what its holder gave on
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/revoke-transact-sql).
                // The same permission from another grantor counts too: the
                // statement does not say whose is meant.
                let isPassedOn = own.contains { other in
                    guard other.isGrantable, other.kind == .granted, other.object == grant.object else { return false }
                    return !Set(other.privileges).isDisjoint(with: part.privileges)
                }
                let cascade = isPassedOn ? " CASCADE" : ""
                // The permission is kept once for each grantor. What `dbo`
                // granted, `dbo` takes back. For another grantor the
                // documentation gives two rules for the AS clause: any
                // grantor (see above), or the owner of the object alone
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/revoke-object-permissions-transact-sql#permissions).
                // So the clause is not used, and the outcome is open.
                let isCertain = grant.grantor == nil && basis.facts.ownedPlaces.contains(database)
                if !isCertain { proposal.doubtful.append(part) }
                let sql = "REVOKE \(part.privileges.joined(separator: ", "))\(clause(on: grant.object)) FROM \(name)\(cascade)"
                if let index = proposal.edits.firstIndex(where: { $0.sql == sql }) {
                    if isCertain { proposal.edits[index].takes.append(part) }
                } else {
                    proposal.edits.append(AccessEdit(sql, takes: isCertain ? [part] : []))
                }
            }
        }
        let words = request.preset == .readOnly ? Self.reading : Self.writing
        let held = Set(own.filter { $0.kind == .granted && $0.object == request.place }.flatMap(\.privileges))
        if request.place.level == .schema, request.preset != .noAccess, !held.isSuperset(of: words),
           allow(Self.passingOn, on: request.place, "CONTROL\(clause(on: request.place))") {
            // A GRANT takes the place of a DENY on the same object
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/grant-transact-sql).
            let lifted = own.compactMap { grant -> AccessGrant? in
                guard grant.kind == .denied, grant.object == request.place else { return nil }
                var part = grant
                part.privileges = grant.privileges.filter(words.contains)
                return part.privileges.isEmpty ? nil : part
            }
            proposal.edits.append(AccessEdit(
                "GRANT \(words.joined(separator: ", "))\(clause(on: request.place)) TO \(name)",
                gives: [AccessGrant(user, words, on: request.place)], takes: lifted
            ))
        }
        if !proposal.missing.isEmpty { proposal.edits = [] }
        return proposal
    }

    /// The names of a database can differ in letter case alone or be the
    /// same without it; the safe answer is that they are the same.
    static func isTaken(_ user: AccountName, in basis: AccessChangeBasis) -> Bool {
        let named = basis.accounts.map(\.name) + basis.memberships.map(\.role)
        return named.contains { $0.database == user.database && $0.name.lowercased() == user.name.lowercased() }
    }

    func createUser(_ user: AccountName, for login: AccountName) -> AccessEdit {
        let everyone = RoleMembership(user, in: Self.everyone(in: user.database))
        return AccessEdit(
            "CREATE USER \(quoteIdentifier(user.name)) FOR LOGIN \(quoteIdentifier(login.name))",
            gives: [AccessGrant(user, ["CONNECT"], on: AccessObject(.database, database: user.database))],
            joins: [RoleMembership(login, in: user), everyone]
        )
    }
}
