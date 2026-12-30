import BerryDriverKit

/// Access takes three rights on PostgreSQL: CONNECT on the database, USAGE
/// on the schema and the right to each table
/// (https://www.postgresql.org/docs/current/ddl-priv.html).
extension PostgresDialect: AccessChanging {
    public var asksAboutLaterTables: Bool { true }

    /// The owner of an object, whoever has the owner's privileges and a
    /// superuser hold every right with its grant option. A GRANT by anybody
    /// else fails on the first table it may not touch, or answers with a
    /// warning only
    /// (https://www.postgresql.org/docs/current/sql-grant.html#SQL-GRANT-NOTES).
    public func changeFacts(
        _ server: any ActivityQuerying, readerHolders: [AccountName], scope: AccessScope
    ) async throws -> AccessChangeFacts {
        let database = AccessObject(.database, database: scope.database)
        let schemas = try await rows(
            """
            SELECT NULL::text AS schema, has_database_privilege(d.oid, 'CONNECT WITH GRANT OPTION') AS grantable,
                   \(Self.revokesAsOwner("d.datdba", acl: "d.datacl")) AS revokes_as_owner
            FROM pg_database d WHERE d.datname = current_database()
            UNION ALL
            SELECT n.nspname::text, has_schema_privilege(n.oid, 'USAGE WITH GRANT OPTION'),
                   \(Self.revokesAsOwner("n.nspowner", acl: "n.nspacl"))
            FROM pg_namespace n WHERE \(Self.userSchemas)
            ORDER BY 1 NULLS FIRST
            """, server
        )
        var facts = AccessChangeFacts(places: [])
        for row in schemas {
            var place = database
            if let schema = row.text("schema") { place = AccessObject(.schema, database: scope.database, schema: schema) }
            facts.places.append(place)
            if row.flag("revokes_as_owner") { facts.ownedPlaces.insert(place) }
            guard row.flag("grantable") else { continue }
            let word = place.level == .schema ? "USAGE" : "CONNECT"
            facts.passable.append(AccessGrant(scope.reader, [word], on: place, isGrantable: true))
        }
        facts.relations = try await relations(server)
        facts.later = try await laterGrants(server)
        return facts
    }

    /// Whether a REVOKE of the reader counts as one of `owner`. It does for a
    /// superuser and for the owner. A member of the owner that has a grant
    /// option in another way too can act as either, and the server does not
    /// say as which
    /// (https://www.postgresql.org/docs/current/sql-revoke.html#SQL-REVOKE-NOTES).
    private static func revokesAsOwner(_ owner: String, acl: String) -> String {
        """
        (SELECT me.rolsuper OR me.oid = \(owner) OR (pg_has_role(\(owner), 'USAGE') AND NOT EXISTS (
             SELECT 1 FROM aclexplode(\(acl)) g
             WHERE g.is_grantable AND g.grantee NOT IN (0, \(owner)) AND pg_has_role(g.grantee, 'USAGE')))
         FROM pg_roles me WHERE me.rolname = current_user)
        """
    }

    private func relations(_ server: any ActivityQuerying) async throws -> [AccessChangeFacts.Relation] {
        func has(_ words: [String], on kind: String) -> String {
            words.map { "has_\(kind)_privilege(c.oid, '\($0) WITH GRANT OPTION')" }.joined(separator: " AND ")
        }
        let sql = """
            SELECT n.nspname::text AS schema, c.relname::text AS name, c.relkind = 'S' AS is_sequence, o.rolname::text AS owner,
                   pg_has_role(c.relowner, 'USAGE') AS acts_as_owner,
                   CASE WHEN c.relkind = 'S' THEN \(has(["SELECT"], on: "sequence")) ELSE \(has(["SELECT"], on: "table")) END AS reads,
                   CASE WHEN c.relkind = 'S' THEN \(has(["USAGE", "UPDATE"], on: "sequence"))
                        ELSE \(has(["INSERT", "UPDATE", "DELETE"], on: "table")) END AS writes,
                   \(Self.revokesAsOwner("c.relowner", acl: "c.relacl")) AS revokes_as_owner
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_roles o ON o.oid = c.relowner
            WHERE c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S') AND \(Self.userSchemas)
            ORDER BY 1, 2
            """
        return try await rows(sql, server).compactMap { row in
            guard let schema = row.text("schema"), let name = row.text("name"), let owner = row.text("owner") else { return nil }
            return AccessChangeFacts.Relation(
                schema: schema, name: name, isSequence: row.flag("is_sequence"), owner: AccountName(owner),
                ownerIsReader: row.flag("acts_as_owner"), isReadGrantable: row.flag("reads"), isWriteGrantable: row.flag("writes"),
                revokesAsOwner: row.flag("revokes_as_owner")
            )
        }
    }

