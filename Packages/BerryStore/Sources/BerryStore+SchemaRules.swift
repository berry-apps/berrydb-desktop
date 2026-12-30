import Foundation
import GRDB

/// The rules of one stored table or view: constraints, how its indexes are
/// built, what its foreign keys do. The text is JSON whose shape the reader of
/// the catalog decides; the store keeps it as it keeps a definition.
public struct SchemaRulesRecord: Sendable, Equatable {
    public let database: String?
    public let name: String
    /// `"table"` or `"view"`.
    public let kind: String
    public let rules: String

    public init(database: String?, name: String, kind: String, rules: String) {
        self.database = database
        self.name = name
        self.kind = kind
        self.rules = rules
    }
}

/// The rules of one object before and after a recorded change.
public struct SchemaRulesChange: Sendable, Equatable {
    public let id: Int64
    public let object: SchemaObjectKey
}

/// Rules are kept apart from the versions of `schema_object`: a version
/// compares by its definition, and rules inside it would make every table
/// read by an earlier version of the app look changed at its next read. A
/// stored object without a row here has not had its rules read.
extension BerryStore {
    /// How a pass records rules that changed: under the change it wrote at
    /// `now`, or under one of its own. With `openSince` it also reads those
    /// that the passes since then did not get to, which belong to the changes
    /// of these passes.
    public struct RulesHistory: Sendable {
        let now: Date
        let readAt: Date
        let openSince: Date?
        let difference: @Sendable (_ before: String, _ after: String) -> RulesDifference

        /// `readAt` is when the rules had been read. `difference` compares two
        /// different texts, since the store does not know their shape.
        public init(
            now: Date, readAt: Date, openSince: Date? = nil,
            difference: @escaping @Sendable (_ before: String, _ after: String) -> RulesDifference
        ) {
            self.now = now
            self.readAt = readAt
            self.openSince = openSince
            self.difference = difference
        }
    }

    public enum RulesDifference: Sendable {
        /// No change of the schema.
        case none
        /// Foreign keys were added, removed or pointed elsewhere, which the
        /// stored relations tell as well.
        case onlyKeys
        case rules
    }

