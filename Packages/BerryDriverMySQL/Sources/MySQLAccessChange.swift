import BerryDriverKit

/// A grant on `db.*` holds for every table in the database, also for later
/// ones (https://dev.mysql.com/doc/refman/8.4/en/grant.html).
extension MySQLDialect: AccessChanging {
    public var asksAboutLaterTables: Bool { false }

    private static let systemDatabases = ["information_schema", "performance_schema", "mysql", "sys"]

    /// GRANT OPTION on a database lets the reader pass on what it holds there,
    /// also through a privilege on the whole server. A reader who may write
    /// to the grant tables passes on anything
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant.html). Where the server
    /// compares names without regard to letter case it keeps those of grants
    /// in lower case
    /// (https://dev.mysql.com/doc/refman/8.4/en/identifier-case-sensitivity.html).
    public func changeFacts(
        _ server: any ActivityQuerying, readerHolders: [AccountName], scope: AccessScope
    ) async throws -> AccessChangeFacts {
        let hidden = Self.systemDatabases.map(stringLiteral).joined(separator: ", ")
        let databases = try await rows(
            """
            SELECT CASE WHEN @@lower_case_table_names = 0 THEN SCHEMA_NAME ELSE LOWER(SCHEMA_NAME) END AS name
            FROM information_schema.SCHEMATA WHERE LOWER(SCHEMA_NAME) NOT IN (\(hidden)) ORDER BY SCHEMA_NAME
            """, server
        ).compactMap { $0.text("name") }
        let held = try await self.grants(to: readerHolders, server, scope: scope).filter { readerHolders.contains($0.holder) }
        let writesGrantTables = Self.words(held, in: "mysql", scope: scope).contains("UPDATE")
        var facts = AccessChangeFacts(places: databases.map { AccessObject(.database, database: $0) })
        for place in facts.places {
            var words = writesGrantTables ? Self.databasePrivileges : []
            if !writesGrantTables, held.contains(where: { $0.isGrantable && Self.reaches($0, place.database ?? "", scope: scope) }) {
                words = Self.words(held, in: place.database ?? "", scope: scope).sorted()
            }
            if !words.isEmpty { facts.passable.append(AccessGrant(scope.reader, words, on: place, isGrantable: true)) }
        }
        return facts
    }

    private static func reaches(_ grant: AccessGrant, _ database: String, scope: AccessScope) -> Bool {
        switch grant.object.level {
        case .server: true
        case .database: scope.covers(grant.object.database ?? "", database: database)
        case .schema, .table, .column, .routine, .principal: false
        }
    }

    /// What `grants` give in the whole of `database`, a partial revoke
    /// counted off.
    private static func words(_ grants: [AccessGrant], in database: String, scope: AccessScope) -> Set<String> {
        let reaching = grants.filter { reaches($0, database, scope: scope) }
        var found: Set<String> = []
        for grant in reaching where grant.kind == .granted {
            let denied = reaching.filter { $0.kind == .denied && $0.holder == grant.holder && grant.object.level == .server }
            found.formUnion(Set(grant.privileges).subtracting(denied.flatMap(\.privileges)))
        }
        return found
    }

    /// What can be held on a database
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-privileges).
    private static let databasePrivileges = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "REFERENCES", "INDEX", "ALTER", "CREATE TEMPORARY TABLES", "LOCK TABLES",
        "CREATE VIEW", "SHOW VIEW", "CREATE ROUTINE", "ALTER ROUTINE", "EXECUTE", "EVENT", "TRIGGER",
    ]
    private static let reading = ["SELECT", "SHOW VIEW"]
    private static let writing = reading + ["INSERT", "UPDATE", "DELETE"]
    /// What changes rows or tables. `DELETE HISTORY` is MariaDB's.
    private static let changing: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "DELETE HISTORY", "CREATE", "DROP", "INDEX", "ALTER", "CREATE VIEW", "CREATE ROUTINE", "ALTER ROUTINE",
        "EVENT", "TRIGGER",
    ]

    public func proposal(for request: AccessRequest, basis: AccessChangeBasis, scope: AccessScope) -> AccessProposal {
        var proposal = AccessProposal()
        guard !request.account.hasEmptyHost else {
            proposal.refusal = .hostIsEmpty
            return proposal
        }
        let account = request.account.name, database = request.place.database ?? ""
        let own = basis.grants.filter { $0.holder == account && $0.kind != .owned }
        // The texts of grants that name this database alone. A wider pattern
        // is about other databases too and stays.
        let named = own.filter { $0.object.level == .database && Self.names($0.object.database ?? "", database, scope: scope) }
        let granted = named.filter { $0.kind == .granted }
        let wider = own.filter { grant in
            guard grant.kind == .granted, grant.object.level == .database else { return false }
            let pattern = grant.object.database ?? ""
            return !Self.names(pattern, database, scope: scope) && scope.covers(pattern, database: database)
        }

        takeBack(request, own: own, named: named, basis: basis, scope: scope, into: &proposal)
        guard request.preset != .noAccess else {
            // The first matching row alone counts, so what a wider pattern
            // gives was out of use here until now (see `carry`).
            if proposal.missing.isEmpty, !granted.isEmpty { proposal.uncovered = wider }
            return proposal
        }
        let words = request.preset == .readOnly ? Self.reading : Self.writing
        let lacking = words.filter { !Self.canPass($0, on: request.place, basis) }
        guard lacking.isEmpty else {
            let holdsNothing = lacking.count == words.count
            proposal.missing.append("\(holdsNothing ? "" : lacking.joined(separator: ", ") + ", ")GRANT OPTION ON \(quoteIdentifier(database)).*")
            return proposal
        }
        // A second text for the same database would make the server choose
        // between two grants, of which it takes the first alone.
        let text = named.first { $0.kind == .granted }?.object.database ?? Self.escaped(database, scope: scope)
        let lifted = named.compactMap { grant -> AccessGrant? in
            guard grant.kind == .denied else { return nil }
            var part = grant
            part.privileges = grant.privileges.filter(words.contains)
            return part.privileges.isEmpty ? nil : part
        }
        // Without a grant for this database one on a pattern counts here.
        let patterns = granted.isEmpty ? wider : []
        let held = Set((granted + patterns).flatMap(\.privileges))
        var isGiven = held.isSuperset(of: words)
        if !patterns.isEmpty {
            // Which of several is in use is not known, and one that changes
            // rows is not enough for an account that only reads.
            isGiven = isGiven && patterns.count == 1 && (request.preset == .readWrite || held.isDisjoint(with: Self.changing))
        }
        guard !lifted.isEmpty || !isGiven else { return proposal }
        let carried = carry(patterns, beside: words, request: request, basis: basis, into: &proposal)
        proposal.edits.append(AccessEdit(
            "GRANT \((words + carried).joined(separator: ", ")) ON \(quoteIdentifier(text)).* TO \(quotedUserAt(account.name, account.host))",
            gives: [AccessGrant(account, words + carried, on: AccessObject(.database, database: text))], takes: lifted
        ))
        return proposal
    }

    /// What `patterns` give and the preset leaves, to be given again with the
    /// new grant. MySQL uses the first row that matches a database, the most
    /// specific one, and not the wider ones behind it
    /// (https://dev.mysql.com/doc/refman/8.4/en/request-access.html), and so
    /// does MariaDB (`acl_get` in
    /// https://github.com/MariaDB/server/blob/11.4/sql/sql_acl.cc). A grant
    /// for the one database would end what a pattern gives in it. With
    /// several patterns only what all of them give is sure to hold now.
    /// What is not carried over is named in `proposal`.
    private func carry(
        _ patterns: [AccessGrant], beside words: [String], request: AccessRequest, basis: AccessChangeBasis, into proposal: inout AccessProposal
    ) -> [String] {
        var carried: [String] = []
        for pattern in patterns {
            var lost: [String] = []
            for word in pattern.privileges where !words.contains(word) && !carried.contains(word) {
                let isLeft = request.preset == .readWrite || !Self.changing.contains(word)
                let isSure = patterns.allSatisfy { $0.privileges.contains(word) }
                if isLeft, isSure, Self.databasePrivileges.contains(word), Self.canPass(word, on: request.place, basis) {
                    carried.append(word)
                } else {
                    lost.append(word)
                }
            }
            if pattern.isGrantable, !lost.contains(MariaDBPrivileges.grantOption) { lost.append(MariaDBPrivileges.grantOption) }
            guard !lost.isEmpty else { continue }
            var part = pattern
            part.privileges = lost
            proposal.replaced.append(part)
        }
        return carried
    }

    private func takeBack(
        _ request: AccessRequest, own: [AccessGrant], named: [AccessGrant], basis: AccessChangeBasis, scope: AccessScope,
        into proposal: inout AccessProposal
    ) {
        guard request.preset != .readWrite else { return }
        let account = quotedUserAt(request.account.name.name, request.account.name.host), database = request.place.database ?? ""
        func taken(_ grant: AccessGrant) -> AccessGrant? {
            guard grant.kind == .granted else { return nil }
            var part = grant
            part.privileges = grant.privileges.filter { request.preset == .noAccess || Self.changing.contains($0) }
            return part.privileges.isEmpty ? nil : part
        }
        let option = MariaDBPrivileges.grantOption
        func words(_ grant: AccessGrant) -> String {
            // The option is kept on the grant and would be left behind. Held
            // alone it is a privilege of the grant already.
            let isLeft = request.preset == .noAccess && grant.isGrantable && !grant.privileges.contains(option)
            return (grant.privileges + (isLeft ? [option] : [])).joined(separator: ", ")
        }
        var edits: [AccessEdit] = []
        // Columns first: their table's REVOKE can take them along, and
        // there would be nothing left to name.
        for level in [AccessObject.Level.column, .table] {
            for grant in own.filter({ $0.object.level == level && $0.object.database == database }).compactMap(taken) {
                let table = "\(quoteIdentifier(database)).\(quoteIdentifier(grant.object.name ?? ""))"
                let column = quoteIdentifier(grant.object.column ?? "")
                let list = level == .table ? words(grant) : grant.privileges.map { "\($0) (\(column))" }.joined(separator: ", ")
                edits.append(AccessEdit("REVOKE \(list) ON \(table) FROM \(account)", takes: [grant]))
            }
        }
        // With partial revokes a REVOKE on a database also limits what is
        // held on the whole server
        // (https://dev.mysql.com/doc/refman/8.4/en/partial-revokes.html).
        var onServer: [String] = []
        if scope.product == .mysql(matchesWildcards: false) {
            let restricted = Set(named.filter { $0.kind == .denied }.flatMap(\.privileges))
            onServer = own.filter { $0.object.level == .server }.compactMap(taken).flatMap(\.privileges)
                .filter { Self.databasePrivileges.contains($0) && !restricted.contains($0) }
        }
        var grants = named.compactMap(taken)
        if grants.isEmpty, !onServer.isEmpty {
            grants = [AccessGrant(request.account.name, [], on: AccessObject(.database, database: database))]
        }
        for (index, grant) in grants.enumerated() {
            var all = grant
            let added = index == 0 ? onServer.filter { !grant.privileges.contains($0) } : []
            all.privileges += added
            let place = AccessObject(.database, database: database)
            let limits = index == 0 && !onServer.isEmpty ? [AccessGrant(request.account.name, onServer, on: place, kind: .denied)] : []
            edits.append(AccessEdit(
                "REVOKE \(words(all)) ON \(quoteIdentifier(grant.object.database ?? "")).* FROM \(account)", gives: limits,
                takes: grant.privileges.isEmpty ? [] : [grant]
            ))
        }
        // A REVOKE asks for the same rights as a GRANT.
        let needed = Set(edits.flatMap { $0.takes + $0.gives }.flatMap(\.privileges))
        let lacking = needed.subtracting([option]).filter { !Self.canPass($0, on: request.place, basis) }
        // Whoever can pass anything on here has the option.
        let lacksOption = needed.contains(option) && !basis.facts.passable.contains { $0.object == request.place }
        guard lacking.isEmpty, !lacksOption else {
            proposal.missing.append("\((lacking.sorted() + [option]).joined(separator: ", ")) ON \(quoteIdentifier(database)).*")
            return
        }
        proposal.edits += edits
    }

    private static func canPass(_ word: String, on place: AccessObject, _ basis: AccessChangeBasis) -> Bool {
        basis.facts.passable.contains { $0.object == place && $0.privileges.contains(word) }
    }

    /// Whether `pattern` is `database`, written with its wildcards escaped
    /// or not.
    private static func names(_ pattern: String, _ database: String, scope: AccessScope) -> Bool {
        pattern == database || pattern == escaped(database, scope: scope)
    }

    /// The database alone, where `_` and `%` stand for other characters
    /// (https://dev.mysql.com/doc/refman/8.4/en/grant.html#grant-quoting).
    static func escaped(_ database: String, scope: AccessScope) -> String {
        guard scope.product != .mysql(matchesWildcards: false) else { return database }
        return database.reduce(into: "") { text, character in
            if "_%\\".contains(character) { text.append("\\") }
            text.append(character)
        }
    }
}