    private func laterGrants(_ server: any ActivityQuerying) async throws -> [LaterGrant] {
        try await rows(Self.laterGrants(), server).compactMap(Self.laterGrant)
    }

    /// https://www.postgresql.org/docs/current/catalog-pg-default-acl.html
    /// - Parameter condition: one more, with its AND.
    static func laterGrants(_ condition: String = "") -> String {
        """
        SELECT m.rolname::text AS maker, n.nspname::text AS schema, d.defaclobjtype = 'S' AS is_sequence, h.rolname::text AS holder,
               pg_has_role(d.defaclrole, 'USAGE') AS changeable,
               string_agg(DISTINCT x.privilege_type, ',' ORDER BY x.privilege_type) AS privileges
        FROM pg_default_acl d CROSS JOIN LATERAL aclexplode(d.defaclacl) x JOIN pg_roles m ON m.oid = d.defaclrole
        LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace LEFT JOIN pg_roles h ON h.oid = x.grantee
        WHERE d.defaclobjtype IN ('r', 'S') AND x.grantee <> d.defaclrole\(condition)
        GROUP BY m.rolname, n.nspname, d.defaclobjtype, h.rolname, d.defaclrole
        """
    }

    static func laterGrant(_ row: AccountRow) -> LaterGrant? {
        guard let maker = row.text("maker") else { return nil }
        return LaterGrant(
            maker: AccountName(maker), schema: row.text("schema"), holder: row.text("holder").map { AccountName($0) } ?? everyone,
            privileges: row.list("privileges"), isForSequences: row.flag("is_sequence"), isChangeable: row.flag("changeable")
        )
    }

    // MARK: Statements

    /// `USAGE` on a sequence is for the `nextval` of a column's default
    /// (https://www.postgresql.org/docs/current/ddl-priv.html).
    private static func words(_ preset: AccessPreset, isSequence: Bool) -> [String] {
        switch (preset, isSequence) {
        case (.noAccess, _), (.readOnly, true): []
        case (.readOnly, false): ["SELECT"]
        case (.readWrite, true): ["USAGE", "SELECT"]
        case (.readWrite, false): ["SELECT", "INSERT", "UPDATE", "DELETE"]
        }
    }

    /// What the account has already is looked up in `basis`, the state before
    /// the REVOKE. That holds because no REVOKE names a word the preset wants.
    public func proposal(for request: AccessRequest, basis: AccessChangeBasis, scope: AccessScope) -> AccessProposal {
        var plan = PostgresAccessPlan(request: request, basis: basis, quote: quoteIdentifier)
        plan.takeBack()
        if request.preset != .noAccess {
            plan.openTheWay()
            for isSequence in [false, true] { plan.give(Self.words(request.preset, isSequence: isSequence), isSequence: isSequence) }
        }
        plan.setLater(
            tables: Self.words(request.preset, isSequence: false), sequences: Self.words(request.preset, isSequence: true), reader: scope.reader
        )
        return plan.finished
    }
}

private struct PostgresAccessPlan {
    /// What the account holds itself on a table, and loses.
    private struct Held {
        let relation: AccessChangeFacts.Relation
        let grants: [AccessGrant]
    }

    let request: AccessRequest
    let basis: AccessChangeBasis
    let quote: (String) -> String
    private var proposal = AccessProposal()
    private var skipped: Set<AccessChangeFacts.Relation> = []

    init(request: AccessRequest, basis: AccessChangeBasis, quote: @escaping (String) -> String) {
        self.request = request
        self.basis = basis
        self.quote = quote
    }