    /// Writes the rules of the objects that are still current and whose
    /// rules are not stored like this yet, in one transaction. Returns whether
    /// it wrote any. With `history`, a change of rules that were read before is
    /// recorded; the first reading of an object is not.
    ///
    /// The write is refused with `ScopeChanged` like the other writes of a
    /// pass.
    @discardableResult
    public func applySchemaRules(
        profileID: UUID, rules: [SchemaRulesRecord], scope: PassScope?, history: RulesHistory? = nil
    ) throws -> Bool {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            let isCurrent = try db.cachedStatement(sql: """
                SELECT 1 FROM schema_object
                WHERE profileID = ? AND database = ? AND name = ? AND kind = ? AND removedAt IS NULL
                """)
            let stored = try db.cachedStatement(sql: """
                SELECT rules, isOutdated, recordedFrom, recordedFrom >= ? AS isRecent FROM schema_object_rules
                WHERE profileID = ? AND database = ? AND name = ? AND kind = ?
                """)
            let record = try db.cachedStatement(sql: """
                INSERT INTO schema_rules_change (profileID, database, name, kind, changeID, before, after, isCounted)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let hasVersion = try db.cachedStatement(sql: """
                SELECT EXISTS (SELECT 1 FROM schema_object INDEXED BY schema_object_change
                    WHERE profileID = ? AND database = ? AND name = ? AND kind = ? AND changeID = ?)
                """)
            let hasKeys = try db.cachedStatement(sql: """
                SELECT EXISTS (SELECT 1 FROM schema_relation INDEXED BY schema_relation_change
                        WHERE profileID = ?1 AND srcDatabase = ?2 AND srcName = ?3 AND ?4 = 'table' AND changeID = ?5)
                    OR EXISTS (SELECT 1 FROM schema_relation INDEXED BY schema_relation_removed_change
                        WHERE profileID = ?1 AND srcDatabase = ?2 AND srcName = ?3 AND ?4 = 'table' AND removedByChangeID = ?5)
                """)
            let save = try db.cachedStatement(sql: """
                INSERT OR REPLACE INTO schema_object_rules (profileID, database, name, kind, rules, recordedFrom) VALUES (?, ?, ?, ?, ?, ?)
                """)
            var isChanged = false
            // Newest first.
            var open: [RecordedChange] = []
            if let since = history?.openSince {
                // Those of another place are of another window. One of an
                // earlier version does not say.
                open = try Row.fetchAll(db, sql: """
                    SELECT id, at FROM schema_change
                    WHERE profileID = ?1 AND at >= ?2 AND (?3 IS NULL OR place IS NULL OR place = ?3)
                    ORDER BY at DESC, id DESC
                    """, arguments: [profileID, since, scope?.place]
                ).map { RecordedChange(id: $0["id"], at: $0["at"]) }
            }
            let now = history?.now ?? Date()
            // Compared in the store, which keeps milliseconds.
            let openFrom: StatementArguments = [history?.openSince ?? now]
            var latest: Date?
            var recorded: [Int64: Int] = [:]
            for object in rules {
                let key: StatementArguments = [profileID, SchemaNamespace.stored(object.database), object.name, object.kind]
                guard try Bool.fetchOne(isCurrent, arguments: key) == true else { continue }
                let after = StoredDefinition(text: object.rules)
                // When these rules began, as far as the history can tell.
                var since = now
                if let row = try Row.fetchOne(stored, arguments: openFrom + key) {
                    let before: StoredDefinition = row["rules"]
                    let began: Date? = row["recordedFrom"]
                    // Without a time they were written by a version of the app
                    // that keeps none, and are known from now on.
                    if before.text == object.rules, row["isOutdated"] == false, began != nil { continue }
                    let difference = before.text == object.rules ? nil : history?.difference(before.text, object.rules)
                    if let history, let difference, difference != .none {
                        if open.isEmpty { open = [try Self.change(at: history.now, profileID: profileID, place: scope?.place, db)] }
                        // The one that changed the object, else the newest.
                        var change = open[0]
                        var isVersion = false
                        var isKey = false
                        for candidate in open {
                            isVersion = try Bool.fetchOne(hasVersion, arguments: key + [candidate.id]) == true
                            isKey = try Bool.fetchOne(hasKeys, arguments: key + [candidate.id]) == true
                            if isVersion || isKey {
                                change = candidate
                                break
                            }
                        }
                        // The table is counted already when its columns or
                        // indexes changed, and a key when it is a relation.
                        let isCounted = !isVersion && !(isKey && difference == .onlyKeys)
                        try record.execute(arguments: key + [change.id, before, after, isCounted])
                        recorded[change.id, default: 0] += isCounted ? 1 : 0
                        latest = max(latest ?? change.at, change.at)
                        since = min(since, change.at)
                    }
                    if row["isOutdated"] {
                        // They belong to the version that outdated the others,
                        // which were closed when it was written, if this pass
                        // follows it at once. Read later, they can have changed
                        // in between, and that time stays without rules.
                        let isRecent: Bool? = row["isRecent"]
                        since = isRecent == true ? began ?? now : now
                    } else {
                        // One instant has one text of rules.
                        since = max(since, began ?? since)
                        try Self.closeRules(of: key, at: since, db)
                    }
                }
                try save.execute(arguments: key + [after, since])
                isChanged = true
            }
            if let history, isChanged {
                try db.execute(
                    sql: "UPDATE schema_graph_state SET rulesFrom = ? WHERE profileID = ? AND rulesFrom IS NULL",
                    arguments: [history.now, profileID]
                )
            }
            if let history, let latest {
                // A reading of rules that failed leaves them older than the
                // rest, so they can have changed before the last check.
                for (changeID, count) in recorded {
                    try db.execute(sql: """
                        UPDATE schema_change SET rulesChanged = rulesChanged + ?1, finishedAt = ?2,
                            previousCheckAt = (SELECT MIN(COALESCE(rulesCheckedAt, rulesFrom), COALESCE(previousCheckAt, rulesCheckedAt, rulesFrom))
                                               FROM schema_graph_state WHERE profileID = ?3)
                        WHERE id = ?4
                        """, arguments: [count, history.readAt, profileID, changeID])
                }
                // Without a recorded change the revision stays: the graphs
                // kept by it hold no rules.
                try Self.upsertState(db, profileID: profileID) {
                    $0.lastChangedAt = max($0.lastChangedAt ?? latest, latest)
                    $0.revision += 1
                }
            }
            return isChanged
        }
    }

    private struct RecordedChange {
        let id: Int64
        let at: Date
    }

    /// The change the pass at `now` wrote, or a new one.
    private static func change(at now: Date, profileID: UUID, place: String?, _ db: Database) throws -> RecordedChange {
        let own = try Int64.fetchOne(
            db, sql: "SELECT id FROM schema_change WHERE profileID = ? AND at = ? ORDER BY id DESC LIMIT 1", arguments: [profileID, now]
        )
        var stamp = SchemaChangeStamp(profileID: profileID, now: now, place: place, id: own)
        return RecordedChange(id: try stamp.resolve(db), at: now)
    }

    /// The objects whose rules change `changeID` changed, at most `limit`,
    /// from the row `from` on. With `object`, the row of that one alone.
    public func schemaRulesChanges(
        profileID: UUID, changeID: Int64, of object: SchemaObjectKey? = nil, from: Int64 = 0, limit: Int
    ) throws -> [SchemaRulesChange] {
        var arguments: StatementArguments = [profileID, changeID, from]
        if let object { arguments += [SchemaNamespace.stored(object.database), object.name, object.kind] }
        return try read { db in
            try Row.fetchAll(db.cachedStatement(sql: Self.rulesChangesSQL(ofOne: object != nil)), arguments: arguments + [limit]).map {
                let key = SchemaObjectKey(database: SchemaNamespace.read($0[1]), name: $0[2], kind: $0[3])
                return SchemaRulesChange(id: $0[0], object: key)
            }
        }
    }

    static func rulesChangesSQL(ofOne: Bool) -> String {
        """
        SELECT id, database, name, kind
        FROM schema_rules_change INDEXED BY \(ofOne ? "schema_rules_change_object" : "schema_rules_change_entries")
        WHERE profileID = ? AND changeID = ? AND id >= ? \(ofOne ? "AND database = ? AND name = ? AND kind = ?" : "")
        ORDER BY id LIMIT ?
        """
    }

    /// The two texts of the changes with these ids, by id.
    public func schemaRulesTexts(ids: [Int64]) throws -> [Int64: (before: String, after: String)] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        return try read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT id, before, after FROM schema_rules_change WHERE id IN (\(placeholders))",
                arguments: StatementArguments(ids)
            )
            return Dictionary(uniqueKeysWithValues: rows.map { row in
                let (before, after): (StoredDefinition, StoredDefinition) = (row[1], row[2])
                return (row[0], (before.text, after.text))
            })
        }
    }

    /// The stored rules of the current objects called `names`, or of all.
    public func schemaRules(profileID: UUID, names: [String]? = nil) throws -> [SchemaRulesRecord] {
        try schemaRules(profileID: profileID, names: names, withOutdated: false)
    }

    /// `withOutdated` adds those of an object whose present version has not had
    /// its rules read, which are of the version before.
    package func schemaRules(profileID: UUID, names: [String]?, withOutdated: Bool) throws -> [SchemaRulesRecord] {
        try read { db in
            var sql = "SELECT database, name, kind, rules FROM schema_object_rules WHERE profileID = ?"
            if !withOutdated { sql += " AND NOT isOutdated" }
            var arguments: StatementArguments = [profileID]
            if let names {
                // One parameter, whatever the number of names.
                sql += " AND name IN (SELECT value FROM json_each(?))"
                arguments += [String(decoding: try JSONEncoder().encode(names), as: UTF8.self)]
            }
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                let rules: StoredDefinition = row["rules"]
                return SchemaRulesRecord(
                    database: SchemaNamespace.read(row["database"]), name: row["name"], kind: row["kind"], rules: rules.text
                )
            }
        }
    }

    /// The current objects, those without rules first. Rules without the time
    /// since when they are known have to be read again.
    public func schemaObjectsByRules(profileID: UUID) throws -> [(object: SchemaListedObject, hasRules: Bool)] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT o.database, o.name, o.kind, r.name IS NOT NULL AS hasRules FROM schema_object o
                LEFT JOIN schema_object_rules r
                  ON r.profileID = o.profileID AND r.database = o.database AND r.name = o.name AND r.kind = o.kind AND NOT r.isOutdated
                 AND r.recordedFrom IS NOT NULL
                WHERE o.profileID = ? AND o.removedAt IS NULL ORDER BY hasRules, o.database, o.name
                """, arguments: [profileID]
            ).map { row in
                let object = SchemaListedObject(
                    database: SchemaNamespace.read(row["database"]), name: row["name"], kind: row["kind"], fingerprint: nil
                )
                return (object, row["hasRules"])
            }
        }
    }

    /// Forgets the rules of objects that are no longer current.
    static func deleteOutdatedRules(profileID: UUID, _ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM schema_object_rules WHERE profileID = ?1 AND NOT EXISTS (
                SELECT 1 FROM schema_object o
                WHERE o.profileID = ?1 AND o.database = schema_object_rules.database AND o.name = schema_object_rules.name
                  AND o.kind = schema_object_rules.kind AND o.removedAt IS NULL
            )
            """, arguments: [profileID])
    }
}