    var finished: AccessProposal {
        var proposal = self.proposal
        proposal.leftOut = Dictionary(grouping: skipped, by: \.owner).mapValues(\.count)
        return proposal
    }

    private var account: AccountName { request.account.name }
    private var holder: String { quote(account.name) }

    private var schemas: [String] {
        if let schema = request.place.schema { return [schema] }
        return basis.facts.places.compactMap(\.schema)
    }

    private func place(_ schema: String) -> AccessObject {
        AccessObject(.schema, database: request.place.database, schema: schema)
    }

    private func object(_ relation: AccessChangeFacts.Relation) -> AccessObject {
        AccessObject(.table, database: request.place.database, schema: relation.schema, name: relation.name)
    }

    private func own(on object: AccessObject) -> [AccessGrant] {
        basis.grants.filter { $0.holder == account && $0.kind == .granted && $0.object == object }
    }

    private func canPass(_ word: String, on object: AccessObject) -> Bool {
        basis.facts.passable.contains { $0.object == object && $0.privileges.contains(word) }
    }

    /// Whether the preset ends `word`. What a preset leaves or gives is never
    /// in a REVOKE, so that no statement has to give it back.
    private func isTaken(_ word: String, isSequence: Bool = false) -> Bool {
        switch request.preset {
        case .noAccess: true
        case .readWrite: false
        // A read-only account keeps no right to move a sequence on.
        case .readOnly: word != "SELECT" && word != "CONNECT" && (isSequence || word != "USAGE")
        }
    }

    /// `schema.table`, or all of them when nothing is left out.
    private func target(_ relations: [AccessChangeFacts.Relation], isAll: Bool, isSequence: Bool) -> String {
        let kind = isSequence ? "SEQUENCE" : "TABLE"
        if isAll {
            let names = Set(relations.map(\.schema)).sorted().map(quote).joined(separator: ", ")
            return "ALL \(kind)S IN SCHEMA \(names)"
        }
        return "\(kind) " + relations.map { "\(quote($0.schema)).\(quote($0.name))" }.joined(separator: ", ")
    }

    private func isGrantable(_ relation: AccessChangeFacts.Relation, _ words: [String]) -> Bool {
        (!words.contains("SELECT") || relation.isReadGrantable) && (words.allSatisfy { $0 == "SELECT" } || relation.isWriteGrantable)
    }

    // MARK: Taking back

    /// What the account holds itself, named word by word. A REVOKE on a
    /// table takes the privileges on its columns with it
    /// (https://www.postgresql.org/docs/current/sql-revoke.html). It leaves
    /// what another role granted, so that is not counted as taken.
    mutating func takeBack() {
        let isInPlace = Set(schemas)
        let own = basis.grants.filter { $0.holder == account && $0.kind == .granted && $0.object.schema.map(isInPlace.contains) == true }
        for isSequence in [false, true] {
            let kind = basis.facts.relations.filter { $0.isSequence == isSequence && isInPlace.contains($0.schema) }
            var held: [Held] = []
            let byTable = Dictionary(grouping: own.filter { [.table, .column].contains($0.object.level) }) {
                AccessObject(.table, database: $0.object.database, schema: $0.object.schema, name: $0.object.name)
            }
            for relation in kind {
                let grants = (byTable[object(relation)] ?? []).compactMap { grant -> AccessGrant? in
                    var part = grant
                    part.privileges = grant.privileges.filter { isTaken($0, isSequence: isSequence) }
                    return part.privileges.isEmpty ? nil : part
                }
                if !grants.isEmpty { held.append(Held(relation: relation, grants: grants)) }
            }
            var words = Self.words(held)
            guard !words.isEmpty else { continue }
            let allowed = held.filter { isGrantable($0.relation, words) }
            guard !allowed.isEmpty else {
                miss("\(words.joined(separator: ", ")) ON \(target(held.map(\.relation), isAll: true, isSequence: isSequence)) WITH GRANT OPTION")
                continue
            }
            for one in held where !isGrantable(one.relation, words) { skipped.insert(one.relation) }
            // As the owner nothing of another grantor can be reached.
            let reached = allowed.compactMap { one -> Held? in
                let grants = one.relation.revokesAsOwner ? one.grants.filter { $0.grantor == nil } : one.grants
                return grants.isEmpty ? nil : Held(relation: one.relation, grants: grants)
            }
            guard !reached.isEmpty else { continue }
            words = Self.words(reached)
            let touched = Set(reached.map(\.relation.schema))
            let isAll = kind.filter { touched.contains($0.schema) }.allSatisfy { isGrantable($0, words) }
            let objects = target(reached.map(\.relation), isAll: isAll, isSequence: isSequence)
            proposal.doubtful += reached.filter { !$0.relation.revokesAsOwner }.flatMap(\.grants)
            proposal.edits.append(AccessEdit(
                "REVOKE \(words.joined(separator: ", ")) ON \(objects) FROM \(holder)",
                takes: reached.filter(\.relation.revokesAsOwner).flatMap(\.grants)
            ))
        }
        takeBackPlaces(own.filter { $0.object.level == .schema })
    }

    private static func words(_ held: [Held]) -> [String] {
        Set(held.flatMap(\.grants).flatMap(\.privileges)).sorted()
    }

    private mutating func takeBackPlaces(_ own: [AccessGrant]) {
        var grants = own
        if request.place.level == .database, request.preset == .noAccess { grants += self.own(on: request.place) }
        for grant in grants {
            var part = grant
            part.privileges = grant.privileges.filter { isTaken($0) }
            guard !part.privileges.isEmpty else { continue }
            let words = part.privileges.joined(separator: ", ")
            let target = grant.object.level == .schema
                ? "SCHEMA \(quote(grant.object.schema ?? ""))" : "DATABASE \(quote(grant.object.database ?? ""))"
            let needed = grant.object.level == .schema ? "USAGE" : "CONNECT"
            guard canPass(needed, on: grant.object) else {
                miss("\(words) ON \(target) WITH GRANT OPTION")
                continue
            }
            let isOwners = basis.facts.ownedPlaces.contains(grant.object)
            if isOwners, grant.grantor != nil { continue }
            if !isOwners { proposal.doubtful.append(part) }
            let sql = "REVOKE \(words) ON \(target) FROM \(holder)"
            // Two grantors of the same words are taken on with one statement.
            guard !proposal.edits.contains(where: { $0.sql == sql }) else { continue }
            proposal.edits.append(AccessEdit(sql, takes: isOwners ? [part] : []))
        }
    }

    private mutating func miss(_ privilege: String) {
        if !proposal.missing.contains(privilege) { proposal.missing.append(privilege) }
    }

    // MARK: Giving

    /// CONNECT is everybody's unless somebody took it away.
    mutating func openTheWay() {
        let database = AccessObject(.database, database: request.place.database)
        let mayConnect = basis.grants.contains { grant in
            basis.active.contains(grant.holder) && grant.object == database && (grant.kind == .owned || grant.privileges.contains("CONNECT"))
        }
        if !mayConnect {
            let target = "DATABASE \(quote(request.place.database ?? ""))"
            if canPass("CONNECT", on: database) {
                proposal.edits.append(AccessEdit("GRANT CONNECT ON \(target) TO \(holder)", gives: [AccessGrant(account, ["CONNECT"], on: database)]))
            } else {
                miss("CONNECT ON \(target) WITH GRANT OPTION")
            }
        }
        let closed = schemas.filter { schema in
            !basis.grants.contains { grant in
                guard grant.holder == account, grant.object == place(schema) else { return false }
                return grant.kind == .owned || grant.privileges.contains("USAGE")
            }
        }
        let open = closed.filter { canPass("USAGE", on: place($0)) }
        for schema in closed where !canPass("USAGE", on: place(schema)) {
            // In a schema of somebody else the way can be open already.
            let isOpen = basis.grants.contains { grant in
                basis.active.contains(grant.holder) && grant.object == place(schema) && grant.privileges.contains("USAGE")
            }
            if !isOpen { miss("USAGE ON SCHEMA \(quote(schema)) WITH GRANT OPTION") }
        }
        guard !open.isEmpty else { return }
        proposal.edits.append(AccessEdit(
            "GRANT USAGE ON SCHEMA \(open.map(quote).joined(separator: ", ")) TO \(holder)",
            gives: open.map { AccessGrant(account, ["USAGE"], on: place($0)) }
        ))
    }

    mutating func give(_ words: [String], isSequence: Bool) {
        let isInPlace = Set(schemas)
        let relations = basis.facts.relations.filter { $0.isSequence == isSequence && isInPlace.contains($0.schema) }
        guard !words.isEmpty, !relations.isEmpty else { return }
        let allowed = relations.filter { isGrantable($0, words) }
        guard !allowed.isEmpty else {
            return miss("\(words.joined(separator: ", ")) ON \(target(relations, isAll: true, isSequence: isSequence)) WITH GRANT OPTION")
        }
        skipped.formUnion(relations.filter { !isGrantable($0, words) })
        let held = Dictionary(grouping: basis.grants.filter { $0.holder == account }, by: \.object)
        let isComplete = allowed.allSatisfy { relation in
            let grants = held[object(relation)] ?? []
            return grants.contains { $0.kind == .owned } || Set(grants.flatMap(\.privileges)).isSuperset(of: words)
        }
        guard !isComplete else { return }
        proposal.edits.append(AccessEdit(
            "GRANT \(words.joined(separator: ", ")) ON "
                + "\(target(allowed, isAll: allowed.count == relations.count, isSequence: isSequence)) TO \(holder)",
            gives: allowed.map { AccessGrant(account, words, on: object($0)) }
        ))
    }

    // MARK: Later tables

    /// Default privileges are kept for each role that makes tables, so those
    /// of every role that owns one here are changed, and those of the reader
    /// (https://www.postgresql.org/docs/current/sql-alterdefaultprivileges.html).
    mutating func setLater(tables: [String], sequences: [String], reader: AccountName) {
        let isInPlace = Set(schemas)
        var kept: [LaterGrant] = []
        for grant in basis.facts.later {
            // Those without a schema hold in every one.
            guard grant.schema.map(isInPlace.contains) ?? true, grant.holder == account || basis.active.contains(grant.holder) else { continue }
            let taken = grant.privileges.filter { request.preset == .noAccess || $0 != "SELECT" }
            let isWithin = grant.schema != nil || request.place.level == .database
            guard request.preset != .readWrite, grant.holder == account, grant.isChangeable, isWithin, !taken.isEmpty else {
                kept.append(grant)
                continue
            }
            let words = taken.joined(separator: ", "), kind = grant.isForSequences ? "SEQUENCES" : "TABLES"
            proposal.edits.append(AccessEdit("\(defaults(of: grant.maker, in: grant.schema.map { [$0] })) REVOKE \(words) ON \(kind) FROM \(holder)"))
            var rest = grant
            rest.privileges = taken
            proposal.takenLater.append(rest)
            rest.privileges = grant.privileges.filter { !taken.contains($0) }
            if !rest.privileges.isEmpty { kept.append(rest) }
        }
        proposal.keptLater = kept
        guard request.includesLater, !tables.isEmpty else { return }
        let owners = basis.facts.relations.filter { isInPlace.contains($0.schema) }
        var makers = [reader]
        for owner in owners where owner.ownerIsReader && !makers.contains(owner.owner) { makers.append(owner.owner) }
        for owner in owners where !owner.ownerIsReader && !proposal.uncoveredMakers.contains(owner.owner) {
            proposal.uncoveredMakers.append(owner.owner)
        }
        // Default privileges name schemas that exist, so one made later is
        // not covered: the statement without a schema would hold for all.
        for maker in makers where !schemas.isEmpty {
            let start = defaults(of: maker, in: schemas)
            proposal.edits.append(AccessEdit("\(start) GRANT \(tables.joined(separator: ", ")) ON TABLES TO \(holder)"))
            if !sequences.isEmpty {
                proposal.edits.append(AccessEdit("\(start) GRANT \(sequences.joined(separator: ", ")) ON SEQUENCES TO \(holder)"))
            }
        }
        proposal.coveredMakers = makers
    }

    private func defaults(of maker: AccountName, in schemas: [String]?) -> String {
        let place = schemas.map { " IN SCHEMA " + $0.map(quote).joined(separator: ", ") } ?? ""
        return "ALTER DEFAULT PRIVILEGES FOR ROLE \(quote(maker.name))\(place)"
    }
}
