import Foundation
import GRDB

/// The scope a harvest pass started with: the stored `selectedSchemas` it
/// read, nil for the driver's default scope. A pass hands it to each of its
/// writes.
public struct PassScope: Sendable, Equatable {
    public let selectedSchemas: String?
    /// `ConnectionProfile.placeFingerprint(database:)` of the connection as it
    /// was opened, for what the pass records in the history. The saved one can
    /// have been edited since. Nil for where that leads.
    public let place: String?

    public init(selectedSchemas: String?, place: String? = nil) {
        self.selectedSchemas = selectedSchemas
        self.place = place
    }
}

/// A pass's write was refused because the stored scope is no longer the one
/// the pass started with: what it read describes the catalog of the old
/// scope, and writing it would bring back objects the new scope left out.
public struct ScopeChanged: Error, Equatable {
    public init() {}
}

extension BerryStore {
    /// Brings the stored objects and relations in line with a complete catalog
    /// listing, in one transaction.
    ///
    /// An object the listing no longer has is closed here, not when its detail
    /// would have been read: a drop is recorded at the pass that sees it, even
    /// if the pass stops before the detail work. A newly listed object gets a
    /// pending row with no definition, so an interrupted pass still leaves the
    /// object known and the next pass knows its detail is missing.
    ///
    /// The listing must cover the profile's whole scope; every stored object it
    /// leaves out is closed, and so is every stored relation `relations` leaves
    /// out. With `relations` nil the stored relations are left as they are: an
    /// engine that reads foreign keys only with each table's detail supplies
    /// them later through `applySchemaRelations`.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applySchemaListing(
        profileID: UUID, objects: [SchemaListedObject], relations: [SchemaListedRelation]?, now: Date,
        scope: PassScope? = nil
    ) throws -> SchemaListingOutcome {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            var change = SchemaChangeStamp(profileID: profileID, now: now, place: scope?.place)

            var currentObjects: [String: CurrentObject] = [:]
            let objectRows = try Row.fetchCursor(db, sql: """
                SELECT id, database, name, kind, fingerprint, definition IS NULL AS pending
                FROM schema_object WHERE profileID = ? AND removedAt IS NULL
                """, arguments: [profileID])
            while let row = try objectRows.next() {
                currentObjects[Self.schemaKey(row["database"], row["name"], row["kind"])] = CurrentObject(
                    id: row["id"], name: row["name"], fingerprint: row["fingerprint"], pending: row["pending"]
                )
            }

            var listedKeys = Set<String>()
            var detailNeeded: [SchemaListedObject] = []
            var added = 0
            for object in objects {
                let key = Self.schemaKey(SchemaNamespace.stored(object.database), object.name, object.kind)
                guard listedKeys.insert(key).inserted else { continue }
                if let current = currentObjects[key] {
                    // A missing fingerprint on either side cannot prove the
                    // structure is unchanged.
                    if current.pending || current.fingerprint == nil || object.fingerprint == nil
                        || current.fingerprint != object.fingerprint {
                        detailNeeded.append(object)
                    }
                } else {
                    var pending = SchemaObjectRecord(
                        profileID: profileID, database: object.database, name: object.name, kind: object.kind,
                        firstSeen: now, changeID: try change.resolve(db), needsEmbedding: true
                    )
                    try pending.insert(db)
                    detailNeeded.append(object)
                    added += 1
                }
            }
            var removed = 0
            var removedNames = Set<String>()
            for (key, current) in currentObjects where !listedKeys.contains(key) {
                try Self.closeObject(id: current.id, now: now, changeID: try change.resolve(db), replaced: false, db)
                removedNames.insert(current.name)
                removed += 1
            }
            if !removedNames.isEmpty {
                // Once this write commits, the current objects are exactly the
                // listed ones, so a removed name is still current only when
                // the listing has it. Asking the store instead, once per
                // removal, read every current row of the profile each time.
                try Self.deleteEmbeddings(of: removedNames.subtracting(objects.map(\.name)), profileID: profileID, db)
                try Self.closeRulesOfRemovedObjects(profileID: profileID, at: now, db)
                try Self.deleteOutdatedRules(profileID: profileID, db)
            }

            var relationDiff = RelationDiff()
            if let relations {
                relationDiff = try Self.applyRelationSet(relations, profileID: profileID, now: now, change: &change, db)
            }

            // Derived from the rows already read: a pending row is the only
            // kind without a definition, and removals are exactly the keys
            // that were not listed.
            let detailed = currentObjects.filter { listedKeys.contains($0.key) && !$0.value.pending }.count
            let changedGraph = added + removed > 0 || relationDiff.changedGraph
            try Self.upsertState(db, profileID: profileID) {
                $0.objectCount = listedKeys.count
                $0.detailedCount = detailed
                if changedGraph { $0.revision += 1 }
            }
            return SchemaListingOutcome(
                added: added, removed: removed,
                relationsAdded: relationDiff.added, relationsRemoved: relationDiff.removed,
                keysRecorded: relationDiff.keysRecorded, changeID: change.id, detailNeeded: detailNeeded
            )
        }
    }

    /// Writes the definitions of one chunk of objects, in one transaction.
    ///
    /// A pending row, with no definition yet, is completed in place: its first
    /// definition is not a change of anything, and a version for it would make
    /// every first harvest write two rows per table. A detail for an object the
    /// store has no current row for is dropped, because the listing that
    /// removed it is the newer fact and resurrecting it would contradict that.
    ///
    /// A row copied from the per-node graph is completed in place too when the
    /// new definition differs only in column order and column defaults. That
    /// store recorded each table's columns in dictionary order and never
    /// recorded a default, so neither is a change the first time such a table
    /// is read again: a `serial` key or a `DEFAULT now()` column would
    /// otherwise version nearly every table of a typical schema, and the
    /// change feed would report defaults that appeared out of nowhere. The
    /// row then keeps the new definition, defaults included. Any other
    /// difference closes the row and writes a new version.
    ///
    /// `changeID` attributes new versions to a change row an earlier call of
    /// the same pass created. With nil, the row is created when the first new
    /// version is written, and returned so the next chunk can pass it.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applySchemaDetails(
        profileID: UUID, details: [SchemaDetailWrite], now: Date, changeID: Int64?, scope: PassScope? = nil
    ) throws -> SchemaDetailOutcome {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            var change = SchemaChangeStamp(profileID: profileID, now: now, place: scope?.place, id: changeID)
            // The stored definition is read, and decompressed, only for a row
            // the upgrade wrote, the one case that compares it.
            let lookup = try db.cachedStatement(sql: """
                SELECT id, definition IS NULL AS pending, definitionHash, fingerprint, previousID, changeID, needsEmbedding
                FROM schema_object WHERE profileID = ? AND database = ? AND name = ? AND kind = ? AND removedAt IS NULL
                """)
            let storedDefinition = try db.cachedStatement(sql: "SELECT definition FROM schema_object WHERE id = ?")
            let complete = try db.cachedStatement(sql: """
                UPDATE schema_object SET definition = ?, definitionHash = ?, fingerprint = ?, columnText = ?, indexText = ?
                WHERE id = ?
                """)
            let forgetRules = try db.cachedStatement(sql: """
                UPDATE schema_object_rules SET isOutdated = 1, recordedFrom = ?
                WHERE profileID = ? AND database = ? AND name = ? AND kind = ?
                """)
            var changed = 0
            var unchanged = 0
            var completed = 0
            for detail in details {
                let arguments: StatementArguments = [profileID, SchemaNamespace.stored(detail.database), detail.name, detail.kind]
                guard let current = try Row.fetchOne(lookup, arguments: arguments) else { continue }
                let id: Int64 = current["id"]
                // Binding the definition compresses it, so only a write that
                // stores it binds it.
                func completeInPlace() throws {
                    try complete.execute(arguments: [
                        StoredDefinition(text: detail.definition), detail.definitionHash, detail.fingerprint,
                        detail.columnText, detail.indexText, id,
                    ])
                }
                if current["pending"] {
                    try completeInPlace()
                    completed += 1
                    continue
                }
                if (current["definitionHash"] as String?) == detail.definitionHash {
                    try db.execute(sql: "UPDATE schema_object SET fingerprint = ? WHERE id = ?", arguments: [detail.fingerprint, id])
                    unchanged += 1
                } else if Self.isUpgradedRow(current),
                          let stored = try StoredDefinition.fetchOne(storedDefinition, arguments: [id]),
                          Self.sameUpgradedDefinition(stored.text, detail.definition) {
                    try completeInPlace()
                    completed += 1
                } else {
                    let versionChange = try change.resolve(db)
                    // Closing clears the flag, so the new version takes over the
                    // closed row's place in the embedding queue.
                    let queued: Bool = current["needsEmbedding"]
                    try Self.closeObject(id: id, now: now, changeID: versionChange, replaced: true, db)
                    var next = SchemaObjectRecord(
                        profileID: profileID, database: detail.database, name: detail.name, kind: detail.kind,
                        fingerprint: detail.fingerprint, definitionHash: detail.definitionHash,
                        definition: detail.definition, columnText: detail.columnText, indexText: detail.indexText,
                        firstSeen: now,
                        previousID: id, changeID: versionChange, needsEmbedding: queued
                    )
                    try next.insert(db)
                    // They describe the version before.
                    try Self.closeRules(of: arguments, at: now, db)
                    let since: StatementArguments = [now]
                    try forgetRules.execute(arguments: since + arguments)
                    changed += 1
                }
            }
            // The detailed count moves only when a pending row gained its
            // definition; a new version replaces a row that already had one.
            if completed > 0 {
                let detailed = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM schema_object WHERE profileID = ? AND removedAt IS NULL AND definition IS NOT NULL
                    """, arguments: [profileID]) ?? 0
                try Self.upsertState(db, profileID: profileID) {
                    $0.detailedCount = detailed
                    $0.revision += 1
                }
            } else if changed > 0 {
                try Self.upsertState(db, profileID: profileID) { $0.revision += 1 }
            }
            return SchemaDetailOutcome(changed: changed, unchanged: unchanged, completed: completed, changeID: change.id)
        }
    }

    /// Brings the stored relations in line with `relations`, the complete
    /// foreign-key set of the profile's scope, in one transaction: the same
    /// diff a listing with relations performs, for an engine that reads
    /// foreign keys only with each table's detail.
    ///
    /// `changeID` attributes the added and closed relations to a change row an
    /// earlier call of the same pass created. With nil, the row is created
    /// when the first relation changes.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applySchemaRelations(
        profileID: UUID, relations: [SchemaListedRelation], now: Date, changeID: Int64?, scope: PassScope? = nil
    ) throws -> SchemaRelationOutcome {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            var change = SchemaChangeStamp(profileID: profileID, now: now, place: scope?.place, id: changeID)
            let diff = try Self.applyRelationSet(relations, profileID: profileID, now: now, change: &change, db)
            if diff.changedGraph {
                try Self.upsertState(db, profileID: profileID) { $0.revision += 1 }
            }
            return SchemaRelationOutcome(added: diff.added, removed: diff.removed, changeID: change.id)
        }
    }

    /// Replaces what is known about the sources of the profile's views with
    /// `views`, the complete result of one pass. A view it leaves out is one
    /// whose sources could not be read. Returns whether anything changed.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func applySchemaViewSources(
        profileID: UUID, views: [SchemaViewSources], scope: PassScope? = nil
    ) throws -> Bool {
        let encoder = JSONEncoder()
        var known: [SchemaViewSources.Name: String] = [:]
        for view in views {
            let names = Set(view.sources).map { [SchemaNamespace.stored($0.database), $0.name] }
                .sorted { $0.lexicographicallyPrecedes($1) }
            known[view.view] = String(decoding: try encoder.encode(names), as: UTF8.self)
        }
        return try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            var stored: [SchemaViewSources.Name: String] = [:]
            let rows = try Row.fetchCursor(
                db, sql: "SELECT database, name, sources FROM schema_view_sources WHERE profileID = ?", arguments: [profileID]
            )
            while let row = try rows.next() {
                stored[SchemaViewSources.Name(database: SchemaNamespace.read(row[0]), name: row[1])] = row[2]
            }
            guard stored != known else { return false }
            let delete = try db.cachedStatement(
                sql: "DELETE FROM schema_view_sources WHERE profileID = ? AND database = ? AND name = ?"
            )
            for view in stored.keys where known[view] == nil {
                try delete.execute(arguments: [profileID, SchemaNamespace.stored(view.database), view.name])
            }
            let save = try db.cachedStatement(sql: """
                INSERT OR REPLACE INTO schema_view_sources (profileID, database, name, sources) VALUES (?, ?, ?, ?)
                """)
            for (view, sources) in known where stored[view] != sources {
                try save.execute(arguments: [profileID, SchemaNamespace.stored(view.database), view.name, sources])
            }
            try Self.upsertState(db, profileID: profileID) { $0.revision += 1 }
            return true
        }
    }

    /// Forgets the sources of views that are gone or have a new version under
    /// `changeID`, for a pass that could not read them. Returns whether there
    /// were any.
    public func deleteOutdatedViewSources(profileID: UUID, changeID: Int64?, scope: PassScope? = nil) throws -> Bool {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            try db.execute(sql: """
                DELETE FROM schema_view_sources WHERE profileID = ?1 AND NOT EXISTS (
                    SELECT 1 FROM schema_object o
                    WHERE o.profileID = ?1 AND o.database = schema_view_sources.database AND o.name = schema_view_sources.name
                      AND o.kind = 'view' AND o.removedAt IS NULL AND o.changeID IS NOT ?2
                )
                """, arguments: [profileID, changeID ?? -1])
            guard db.changesCount > 0 else { return false }
            try Self.upsertState(db, profileID: profileID) { $0.revision += 1 }
            return true
        }
    }

    /// Whether a current relation does not know its foreign key, as one that
    /// an earlier version of the app wrote.
    public func hasSchemaRelationsWithoutKey(profileID: UUID) throws -> Bool {
        try read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM schema_relation INDEXED BY schema_relation_current
                    WHERE profileID = ? AND removedAt IS NULL AND keyID = '')
                """, arguments: [profileID]) ?? false
        }
    }

    /// The sources of every view for which they are known.
    public func schemaViewSources(profileID: UUID) throws -> [SchemaViewSources] {
        let decoder = JSONDecoder()
        return try read { db in
            try Row.fetchAll(
                db, sql: "SELECT database, name, sources FROM schema_view_sources WHERE profileID = ?", arguments: [profileID]
            ).compactMap { row in
                guard let names = try? decoder.decode([[String]].self, from: Data((row[2] as String).utf8)) else { return nil }
                return SchemaViewSources(
                    view: .init(database: SchemaNamespace.read(row[0]), name: row[1]),
                    sources: names.filter { $0.count == 2 }.map { .init(database: SchemaNamespace.read($0[0]), name: $0[1]) }
                )
            }
        }
    }

    /// Overwrites the counts of a change row once the pass that wrote it knows
    /// them; the row is inserted with zero counts because a pass learns what
    /// changed only as it goes. Those of routines are not its own.
    public func finishSchemaChange(
        id: Int64, added: Int, changed: Int, removed: Int, relationsAdded: Int, relationsRemoved: Int,
        finishedAt: Date? = nil
    ) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE schema_change
                SET added = ?, changed = ?, removed = ?, relationsAdded = ?, relationsRemoved = ?, finishedAt = ?
                WHERE id = ?
                """, arguments: [added, changed, removed, relationsAdded, relationsRemoved, finishedAt, id])
        }
    }

    /// Sets the counts of change `id` from the rows that carry it, as the
    /// change listing reads its entries: versions it introduced without an
    /// earlier one are added, with one changed, and versions it closed
    /// without a successor removed. For a change some of whose rows were
    /// deleted after it was written, by a scope narrowed while its pass ran.
    public func recountSchemaChange(id: Int64, profileID: UUID) throws {
        try write { db in
            try db.execute(sql: """
                UPDATE schema_change SET
                    added = (SELECT COUNT(*) FROM schema_object
                             WHERE profileID = ?1 AND changeID = ?2 AND previousID IS NULL),
                    changed = (SELECT COUNT(*) FROM schema_object
                               WHERE profileID = ?1 AND changeID = ?2 AND previousID IS NOT NULL),
                    removed = (SELECT COUNT(*) FROM schema_object
                               WHERE profileID = ?1 AND removedByChangeID = ?2 AND replaced = 0),
                    relationsAdded = (SELECT COUNT(*) FROM (
                        SELECT DISTINCT srcDatabase, srcName, \(Self.oneKeySQL) FROM schema_relation
                        WHERE profileID = ?1 AND changeID = ?2)),
                    relationsRemoved = (SELECT COUNT(*) FROM (
                        SELECT DISTINCT srcDatabase, srcName, \(Self.oneKeySQL) FROM schema_relation
                        WHERE profileID = ?1 AND removedByChangeID = ?2)),
                    rulesChanged = (SELECT COUNT(*) FROM schema_rules_change WHERE profileID = ?1 AND changeID = ?2 AND isCounted),
                    \(Self.routineCountsSQL)
                WHERE id = ?2 AND profileID = ?1
                """, arguments: [profileID, id])
        }
    }

    /// What tells the foreign keys of one table apart: a row is one column
    /// pair of a key. A row of an earlier version does not know its key.
    static let oneKeySQL = "CASE keyID WHEN '' THEN 'row:' || id ELSE keyID END"

    public func schemaGraphState(profileID: UUID) throws -> SchemaGraphStateRecord? {
        try read { try SchemaGraphStateRecord.fetchOne($0, key: profileID) }
    }

    /// Applies `mutate` to the profile's state, creating the state first when
    /// the profile has none. A mutation that changes `selectedSchemas` also
    /// drops the version token.
    ///
    /// With `scope`, the write is refused with `ScopeChanged`, writing nothing,
    /// once the stored scope is not the one the pass started with.
    public func updateSchemaGraphState(
        profileID: UUID, scope: PassScope? = nil, _ mutate: (inout SchemaGraphStateRecord) -> Void
    ) throws {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            try Self.upsertState(db, profileID: profileID, mutate)
        }
    }

    /// Stores the profile's scope, the schemas a harvest is limited to or
    /// nil for the driver's default, and with a selection shrinks the stored
    /// graph to it, all in one transaction. A pass that started between two
    /// separate writes would list the new scope while the rows outside it
    /// still stood, record them as removed, and leave a change row whose
    /// counts outlived the deleted rows.
    ///
    /// Shrinking deletes every version of every object, current or closed,
    /// outside the selected schemas, the relations whose source table is
    /// outside them, and the statistics and routines outside them. Nothing
    /// is closed instead, because the objects still exist in the database:
    /// the next listing does not contain them, and a closed row or a stale
    /// relation would be recorded there as a drop that never happened. A
    /// relation from a kept table into a removed schema stays: a listing reads
    /// the foreign keys of the tables in its scope wherever they point, so the
    /// next one returns it again, and deleting it would record it there as
    /// added. It then points at an object the store does not hold, as a key
    /// into a schema never selected does.
    ///
    /// The name vector of a deleted object goes too, unless another current
    /// object of the profile still carries the name. `lastChangedAt` becomes
    /// `now` and the revision moves, so a cache keyed on either rebuilds. A change of scope drops the
    /// version token in any case, because it describes the catalog of the
    /// old scope and would stop the next pass before it lists the new one.
    ///
    /// Schemas compare as stored, so an object with no namespace has the
    /// empty string as its schema and is kept only when the selection
    /// contains `""`.
    ///
    /// `place` is where the connection led when it was opened, as in
    /// `PassScope`: the kept days of the statistics are deleted there alone.
    public func saveSchemaScope(profileID: UUID, selectedSchemas: [String]?, now: Date, place: String? = nil) throws {
        let json = try selectedSchemas.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try write { db in
            try Self.recordScopeChange(profileID: profileID, to: json, db)
            try Self.upsertState(db, profileID: profileID) {
                let listed = RoutineListScope($0)
                $0.selectedSchemas = json
                if $0.routinesCheckedAt != nil, let selectedSchemas {
                    $0.routinesScope = String(decoding: try JSONEncoder().encode(selectedSchemas.filter(listed.has)), as: UTF8.self)
                }
            }
            guard let keep = selectedSchemas else { return }
            let outside = SchemaObjectRecord
                .filter(Column("profileID") == profileID)
                .filter(!keep.contains(Column("database")))
            let removedNames = try String.fetchSet(
                db, outside.filter(Column("removedAt") == nil).select(Column("name"))
            )
            _ = try outside.deleteAll(db)
            try Self.deleteOutdatedRules(profileID: profileID, db)
            _ = try SchemaRelationRecord
                .filter(Column("profileID") == profileID)
                .filter(!keep.contains(Column("srcDatabase")))
                .deleteAll(db)
            try db.execute(
                literal: "DELETE FROM schema_view_sources WHERE profileID = \(profileID) AND database NOT IN \(keep)"
            )
            try db.execute(
                literal: "DELETE FROM schema_rules_change WHERE profileID = \(profileID) AND database NOT IN \(keep)"
            )
            try db.execute(
                literal: "DELETE FROM schema_rules_version WHERE profileID = \(profileID) AND database NOT IN \(keep)"
            )
            _ = try SchemaStatsRecord
                .filter(Column("profileID") == profileID)
                .filter(!keep.contains(Column("database")))
                .deleteAll(db)
            try Self.deleteStatsSeries(profileID: profileID, place: place, outside: keep, db)
            // A trigger of the whole database is in every scope.
            try Self.deleteRoutines(profileID: profileID, where: "database NOT IN \(keep + [""])", db)
            // Read once rather than per removed name, since a shrink can drop
            // thousands of objects at a time.
            let currentNames = try String.fetchSet(db, sql: """
                SELECT name FROM schema_object WHERE profileID = ? AND removedAt IS NULL
                """, arguments: [profileID])
            let deleteEmbedding = try db.cachedStatement(
                sql: "DELETE FROM schema_object_embedding WHERE profileID = ? AND objectKey = ?"
            )
            for name in removedNames.subtracting(currentNames) {
                try deleteEmbedding.execute(arguments: [profileID.uuidString, "\(profileID.uuidString)#\(name)"])
            }
            let counts = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS objects, COUNT(definition) AS detailed
                FROM schema_object WHERE profileID = ? AND removedAt IS NULL
                """, arguments: [profileID])
            try Self.upsertState(db, profileID: profileID) {
                $0.objectCount = counts?["objects"] ?? 0
                $0.detailedCount = counts?["detailed"] ?? 0
                $0.lastChangedAt = now
                $0.versionToken = nil
                $0.revision += 1
            }
        }
    }
}

extension BerryStore {
    /// A name queued for embedding is retried this many times before the queue
    /// stops offering it, so a name the provider keeps rejecting cannot sit at
    /// the head of the queue on every pass.
    private static let schemaEmbeddingAttemptLimit = 5

    /// One page of the profile's current objects ordered by namespace, name and
    /// kind, with the number of objects that match.
    ///
    /// `names` narrows the result to objects whose name equals an entry, or
    /// whose namespace and name equal an entry split at its last `.`, so that
    /// `shop.orders` finds `orders` in `shop`. An entry that contains a dot is
    /// also compared whole, because a name such as `system.profile` can itself
    /// contain one. An empty array matches nothing.
    ///
    /// Each entry is first looked up exactly. Only an entry that matches no
    /// object that way is compared again ignoring case, so an exact name never
    /// also selects the objects that differ from it only in case. All of it
    /// runs in one read, so the count and the page describe the same rows.
    public func currentSchemaObjects(
        profileID: UUID, names: [String]?, offset: Int, limit: Int
    ) throws -> (rows: [SchemaObjectRecord], total: Int) {
        guard let names else {
            return try read { db in
                let total = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM schema_object WHERE profileID = ? AND removedAt IS NULL", arguments: [profileID]
                ) ?? 0
                let rows = try SchemaObjectRecord.fetchAll(db, sql: """
                    SELECT * FROM schema_object WHERE profileID = ? AND removedAt IS NULL
                    ORDER BY database, name, kind LIMIT ? OFFSET ?
                    """, arguments: [profileID, limit, offset])
                return (rows, total)
            }
        }
        guard !names.isEmpty else { return ([], 0) }
        return try read { db in
            var exact: [String] = []
            var missed: [String] = []
            for name in names {
                let probe = Self.objectNameFilter([name])
                let found = try Bool.fetchOne(
                    db.cachedStatement(sql: Self.namedObjectExistsSQL(probe.clause)),
                    arguments: StatementArguments([profileID] + probe.arguments)
                ) ?? false
                if found { exact.append(name) } else { missed.append(name) }
            }
            var clauses: [String] = []
            var arguments: [(any DatabaseValueConvertible)?] = [profileID]
            if !exact.isEmpty {
                let filter = Self.objectNameFilter(exact)
                clauses.append(filter.clause)
                arguments += filter.arguments
            }
            if !missed.isEmpty {
                let folded = try Self.caseInsensitiveMatches(of: missed, profileID: profileID, db)
                for name in folded.names {
                    clauses.append("name = ?")
                    arguments.append(name)
                }
                for (database, name) in folded.pairs {
                    clauses.append("(database = ? AND name = ?)")
                    arguments += [database, name]
                }
            }
            guard !clauses.isEmpty else { return ([], 0) }
            let clause = clauses.joined(separator: " OR ")
            let total = try Int.fetchOne(db, sql: Self.namedObjectsCountSQL(clause), arguments: StatementArguments(arguments)) ?? 0
            let rows = try SchemaObjectRecord.fetchAll(
                db, sql: Self.namedObjectsPageSQL(clause), arguments: StatementArguments(arguments + [limit, offset])
            )
            return (rows, total)
        }
    }

    /// Every current object with its definition, ordered by namespace, name
    /// and kind: a whole graph's worth of rows, without the count a page needs.
    public func currentSchemaObjects(profileID: UUID) throws -> [SchemaObjectRecord] {
        try read { db in
            try SchemaObjectRecord.fetchAll(db, sql: """
                SELECT * FROM schema_object WHERE profileID = ? AND removedAt IS NULL ORDER BY database, name, kind
                """, arguments: [profileID])
        }
    }

    /// The stored names that equal `entries` once both are folded as a name
    /// search folds them (`SchemaSearchText.fold`), under the same two rules
    /// as an exact lookup: `names` match an entry whole in any namespace,
    /// `pairs` match its namespace and name split at the last `.`. Returned
    /// as exact values, so the page that follows is again a set of point
    /// lookups.
    ///
    /// Each entry seeks its folded name on the folded-name index, which the
    /// harvest keeps for every current row, so a name that matches nothing,
    /// the common case when an agent guesses one, reads no other row. SQLite's
    /// `NOCASE` would fold only the 26 ASCII letters
    /// (https://www.sqlite.org/datatype3.html#collating_sequences).
    private static func caseInsensitiveMatches(
        of entries: [String], profileID: UUID, _ db: Database
    ) throws -> (names: [String], pairs: [(String, String)]) {
        let lookup = try db.cachedStatement(sql: foldedNameLookupSQL)
        var names = Set<String>()
        var pairs: [String: (String, String)] = [:]
        for entry in entries {
            for row in try Row.fetchAll(lookup, arguments: [profileID, SchemaSearchText.fold(entry)]) {
                names.insert(row["name"])
            }
            guard let dot = entry.lastIndex(of: ".") else { continue }
            let database = SchemaSearchText.fold(String(entry[..<dot]))
            let name = SchemaSearchText.fold(String(entry[entry.index(after: dot)...]))
            for row in try Row.fetchAll(lookup, arguments: [profileID, name]) {
                let stored: (database: String, name: String) = (row["database"], row["name"])
                if SchemaSearchText.fold(stored.database) == database {
                    pairs[schemaKey(stored.database, stored.name)] = stored
                }
            }
        }
        return (names.sorted(), pairs.keys.sorted().compactMap { pairs[$0] })
    }

    static let foldedNameLookupSQL = """
        SELECT database, name FROM schema_object INDEXED BY schema_object_folded_name
        WHERE profileID = ? AND removedAt IS NULL AND searchName = ?
        """

    /// The namespace, name and kind of every current object, ordered by them,
    /// read from the current-row index alone without touching a definition.
    public func currentSchemaObjectNames(profileID: UUID) throws -> [(database: String?, name: String, kind: String)] {
        try read { db in
            var result: [(database: String?, name: String, kind: String)] = []
            let rows = try Row.fetchCursor(db, sql: Self.currentObjectNamesSQL, arguments: [profileID])
            while let row = try rows.next() {
                result.append((SchemaNamespace.read(row["database"]), row["name"], row["kind"]))
            }
            return result
        }
    }

    // The statements of a lookup by name are internal so a test can read the
    // query plan of exactly what the API runs. Each names the current-row
    // index: with the `removedAt IS NULL` term, SQLite 3.51.0 plans the count
    // over the history index and then reads every current row's table row to
    // compare its name, while the current-row index holds the namespace and
    // name and answers from the index alone. On 20,000 current rows with
    // 1.9 KB definitions in a file database, counting one name took 12 to
    // 13 ms that way and 0.95 ms with the index named.

    /// The condition that selects `names`, and the arguments it binds.
    static func objectNameFilter(_ names: [String]) -> (clause: String, arguments: [(any DatabaseValueConvertible)?]) {
        var clauses: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        for name in names {
            clauses.append("name = ?")
            arguments.append(name)
            if let dot = name.lastIndex(of: ".") {
                clauses.append("(database = ? AND name = ?)")
                arguments.append(String(name[..<dot]))
                arguments.append(String(name[name.index(after: dot)...]))
            }
        }
        return (clauses.joined(separator: " OR "), arguments)
    }

    static func namedObjectExistsSQL(_ clause: String) -> String {
        """
        SELECT EXISTS (SELECT 1 FROM schema_object INDEXED BY schema_object_current
                       WHERE profileID = ? AND removedAt IS NULL AND (\(clause)))
        """
    }

    static let currentObjectNamesSQL = """
        SELECT database, name, kind FROM schema_object INDEXED BY schema_object_current
        WHERE profileID = ? AND removedAt IS NULL ORDER BY database, name, kind
        """

    static func namedObjectsCountSQL(_ clause: String) -> String {
        "SELECT COUNT(*) FROM schema_object INDEXED BY schema_object_current WHERE profileID = ? AND removedAt IS NULL AND (\(clause))"
    }

    static func namedObjectsPageSQL(_ clause: String) -> String {
        """
        SELECT * FROM schema_object INDEXED BY schema_object_current
        WHERE profileID = ? AND removedAt IS NULL AND (\(clause))
        ORDER BY database, name, kind LIMIT ? OFFSET ?
        """
    }

    /// Whether the folded name, column names or index names of any current
    /// object of the profile contain `needle`, folded alike. A search asks
    /// this first, so a needle that nothing holds costs one pass over each
    /// search index.
    public func schemaSearchTextContains(profileID: UUID, needle: String) throws -> Bool {
        try read { db in
            try Bool.fetchOne(
                db.cachedStatement(sql: Self.searchTextContainsSQL), arguments: [profileID, SchemaSearchText.fold(needle)]
            ) ?? false
        }
    }

    /// The current tables and views whose whole name contains `needle`, at
    /// most `limit`: tables first, then views, each ordered by namespace, name
    /// and kind. Both are compared case-folded, the name as it is kept in the
    /// `searchName` column.
    public func searchSchemaObjectNames(
        profileID: UUID, needle: String, limit: Int
    ) throws -> [(database: String?, name: String, kind: String)] {
        try read { db in
            var result: [(database: String?, name: String, kind: String)] = []
            let rows = try Row.fetchCursor(
                db.cachedStatement(sql: Self.searchNamesSQL), arguments: [profileID, SchemaSearchText.fold(needle), limit]
            )
            while let row = try rows.next() {
                result.append((SchemaNamespace.read(row[0]), row[1], row[2]))
            }
            return result
        }
    }

    /// The current objects that have a column, or an index, whose name
    /// contains `needle`, ordered by namespace, name and kind, at most `limit`
    /// of them, starting after the object `after` names. Only keys are read,
    /// from the search index alone; a caller reads the definitions of the
    /// ones it keeps by id. Both sides are compared case-folded.
    public func searchSchemaObjectKeys(
        profileID: UUID, needle: String, in field: SchemaSearchField,
        after: (database: String?, name: String, kind: String)? = nil, limit: Int
    ) throws -> [SchemaSearchKey] {
        var arguments: [(any DatabaseValueConvertible)?] = [profileID, SchemaSearchText.fold(needle)]
        if let after { arguments += [SchemaNamespace.stored(after.database), after.name, after.kind] }
        arguments.append(limit)
        return try read { db in
            var keys: [SchemaSearchKey] = []
            let rows = try Row.fetchCursor(
                db.cachedStatement(sql: Self.searchKeysSQL(field, after: after != nil)), arguments: StatementArguments(arguments)
            )
            while let row = try rows.next() {
                keys.append(SchemaSearchKey(id: row[0], database: SchemaNamespace.read(row[1]), name: row[2], kind: row[3]))
            }
            return keys
        }
    }

    // The search statements read the search indexes: the folded names of the
    // current rows in one, their column and index names in the other, both
    // ahead of the definition the table row holds. `instr(X, Y)` finds the
    // first occurrence of Y in X and gives no character in Y a special
    // meaning (https://www.sqlite.org/lang_corefunc.html#instr), so the needle
    // needs no escaping.

    static let searchTextContainsSQL = """
        SELECT EXISTS (SELECT 1 FROM schema_object INDEXED BY schema_object_folded_name
                       WHERE profileID = ?1 AND removedAt IS NULL AND instr(searchName, ?2) > 0)
            OR EXISTS (SELECT 1 FROM schema_object INDEXED BY schema_object_search
                       WHERE profileID = ?1 AND removedAt IS NULL AND (instr(columnText, ?2) > 0 OR instr(indexText, ?2) > 0))
        """

    /// Ordering by whether the object is a view sorts the matches only. With
    /// the limit, SQLite keeps at most `limit` of them while it sorts: EXPLAIN
    /// on SQLite 3.51.0 shows each new match compared with the sorter's last
    /// row once the sorter holds `limit` rows, and that row deleted when the
    /// match sorts before it (`IfNotZero`, `Last`, `IdxLE`, `Delete`).
    static let searchNamesSQL = """
        SELECT database, name, kind FROM schema_object INDEXED BY schema_object_folded_name
        WHERE profileID = ? AND removedAt IS NULL AND instr(searchName, ?) > 0
        ORDER BY kind = 'view', database, name, kind LIMIT ?
        """

    /// Walks the search index in its own order, so a batch stops after
    /// `limit` matches instead of sorting every match first, and the keyset
    /// term starts the walk where the previous batch ended.
    static func searchKeysSQL(_ field: SchemaSearchField, after: Bool) -> String {
        let text = field == .columns ? "columnText" : "indexText"
        let keyset = after ? "AND (database, name, kind) > (?3, ?4, ?5)" : ""
        return """
            SELECT id, database, name, kind FROM schema_object INDEXED BY schema_object_search
            WHERE profileID = ?1 AND removedAt IS NULL AND instr(\(text), ?2) > 0 \(keyset)
            ORDER BY database, name, kind LIMIT ?\(after ? 6 : 3)
            """
    }

    /// The current relations whose source is one of `sources`, ordered by
    /// source and target: point lookups on the current-relation index, one
    /// per source, in one statement.
    public func currentSchemaRelations(
        profileID: UUID, sources: [(database: String?, name: String)]
    ) throws -> [SchemaRelationRecord] {
        guard !sources.isEmpty else { return [] }
        var arguments: [(any DatabaseValueConvertible)?] = [profileID]
        for source in sources { arguments += [SchemaNamespace.stored(source.database), source.name] }
        return try read { db in
            try SchemaRelationRecord.fetchAll(
                db, sql: Self.relationsFromSourcesSQL(count: sources.count), arguments: StatementArguments(arguments)
            )
        }
    }

    /// A row-value `IN` over a `VALUES` list: SQLite 3.51.0 plans it as one
    /// search of the current-relation index on profile, source namespace and
    /// source name per listed pair, where an `OR` of the same pairs scans every
    /// current relation of the profile (both checked with `EXPLAIN QUERY PLAN`).
    static func relationsFromSourcesSQL(count: Int) -> String {
        return """
            SELECT * FROM schema_relation INDEXED BY schema_relation_current
            WHERE profileID = ? AND removedAt IS NULL AND (srcDatabase, srcName) IN (VALUES \(pairs(count)))
            ORDER BY srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn
            """
    }

    /// The column pairs of every current relation, ordered by source and target, read
    /// as plain values from the current-relation index, which holds every
    /// column the statement names. Decoding the whole records instead put
    /// each date through Codable: for 20,000 relations that took 77 to 112 ms
    /// in a release build, against 6 to 16 ms for the plain values.
    public func currentSchemaKeyPairs(profileID: UUID) throws -> [SchemaKeyPair] {
        try read { db in
            var pairs: [SchemaKeyPair] = []
            let rows = try Row.fetchCursor(db.cachedStatement(sql: Self.currentKeyPairsSQL), arguments: [profileID])
            while let row = try rows.next() {
                pairs.append(SchemaKeyPair(
                    ends: SchemaRelationEnds(
                        srcDatabase: SchemaNamespace.read(row[0]), srcName: row[1], srcColumn: row[2],
                        dstDatabase: SchemaNamespace.read(row[3]), dstName: row[4], dstColumn: row[5]
                    ),
                    keyID: row[6], position: row[7]
                ))
            }
            return pairs
        }
    }

    static let currentKeyPairsSQL = """
        SELECT srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn, keyID, position
        FROM schema_relation INDEXED BY schema_relation_current
        WHERE profileID = ? AND removedAt IS NULL
        ORDER BY srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn
        """

    public func currentSchemaRelations(profileID: UUID) throws -> [SchemaRelationRecord] {
        try read { db in
            try SchemaRelationRecord.fetchAll(db, sql: """
                SELECT * FROM schema_relation WHERE profileID = ? AND removedAt IS NULL
                ORDER BY srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn
                """, arguments: [profileID])
        }
    }

    /// Through the current-row index, whose second column is the schema,
    /// SQLite reads current rows only and in group order, with no temporary
    /// B-tree. SQLite 3.51.0 picks that index with or without it named
    /// (checked with `EXPLAIN QUERY PLAN` on both forms against these
    /// indexes); it is named so the plan stays there whatever indexes are
    /// added to the table later.
    static let schemaCountsSQL = """
        SELECT database, COUNT(*) AS count FROM schema_object INDEXED BY schema_object_current
        WHERE profileID = ? AND removedAt IS NULL GROUP BY database ORDER BY database
        """

    /// How many current tables and views each schema holds, ordered by schema;
    /// objects without a namespace come first, as a nil schema.
    public func schemaObjectCountsBySchema(profileID: UUID) throws -> [(database: String?, count: Int)] {
        try read { db in
            try Row.fetchAll(db, sql: Self.schemaCountsSQL, arguments: [profileID]).map {
                (database: SchemaNamespace.read($0["database"]), count: $0["count"])
            }
        }
    }

    /// The versions that were current at `asOf`: seen at or before it and not
    /// removed until after it. A version removed exactly at `asOf` is already
    /// gone, because the version that replaced it starts at that same instant.
    public func schemaObjects(profileID: UUID, asOf: Date) throws -> [SchemaObjectRecord] {
        try read { db in
            try SchemaObjectRecord.fetchAll(db, sql: """
                SELECT * FROM schema_object
                WHERE profileID = ? AND firstSeen <= ? AND (removedAt IS NULL OR removedAt > ?)
                ORDER BY database, name, kind
                """, arguments: [profileID, asOf, asOf])
        }
    }

    public func schemaRelations(profileID: UUID, asOf: Date) throws -> [SchemaRelationRecord] {
        try read { db in
            try SchemaRelationRecord.fetchAll(db, sql: """
                SELECT * FROM schema_relation
                WHERE profileID = ? AND firstSeen <= ? AND (removedAt IS NULL OR removedAt > ?)
                ORDER BY srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn
                """, arguments: [profileID, asOf, asOf])
        }
    }

    /// Change rows in the order they were written. `afterID` keeps only later
    /// rows, so a caller can resume from the last row it saw; `since` keeps
    /// rows written at or after that instant, and `through` rows written at or
    /// before it.
    public func schemaChanges(
        profileID: UUID, afterID: Int64?, since: Date?, through: Date? = nil, limit: Int
    ) throws -> [SchemaChangeRecord] {
        try read { db in
            var request = SchemaChangeRecord.filter(Column("profileID") == profileID)
            if let afterID { request = request.filter(Column("id") > afterID) }
            if let since { request = request.filter(Column("at") >= since) }
            if let through { request = request.filter(Column("at") <= through) }
            return try request.order(Column("id")).limit(limit).fetchAll(db)
        }
    }

    /// Every change row of the profile, newest first.
    public func schemaChangeMarks(profileID: UUID) throws -> [SchemaChangeRecord] {
        try read { db in
            try SchemaChangeRecord.fetchAll(db, sql: """
                SELECT * FROM schema_change WHERE profileID = ? ORDER BY at DESC, id DESC
                """, arguments: [profileID])
        }
    }

    /// The changes that touched one object, newest first, with the counts of
    /// that object alone: its own version, the foreign keys it holds and its
    /// rules.
    public func schemaChangeMarks(profileID: UUID, of object: SchemaObjectKey) throws -> [SchemaChangeRecord] {
        try read { db in
            try SchemaChangeRecord.fetchAll(
                db, sql: Self.changeMarksOfOneSQL,
                arguments: [profileID, SchemaNamespace.stored(object.database), object.name, object.kind]
            )
        }
    }

    /// Six seeks per change in the indexes that list its entries, and the
    /// same again for one that is listed: SQLite counts once for the condition
    /// and once for the result. The cost grows with the number of changes and
    /// not with what they hold.
    static let changeMarksOfOneSQL: String = {
        let object = "AND database = ?2 AND name = ?3 AND kind = ?4"
        let introduced = "schema_object INDEXED BY schema_object_change WHERE profileID = ?1 AND changeID = c.id \(object)"
        let source = "AND srcDatabase = ?2 AND srcName = ?3 AND ?4 = 'table'"
        return """
            SELECT * FROM (
                SELECT c.id, c.profileID, c.at, c.previousCheckAt, c.finishedAt, c.place, c.isAfterMove,
                    (SELECT COUNT(*) FROM \(introduced) AND previousID IS NULL) AS added,
                    (SELECT COUNT(*) FROM \(introduced) AND previousID IS NOT NULL) AS changed,
                    (SELECT COUNT(*) FROM schema_object INDEXED BY schema_object_dropped_change
                     WHERE profileID = ?1 AND removedByChangeID = c.id AND replaced = 0 \(object)) AS removed,
                    (SELECT COUNT(DISTINCT \(oneKeySQL)) FROM schema_relation INDEXED BY schema_relation_change
                     WHERE profileID = ?1 AND changeID = c.id \(source)) AS relationsAdded,
                    (SELECT COUNT(DISTINCT \(oneKeySQL)) FROM schema_relation INDEXED BY schema_relation_removed_change
                     WHERE profileID = ?1 AND removedByChangeID = c.id \(source)) AS relationsRemoved,
                    (SELECT COUNT(*) FROM schema_rules_change INDEXED BY schema_rules_change_object
                     WHERE profileID = ?1 AND changeID = c.id \(object) AND isCounted) AS rulesChanged,
                    0 AS routinesAdded, 0 AS routinesChanged, 0 AS routinesRemoved, NULL AS routineListGaps
                FROM schema_change c INDEXED BY schema_change_profile WHERE c.profileID = ?1
            )
            WHERE added + changed + removed + relationsAdded + relationsRemoved + rulesChanged > 0
            ORDER BY at DESC, id DESC
            """
    }()

    static let recordedObjectsSQL = """
        SELECT DISTINCT database, name, kind FROM schema_object INDEXED BY schema_object_change
        WHERE profileID = ? ORDER BY name, database, kind
        """

    /// Every table and view that the kept history names, also those that were
    /// removed, by name. Read from an index: the rows hold the definitions.
    public func recordedSchemaObjects(profileID: UUID) throws -> [SchemaObjectKey] {
        try read { db in
            try Row.fetchAll(db, sql: Self.recordedObjectsSQL, arguments: [profileID]).map {
                SchemaObjectKey(database: SchemaNamespace.read($0[0]), name: $0[1], kind: $0[2])
            }
        }
    }

    /// One page of a change's object entries, at most `limit`, starting at
    /// the entry `from` names, or at the change's start after skipping
    /// `skipping` entries when it is nil. The entries are the versions the
    /// change introduced merged with the ones it closed without a successor,
    /// in the order `SchemaObjectChangePosition` describes. Each half is read
    /// from its own index in that order, the closed half from one that holds
    /// only versions closed without a successor, so every row either half
    /// reads is an entry, and SQLite merges the halves and stops at the
    /// limit: a page reads what it returns however large the change is.
    /// Skipping is a walk over the skipped entries, for a cursor whose entry
    /// retention deleted. With `object`, the entries are those of that object
    /// alone, and so is what `skipping` counts.
    public func schemaObjectChangeEntries(
        profileID: UUID, changeID: Int64, of object: SchemaObjectKey? = nil, from: SchemaObjectChangePosition?, skipping: Int = 0, limit: Int
    ) throws -> [SchemaObjectChangeEntry] {
        var arguments: [(any DatabaseValueConvertible)?] = [profileID, changeID]
        if let from { arguments += [SchemaNamespace.stored(from.database), from.name, from.kind, from.id] }
        arguments += [limit, skipping]
        if let object { arguments += [SchemaNamespace.stored(object.database), object.name, object.kind] }
        return try read { db in
            try Row.fetchAll(
                db.cachedStatement(sql: Self.objectChangeEntriesSQL(from: from.map(\.introduced), ofOne: object != nil)),
                arguments: StatementArguments(arguments)
            ).map {
                SchemaObjectChangeEntry(
                    position: SchemaObjectChangePosition(
                        database: SchemaNamespace.read($0[2]), name: $0[3], kind: $0[4], id: $0[0], introduced: $0[5]
                    ),
                    previousID: $0[1]
                )
            }
        }
    }

    /// One page of a change's relation entries, at most `limit`, from the
    /// entry `from` names or after skipping `skipping` entries: the relations
    /// it added merged with the ones it closed, in the order
    /// `SchemaRelationChangePosition` describes, read like
    /// `schemaObjectChangeEntries`. The relations of an `object` are those it
    /// is the source of.
    public func schemaRelationChangeEntries(
        profileID: UUID, changeID: Int64, of object: SchemaObjectKey? = nil, from: SchemaRelationChangePosition?, skipping: Int = 0, limit: Int
    ) throws -> [SchemaRelationChangePosition] {
        var arguments: [(any DatabaseValueConvertible)?] = [profileID, changeID]
        if let from {
            let ends = from.ends
            arguments += [
                SchemaNamespace.stored(ends.srcDatabase), ends.srcName, ends.srcColumn,
                SchemaNamespace.stored(ends.dstDatabase), ends.dstName, ends.dstColumn, from.id,
            ]
        }
        arguments += [limit, skipping]
        if let object { arguments += [SchemaNamespace.stored(object.database), object.name] }
        return try read { db in
            try Row.fetchAll(
                db.cachedStatement(sql: Self.relationChangeEntriesSQL(from: from.map(\.introduced), ofOne: object != nil)),
                arguments: StatementArguments(arguments)
            ).map(Self.relationChangePosition)
        }
    }

    /// The position of the entry of change `changeID` for object version
    /// `id` on the side `introduced` names, or nil when the change has no
    /// such entry, as when retention deleted the version.
    public func schemaObjectChangePosition(
        profileID: UUID, changeID: Int64, id: Int64, introduced: Bool
    ) throws -> SchemaObjectChangePosition? {
        let side = introduced ? "changeID = ?" : "removedByChangeID = ? AND replaced = 0"
        return try read { db in
            try Row.fetchOne(db, sql: """
                SELECT database, name, kind FROM schema_object WHERE id = ? AND profileID = ? AND \(side)
                """, arguments: [id, profileID, changeID]).map {
                SchemaObjectChangePosition(
                    database: SchemaNamespace.read($0[0]), name: $0[1], kind: $0[2], id: id, introduced: introduced
                )
            }
        }
    }

    /// The position of the entry of change `changeID` for relation row `id`
    /// on the side `introduced` names, or nil when the change has no such
    /// entry.
    public func schemaRelationChangePosition(
        profileID: UUID, changeID: Int64, id: Int64, introduced: Bool
    ) throws -> SchemaRelationChangePosition? {
        let side = introduced ? "changeID = ?" : "removedByChangeID = ?"
        return try read { db in
            try Row.fetchOne(db, sql: """
                SELECT id, srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn, \(introduced ? 1 : 0)
                FROM schema_relation WHERE id = ? AND profileID = ? AND \(side)
                """, arguments: [id, profileID, changeID]).map(Self.relationChangePosition)
        }
    }

    private static func relationChangePosition(_ row: Row) -> SchemaRelationChangePosition {
        SchemaRelationChangePosition(
            ends: SchemaRelationEnds(
                srcDatabase: SchemaNamespace.read(row[1]), srcName: row[2], srcColumn: row[3],
                dstDatabase: SchemaNamespace.read(row[4]), dstName: row[5], dstColumn: row[6]
            ),
            id: row[0], introduced: row[7]
        )
    }

    // The statements behind the change listing are internal so a test can
    // read the query plan of exactly what the API runs. `from` is nil for the
    // start of a change, else whether the entry a page starts at is an
    // introduced one. An introduced entry precedes a closed one of the same
    // row, so from an introduced entry both halves start at that row, and
    // from a closed one the introduced half starts past it; a row a change
    // both added and closed is then listed once on each side, whatever the
    // page size.
    //
    // For one object, the `+` keeps the keyset out of the index. Without it,
    // SQLite 3.43 (macOS 15) seeks by the keyset instead of by the object and
    // reads on through the entries of every later object.

    static func objectChangeEntriesSQL(from introduced: Bool?, ofOne: Bool = false) -> String {
        let keyset = changeKeyset(key: "(\(ofOne ? "+" : "")database, name, kind, id)", values: "(?3, ?4, ?5, ?6)", from: introduced)
        let next = introduced == nil ? 3 : 7
        let one = ofOne ? "AND database = ?\(next + 2) AND name = ?\(next + 3) AND kind = ?\(next + 4)" : ""
        return """
            SELECT id, previousID, database, name, kind, 1 AS introduced
            FROM schema_object INDEXED BY schema_object_change
            WHERE profileID = ?1 AND changeID = ?2 \(one) \(keyset.introduced)
            UNION ALL
            SELECT id, previousID, database, name, kind, 0 AS introduced
            FROM schema_object INDEXED BY schema_object_dropped_change
            WHERE profileID = ?1 AND removedByChangeID = ?2 AND replaced = 0 \(one) \(keyset.closed)
            ORDER BY database, name, kind, id, introduced DESC
            LIMIT ?\(next) OFFSET ?\(next + 1)
            """
    }

    static func relationChangeEntriesSQL(from introduced: Bool?, ofOne: Bool = false) -> String {
        let key = "(\(ofOne ? "+" : "")srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn, id)"
        let keyset = changeKeyset(key: key, values: "(?3, ?4, ?5, ?6, ?7, ?8, ?9)", from: introduced)
        let next = introduced == nil ? 3 : 10
        let one = ofOne ? "AND srcDatabase = ?\(next + 2) AND srcName = ?\(next + 3)" : ""
        let columns = "id, srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn"
        return """
            SELECT \(columns), 1 AS introduced
            FROM schema_relation INDEXED BY schema_relation_change
            WHERE profileID = ?1 AND changeID = ?2 \(one) \(keyset.introduced)
            UNION ALL
            SELECT \(columns), 0 AS introduced
            FROM schema_relation INDEXED BY schema_relation_removed_change
            WHERE profileID = ?1 AND removedByChangeID = ?2 \(one) \(keyset.closed)
            ORDER BY srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn, id, introduced DESC
            LIMIT ?\(next) OFFSET ?\(next + 1)
            """
    }

    private static func changeKeyset(key: String, values: String, from introduced: Bool?) -> (introduced: String, closed: String) {
        guard let introduced else { return ("", "") }
        return ("AND \(key) \(introduced ? ">=" : ">") \(values)", "AND \(key) >= \(values)")
    }

    /// The definitions of the versions with these ids, by id. A version
    /// still pending has none, and an id whose row retention deleted is
    /// missing. Only the id and the definition are read: a change page diffs
    /// up to 400 versions, and decoding each as a whole record took a sixth
    /// of such a page in a release build.
    public func schemaObjectDefinitions(ids: [Int64]) throws -> [Int64: String] {
        guard !ids.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        return try read { db in
            var definitions: [Int64: String] = [:]
            let rows = try Row.fetchCursor(
                db, sql: "SELECT id, definition FROM schema_object WHERE id IN (\(placeholders)) AND definition IS NOT NULL",
                arguments: StatementArguments(ids)
            )
            while let row = try rows.next() {
                if let definition = StoredDefinition.fromDatabaseValue(row[1]) { definitions[row[0]] = definition.text }
            }
            return definitions
        }
    }

    /// The definitions of those of `objects` that are there now and were read,
    /// in no particular order. Only the key and the definition are read.
    public func currentSchemaDefinitions(
        profileID: UUID, of objects: [(database: String?, name: String)]
    ) throws -> [(database: String?, name: String, definition: String)] {
        try read { db in
            var definitions: [(database: String?, name: String, definition: String)] = []
            for start in stride(from: 0, to: objects.count, by: Self.statsLookupsPerStatement) {
                let chunk = objects[start..<min(start + Self.statsLookupsPerStatement, objects.count)]
                var arguments: [(any DatabaseValueConvertible)?] = [profileID]
                for object in chunk { arguments += [SchemaNamespace.stored(object.database), object.name] }
                let rows = try Row.fetchCursor(db, sql: """
                    SELECT database, name, definition FROM schema_object INDEXED BY schema_object_current
                    WHERE profileID = ? AND removedAt IS NULL AND (database, name) IN (VALUES \(Self.pairs(chunk.count)))
                    """, arguments: StatementArguments(arguments))
                while let row = try rows.next() {
                    guard let definition = StoredDefinition.fromDatabaseValue(row[2]) else { continue }
                    definitions.append((SchemaNamespace.read(row[0]), row[1], definition.text))
                }
            }
            return definitions
        }
    }

    public func schemaStats(profileID: UUID) throws -> [SchemaStatsRecord] {
        try read { db in
            try SchemaStatsRecord.fetchAll(db, sql: """
                SELECT * FROM schema_stats WHERE profileID = ? ORDER BY database, name
                """, arguments: [profileID])
        }
    }

    /// When the stored statistics were read, or nil without any. All rows are of
    /// one reading.
    public func schemaStatsReadAt(profileID: UUID) throws -> Date? {
        try read { db in
            try Date.fetchOne(db, sql: "SELECT updatedAt FROM schema_stats WHERE profileID = ? LIMIT 1", arguments: [profileID])
        }
    }

    /// The statistics of those of `objects` that have a row, as plain values,
    /// in no particular order. Each object is a lookup by the table's primary
    /// key, at most 500 to a statement, so a caller that keeps a few hundred
    /// tables of a large schema reads their rows alone. A whole profile's
    /// rows decoded as records, with a date each, took 77 to 112 ms in a
    /// release build at 20,000 rows.
    public func schemaStatsValues(profileID: UUID, objects: [(database: String?, name: String)]) throws -> [SchemaStatsValues] {
        guard !objects.isEmpty else { return [] }
        return try read { db in
            var values: [SchemaStatsValues] = []
            for start in stride(from: 0, to: objects.count, by: Self.statsLookupsPerStatement) {
                let chunk = objects[start..<min(start + Self.statsLookupsPerStatement, objects.count)]
                var arguments: [(any DatabaseValueConvertible)?] = [profileID]
                for object in chunk { arguments += [SchemaNamespace.stored(object.database), object.name] }
                let rows = try Row.fetchCursor(
                    db, sql: Self.statsValuesSQL(count: chunk.count), arguments: StatementArguments(arguments)
                )
                while let row = try rows.next() {
                    values.append(SchemaStatsValues(
                        database: SchemaNamespace.read(row[0]), name: row[1], rows: row[2], sizeBytes: row[3],
                        seqScan: row[4], idxScan: row[5], indexStats: row[6], sizeReadAt: row[7]
                    ))
                }
            }
            return values
        }
    }

    /// The rows of a `VALUES` list of `count` namespaces and names.
    static func pairs(_ count: Int) -> String { Array(repeating: "(?, ?)", count: count).joined(separator: ", ") }

    /// Two bound values each, well under SQLite's default limit of 32,766
    /// variables per statement (https://www.sqlite.org/limits.html#max_variable_number).
    static let statsLookupsPerStatement = 500

    /// A row-value `IN` over a `VALUES` list, which SQLite plans as one search
    /// of the primary key per listed pair, as `relationsFromSourcesSQL` is.
    ///
    /// A text that is no JSON is an error for `json_extract`
    /// (https://www.sqlite.org/json1.html#jex), and would cost all the rows.
    static func statsValuesSQL(count: Int) -> String {
        return """
            SELECT database, name, rows, sizeBytes, seqScan, idxScan, indexStats,
                CASE WHEN json_valid(healthJSON) THEN CAST(json_extract(healthJSON, '$.sizeReadAt') AS INTEGER) END
            FROM schema_stats
            WHERE profileID = ? AND (database, name) IN (VALUES \(pairs(count)))
            """
    }

    /// The statistics of one object, read by the table's primary key.
    public func schemaStats(profileID: UUID, database: String?, name: String) throws -> SchemaStatsRecord? {
        try read { db in
            try SchemaStatsRecord.fetchOne(db, sql: """
                SELECT * FROM schema_stats WHERE profileID = ? AND database = ? AND name = ?
                """, arguments: [profileID, SchemaNamespace.stored(database), name])
        }
    }

    /// Replaces the profile's statistics with `rows`, which must carry the same
    /// profile ID, in one transaction. A pass that no longer reports an object
    /// therefore drops its row instead of leaving stale counters behind.
    ///
    /// For a saved connection it also keeps `rows` as the reading of the day.
    /// - Parameters:
    ///   - place: the `ConnectionProfile.placeFingerprint(database:)` of the
    ///     connection as it was opened. The saved one can have been edited
    ///     since, and would put the numbers of one server among those of
    ///     another. Without a place nothing is kept, and
    ///     `lastStatistics(profileID:place:object:)` does not give the rows.
    ///   - countedAt: the time of the server's clock when it gave the counters
    ///     of the indexes. Nil when it did not say since when it counts. The
    ///     watched indexes are then left as they are, and also when the time
    ///     is more than an hour from that of `rows`: a clock that was behind
    ///     for one reading would let a period begin before the index was
    ///     watched.
    ///   - gaps: what `statisticsGaps(profileID:)` gives from now on. A
    ///     reading that missed nothing says so with `[]`.
    ///   - keepsSizes: whether the server refused the sizes and numbers of
    ///     rows. Those of the last day that has them then stay, with their time
    ///     in `SchemaTableHealth.sizeReadAt`. The day of `rows` does not get
    ///     them.
    ///   - isPartial: whether there are tables that the reading left out. The
    ///     indexes of a table that is not in `rows` then stay watched, as the
    ///     reading before left them.
    public func replaceSchemaStats(
        profileID: UUID, place: String?, rows: [SchemaStatsRecord], countedAt: Date? = nil, gaps: String? = nil,
        keepsSizes: Bool = false, isPartial: Bool = false
    ) throws {
        // The store has one writer at a time, so what others would wait for is
        // done before the transaction, and in one of its own where it can be.
        let watched: IndexReading?
        if place != nil, let countedAt, let readAt = rows.first?.updatedAt, abs(countedAt.timeIntervalSince(readAt)) <= 3_600 {
            watched = try IndexReading(of: rows, countedAt: countedAt)
        } else {
            watched = nil
        }
        let isFirstOfDay = try write { db -> Bool in
            let last = try keepsSizes ? Self.withEarlierSizes(rows, profileID: profileID, place: place, db) : rows
            try db.execute(sql: "DELETE FROM schema_stats WHERE profileID = ?", arguments: [profileID])
            for row in last { try row.insert(db) }
            // Without a stored schema there is no row, and none is made: it
            // was deleted while the reading ran.
            try db.execute(
                sql: "UPDATE schema_graph_state SET statsGapsJSON = ?, statsPlace = ? WHERE profileID = ?", arguments: [gaps, place, profileID]
            )
            guard let place else { return false }
            if let time = rows.first?.updatedAt { try Self.forgetStatisticsFailure(profileID: profileID, place: place, upTo: time, db) }
            return try Self.keepStatsOfDay(profileID: profileID, place: place, rows: rows, watched: watched, isPartial: isPartial, db)
        }
        // The numbers are stored by now. Old days that stay go with the next
        // day.
        if isFirstOfDay, let time = rows.first?.updatedAt {
            try? write { try Self.thinOutDays(profileID: profileID, at: time, $0) }
        }
    }

    /// The last statistics reading, when it was of `place`: its rows, or the
    /// one of `object`, and what `statisticsGaps(profileID:)` gives. The
    /// statistics are kept once for a connection, which can have been edited to
    /// lead elsewhere since. No rows and nil when they are of another place,
    /// and when nobody said of which: a version that does not keep the place
    /// leaves that of an earlier reading beside its own rows, which have no
    /// `SchemaStatsRecord.health`.
    ///
    /// - Parameter place: the `ConnectionProfile.placeFingerprint(database:)`
    ///   of the connection as it was opened.
    public func lastStatistics(
        profileID: UUID, place: String, object: (database: String?, name: String)? = nil
    ) throws -> (rows: [SchemaStatsRecord], gaps: String?) {
        try read { db in
            let state = try Row.fetchOne(
                db, sql: "SELECT statsGapsJSON FROM schema_graph_state WHERE profileID = ? AND statsPlace = ?", arguments: [profileID, place]
            )
            guard let state else { return ([], nil) }
            let gaps: String? = state[0]
            var arguments: StatementArguments = [profileID]
            if let object { arguments += [SchemaNamespace.stored(object.database), object.name] }
            let rows = try SchemaStatsRecord.fetchAll(db, sql: """
                SELECT * FROM schema_stats WHERE profileID = ?\(object == nil ? "" : " AND database = ? AND name = ?")
                    AND healthJSON IS NOT NULL
                ORDER BY database, name
                """, arguments: arguments)
            return (rows, rows.isEmpty ? nil : gaps)
        }
    }

    /// Notes that the server gave no statistics of `place`. Those that are
    /// stored stay, and a reading that gives some forgets the note.
    ///
    /// - Parameters:
    ///   - time: when the reading began.
    ///   - gaps: why, as in `replaceSchemaStats`. Nil when the server answered
    ///     and has no table there, which is no failure and forgets one.
    public func noteStatisticsFailure(profileID: UUID, place: String, at time: Date, gaps: String?) throws {
        try write { db in
            guard let gaps else { return try Self.forgetStatisticsFailure(profileID: profileID, place: place, upTo: time, db) }
            // Nothing is noted for a stored schema that was deleted meanwhile.
            try db.execute(sql: """
                INSERT OR REPLACE INTO schema_stats_failure (profileID, place, failedAt, gapsJSON)
                SELECT profileID, ?, ?, ? FROM schema_graph_state WHERE profileID = ?
                """, arguments: [place, time, gaps, profileID])
        }
    }

    /// Another window can have failed since the reading of `time` began.
    private static func forgetStatisticsFailure(profileID: UUID, place: String, upTo time: Date, _ db: Database) throws {
        try db.execute(
            sql: "DELETE FROM schema_stats_failure WHERE profileID = ? AND place = ? AND failedAt <= ?", arguments: [profileID, place, time]
        )
    }

    /// When the last reading of `place` failed and why, if there was no better
    /// one since. A version that does not know of failures leaves the note
    /// beside its own rows, which have no `SchemaStatsRecord.health`.
    public func statisticsFailure(profileID: UUID, place: String) throws -> (at: Date, gaps: String)? {
        try read { db in
            let note = try Row.fetchOne(
                db, sql: "SELECT failedAt, gapsJSON FROM schema_stats_failure WHERE profileID = ? AND place = ?", arguments: [profileID, place]
            )
            guard let note else { return nil }
            // All rows are of one reading.
            let last = try Row.fetchOne(db, sql: """
                SELECT s.updatedAt, s.healthJSON IS NULL OR g.statsPlace IS ?
                FROM schema_stats s LEFT JOIN schema_graph_state g ON g.profileID = s.profileID
                WHERE s.profileID = ? LIMIT 1
                """, arguments: [place, profileID])
            let failedAt: Date = note[0], gaps: String = note[1]
            if let last {
                let readAt: Date = last[0], isBetter: Bool = last[1]
                if isBetter, readAt >= failedAt { return nil }
            }
            return (failedAt, gaps)
        }
    }

    /// What was not read at the last statistics reading, as JSON of the layer
    /// above. `[]` means that nothing was missed. Nil means that nobody said:
    /// there was no reading yet, or it was one of a version that did not ask
    /// for `SchemaStatsRecord.health`. Such a version leaves the text of the
    /// reading before when it stores its own, so a text says nothing either
    /// while no row has `health`.
    public func statisticsGaps(profileID: UUID) throws -> String? {
        try read { db in
            try String.fetchOne(db, sql: "SELECT statsGapsJSON FROM schema_graph_state WHERE profileID = ?", arguments: [profileID])
        }
    }

    /// The current objects whose name still needs an embedding, oldest first.
    /// A closed row is excluded here as well as by the flag it no longer
    /// carries, so the queue stays correct for any row written some other way.
    ///
    /// The index is named because the `removedAt IS NULL` term otherwise makes
    /// SQLite 3.51.0 scan the profile's whole history index and test the flag
    /// row by row, instead of reading the few flagged rows the partial index
    /// holds (checked with `EXPLAIN QUERY PLAN` on both forms).
    ///
    /// Only the id and the name are read: a drain reads the queue for every
    /// batch, and a whole row would also decompress a definition it never
    /// uses.
    public func schemaObjectsNeedingEmbedding(profileID: UUID, limit: Int) throws -> [SchemaEmbeddingQueueEntry] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, name FROM schema_object INDEXED BY schema_object_embedding_queue
                WHERE profileID = ? AND needsEmbedding = 1 AND embeddingAttempts < ? AND removedAt IS NULL
                ORDER BY firstSeen, id LIMIT ?
                """, arguments: [profileID, Self.schemaEmbeddingAttemptLimit, limit]
            ).map { SchemaEmbeddingQueueEntry(id: $0[0], name: $0[1]) }
        }
    }

    public func recordSchemaEmbeddingFailure(id: Int64) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE schema_object SET embeddingAttempts = embeddingAttempts + 1 WHERE id = ?", arguments: [id]
            )
        }
    }

    /// Deletes closed versions and relations that were removed before
    /// `olderThan`, then the oldest closed ones beyond `cap` of each kind, so a
    /// connection that changes constantly cannot grow its history without
    /// bound. Current rows are never deleted. Of recorded rules, those of
    /// changes before `olderThan` go, and all but the newest `cap`. Routines
    /// go like objects. A change row older than `olderThan` goes once nothing
    /// refers to it.
    ///
    /// A surviving version's `previousID` can point at a deleted row, so a
    /// reader that follows it must expect the link to end.
    public func pruneSchemaHistory(profileID: UUID, olderThan: Date, keepingAtMost cap: Int) throws {
        try write { db in
            let drops = try Self.knownDrops(profileID: profileID, db)
            let ends = [
                try Self.pruneClosedRows(db, table: "schema_object", profileID: profileID, olderThan: olderThan, cap: cap),
                try Self.pruneClosedRows(db, table: "schema_relation", profileID: profileID, olderThan: olderThan, cap: cap),
            ]
            try Self.deleteDays(beforeForgotten: drops, profileID: profileID, db)
            if let last = ends.compactMap({ $0 }).max() { try Self.recordDeletion(profileID: profileID, upTo: last, db) }
            // Without them the rules of that time are not known, which the
            // reader of the past says.
            try Self.pruneClosedRows(db, table: "schema_rules_version", profileID: profileID, olderThan: olderThan, cap: cap)
            if let last = try Self.pruneClosedRows(db, table: "schema_routine", profileID: profileID, olderThan: olderThan, cap: cap) {
                try db.execute(
                    sql: "UPDATE schema_graph_state SET routinesFrom = MAX(routinesFrom, ?) WHERE profileID = ?", arguments: [last, profileID]
                )
            }
            try db.execute(sql: """
                DELETE FROM schema_rules_change WHERE profileID = ?1 AND (
                    changeID IN (SELECT id FROM schema_change WHERE profileID = ?1 AND at < ?2)
                    OR id <= (SELECT id FROM schema_rules_change WHERE profileID = ?1 ORDER BY id DESC LIMIT 1 OFFSET ?3)
                )
                """, arguments: [profileID, olderThan, cap])
            try db.execute(sql: """
                DELETE FROM schema_change
                WHERE profileID = ?1 AND at < ?2 AND id NOT IN (
                    SELECT changeID FROM schema_object WHERE profileID = ?1 AND changeID IS NOT NULL
                    UNION SELECT removedByChangeID FROM schema_object WHERE profileID = ?1 AND removedByChangeID IS NOT NULL
                    UNION SELECT changeID FROM schema_relation WHERE profileID = ?1 AND changeID IS NOT NULL
                    UNION SELECT removedByChangeID FROM schema_relation WHERE profileID = ?1 AND removedByChangeID IS NOT NULL
                    UNION SELECT changeID FROM schema_rules_change WHERE profileID = ?1
                    UNION SELECT changeID FROM schema_routine WHERE profileID = ?1 AND changeID IS NOT NULL
                    UNION SELECT removedByChangeID FROM schema_routine WHERE profileID = ?1 AND removedByChangeID IS NOT NULL
                )
                """, arguments: [profileID, olderThan])
        }
    }

    /// Forgets the stored schema of a profile that stays: its history starts
    /// over with the next pass, as for a connection never read before.
    public func deleteSchemaGraph(profileID: UUID) throws {
        try write { try Self.deleteSchemaGraphRows($0, profileID: profileID) }
    }

    static let schemaTables = [
        "schema_object", "schema_object_rules", "schema_rules_change", "schema_relation", "schema_view_sources", "schema_stats",
        "schema_change", "schema_graph_state", "schema_rules_version", "schema_catalog_facts", "schema_scope_change",
        "schema_stats_series", "schema_stats_failure", "measurement", "schema_routine_use", "schema_routine",
    ]

    /// Removes everything the store holds about a profile's schema: versions,
    /// relations, routines with their texts, statistics, numbers read from the
    /// rows, change rows, harvest state and name embeddings. `deleteProfile`
    /// runs it in the same transaction as the profile row.
    ///
    /// The texts of routines can hold passwords that the mask did not find, so
    /// a later start rewrites the file (`eraseDeletedContent()`). The trigger
    /// on `schema_routine` does not order that for closed versions alone.
    static func deleteSchemaGraphRows(_ db: Database, profileID: UUID) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO store_maintenance (task) SELECT 'erase-masked-passwords'
            WHERE EXISTS (SELECT 1 FROM schema_routine WHERE profileID = ? AND text IS NOT NULL)
            """, arguments: [profileID])
        for table in schemaTables {
            try db.execute(sql: "DELETE FROM \(table) WHERE profileID = ?", arguments: [profileID])
        }
        try db.execute(sql: "DELETE FROM schema_object_embedding WHERE profileID = ?", arguments: [profileID.uuidString])
    }

    /// Deletes the rows whose connection or stored schema is gone. A version of
    /// the app that does not know these tables leaves them. Writes nothing when
    /// there are none.
    ///
    /// `measurement` is not among them: rows can be counted before a schema is
    /// stored, so a number without a state need not be left over.
    static func deleteOrphanedSchemaRows(_ db: Database) throws {
        for table in [
            "schema_object_rules", "schema_rules_change", "schema_view_sources", "schema_rules_version", "schema_catalog_facts",
            "schema_scope_change", "schema_stats_series", "schema_stats_failure", "schema_routine",
        ] {
            // The schema can have been read again since. The new state then
            // knows of no routines.
            let known = table == "schema_routine" ? "WHERE routinesFrom IS NOT NULL" : ""
            let orphaned = "FROM \(table) WHERE profileID NOT IN (SELECT profileID FROM schema_graph_state \(known))"
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 \(orphaned))") == true else { continue }
            try db.execute(sql: "DELETE \(orphaned)")
        }
    }

    /// These history tables have an `id` and a `removedAt`, and each has an index
    /// that starts with the profile and `removedAt`, so the age step is a range
    /// scan and the cap step reads the oldest rows in index order. The cap step
    /// deletes through a bounded subquery instead of loading the rows.
    ///
    /// Returns the latest `removedAt` of the deleted rows: from that instant on
    /// the table still tells what was current. Nil when none was deleted.
    @discardableResult
    private static func pruneClosedRows(
        _ db: Database, table: String, profileID: UUID, olderThan: Date, cap: Int
    ) throws -> Date? {
        var last = try Date.fetchOne(
            db, sql: "SELECT MAX(removedAt) FROM \(table) WHERE profileID = ? AND removedAt IS NOT NULL AND removedAt < ?",
            arguments: [profileID, olderThan]
        )
        try db.execute(
            sql: "DELETE FROM \(table) WHERE profileID = ? AND removedAt IS NOT NULL AND removedAt < ?",
            arguments: [profileID, olderThan]
        )
        let closed = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM \(table) WHERE profileID = ? AND removedAt IS NOT NULL", arguments: [profileID]
        ) ?? 0
        guard closed > cap else { return last }
        // The one the cap step deletes last.
        last = try Date.fetchOne(
            db, sql: "SELECT removedAt FROM \(table) WHERE profileID = ? AND removedAt IS NOT NULL ORDER BY removedAt ASC LIMIT 1 OFFSET ?",
            arguments: [profileID, closed - cap - 1]
        ) ?? last
        try db.execute(sql: """
            DELETE FROM \(table) WHERE id IN (
                SELECT id FROM \(table) WHERE profileID = ? AND removedAt IS NOT NULL ORDER BY removedAt ASC LIMIT ?
            )
            """, arguments: [profileID, closed - cap])
        return last
    }
}

/// The row of one pass in `schema_change`. It is written the first time the
/// pass changes something, so a pass that finds nothing new leaves no row.
struct SchemaChangeStamp {
    let profileID: UUID
    let now: Date
    /// As in `PassScope`.
    let place: String?
    var id: Int64?

    mutating func resolve(_ db: Database) throws -> Int64 {
        if let id { return id }
        let place = try place ?? BerryStore.presentPlace(of: profileID, db)
        let placeBefore = try String.fetchOne(db, sql: """
            SELECT place FROM schema_change WHERE profileID = ? AND place IS NOT NULL ORDER BY at DESC, id DESC LIMIT 1
            """, arguments: [profileID])
        var record = SchemaChangeRecord(
            profileID: profileID, at: now, added: 0, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0,
            previousCheckAt: try Date.fetchOne(
                db, sql: "SELECT lastCheckedAt FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
            ),
            place: place, isAfterMove: place != nil && placeBefore != nil && place != placeBefore
        )
        try record.insert(db)
        let inserted = db.lastInsertedRowID
        id = inserted
        return inserted
    }
}

/// What one write did to the stored relations.
private struct RelationDiff {
    /// The foreign keys, each once whatever its number of columns.
    private var addedKeys = Set<String>()
    private var removedKeys = Set<String>()
    var keysRecorded = false

    var added: Int { addedKeys.count }
    var removed: Int { removedKeys.count }
    var changedGraph: Bool { added + removed > 0 || keysRecorded }

    /// `row` stands for the key where that is not known.
    mutating func add(source: String, keyID: String, row: String) { addedKeys.insert(source + (keyID.isEmpty ? row : keyID)) }
    mutating func remove(source: String, keyID: String, row: Int64) { removedKeys.insert(source + (keyID.isEmpty ? "\(row)" : keyID)) }
}

/// The fields of a current object row a listing compares against.
private struct CurrentObject {
    let id: Int64
    let name: String
    let fingerprint: String?
    let pending: Bool
}

extension BerryStore {
    /// Joined with the unit separator so that, for example, `("a", "bc")` and
    /// `("ab", "c")` stay different keys.
    private static func schemaKey(_ parts: String...) -> String {
        parts.joined(separator: "\u{1F}")
    }

    /// Inserts the relations of `relations` that are not current and closes the
    /// current ones it leaves out. A relation is identified by its two column
    /// ends and its key; the constraint name is not part of it.
    ///
    /// A row of an earlier version does not know its key yet
    /// (`SchemaRelationRecord.keyID`). The first key listed with its ends
    /// takes the row over, without a change entry, since the relation was
    /// there before. Such a row stood for every key with those ends, so a
    /// further one is stored as seen as long as the row, also without an
    /// entry: whether it is newer was never recorded.
    private static func applyRelationSet(
        _ relations: [SchemaListedRelation], profileID: UUID, now: Date, change: inout SchemaChangeStamp, _ db: Database
    ) throws -> RelationDiff {
        var diff = RelationDiff()
        var current: [String: Int64] = [:]
        var withoutKey: [String: Int64] = [:]
        var keys: [Int64: (source: String, keyID: String)] = [:]
        let rows = try Row.fetchCursor(db, sql: """
            SELECT id, srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn, keyID
            FROM schema_relation WHERE profileID = ? AND removedAt IS NULL
            """, arguments: [profileID])
        while let row = try rows.next() {
            let ends = schemaKey(
                row["srcDatabase"], row["srcName"], row["srcColumn"], row["dstDatabase"], row["dstName"], row["dstColumn"]
            )
            let keyID: String = row["keyID"]
            current[schemaKey(ends, keyID)] = row["id"]
            keys[row["id"]] = (schemaKey(row["srcDatabase"], row["srcName"], ""), keyID)
            if keyID.isEmpty || keyID.hasPrefix("name:") { withoutKey[ends] = row["id"] }
        }
        var listedKeys = Set<String>()
        var takenOver = Set<Int64>()
        for relation in relations {
            let ends = schemaKey(
                SchemaNamespace.stored(relation.srcDatabase), relation.srcName, relation.srcColumn,
                SchemaNamespace.stored(relation.dstDatabase), relation.dstName, relation.dstColumn
            )
            let key = schemaKey(ends, relation.keyID)
            guard listedKeys.insert(key).inserted, current[key] == nil else { continue }
            var firstSeen = now
            var changeID: Int64?
            if !relation.keyID.isEmpty, let earlier = withoutKey[ends] {
                diff.keysRecorded = true
                if takenOver.insert(earlier).inserted {
                    try db.cachedStatement(
                        sql: "UPDATE schema_relation SET keyID = ?, position = ?, constraintName = ? WHERE id = ?"
                    ).execute(arguments: [relation.keyID, relation.position, relation.constraintName, earlier])
                    continue
                }
                firstSeen = try Date.fetchOne(
                    db, sql: "SELECT firstSeen FROM schema_relation WHERE id = ?", arguments: [earlier]
                ) ?? now
            } else {
                changeID = try change.resolve(db)
                let source = schemaKey(SchemaNamespace.stored(relation.srcDatabase), relation.srcName, "")
                diff.add(source: source, keyID: relation.keyID, row: key)
            }
            var record = SchemaRelationRecord(
                profileID: profileID,
                srcDatabase: relation.srcDatabase, srcName: relation.srcName, srcColumn: relation.srcColumn,
                dstDatabase: relation.dstDatabase, dstName: relation.dstName, dstColumn: relation.dstColumn,
                constraintName: relation.constraintName, keyID: relation.keyID, position: relation.position,
                firstSeen: firstSeen, changeID: changeID
            )
            try record.insert(db)
        }
        for (key, id) in current where !listedKeys.contains(key) && !takenOver.contains(id) {
            try closeRelation(id: id, now: now, changeID: try change.resolve(db), db)
            if let known = keys[id] { diff.remove(source: known.source, keyID: known.keyID, row: id) }
        }
        return diff
    }

    /// Clears the embedding flag and its attempts along with the close, so a
    /// closed row is never queued and no reader of the queue has to filter on
    /// `removedAt`. `replaced` marks a version closed for a successor written
    /// in the same change, which the change listing reads as the old side of
    /// a changed entry and leaves out of its removals.
    private static func closeObject(id: Int64, now: Date, changeID: Int64, replaced: Bool, _ db: Database) throws {
        try db.cachedStatement(sql: """
            UPDATE schema_object
            SET removedAt = ?, removedByChangeID = ?, replaced = ?, needsEmbedding = 0, embeddingAttempts = 0 WHERE id = ?
            """).execute(arguments: [now, changeID, replaced, id])
    }

    /// Deletes the vectors of `names`, which no current object of the profile
    /// carries any more. A name's vector belongs to the name, not to one
    /// object, and the same name can be current in two namespaces, so it goes
    /// only with the last current object that carries it. Only a removal
    /// calls this: a new version of an object closes its old row but leaves
    /// the name current.
    private static func deleteEmbeddings(of names: Set<String>, profileID: UUID, _ db: Database) throws {
        let delete = try db.cachedStatement(sql: "DELETE FROM schema_object_embedding WHERE profileID = ? AND objectKey = ?")
        for name in names {
            try delete.execute(arguments: [profileID.uuidString, "\(profileID.uuidString)#\(name)"])
        }
    }

    private static func closeRelation(id: Int64, now: Date, changeID: Int64, _ db: Database) throws {
        try db.cachedStatement(sql: "UPDATE schema_relation SET removedAt = ?, removedByChangeID = ? WHERE id = ?")
            .execute(arguments: [now, changeID, id])
    }

    /// Throws `ScopeChanged` when `scope` is given and the stored scope is
    /// another, inside the caller's transaction, so the comparison and the
    /// write cannot be separated by a scope change.
    static func requireScope(_ scope: PassScope?, profileID: UUID, _ db: Database) throws {
        guard let scope else { return }
        let row = try Row.fetchOne(
            db, sql: "SELECT selectedSchemas FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
        )
        let stored: String? = row?["selectedSchemas"]
        guard stored == scope.selectedSchemas else { throw ScopeChanged() }
    }

    static func upsertState(
        _ db: Database, profileID: UUID, _ update: (inout SchemaGraphStateRecord) throws -> Void
    ) throws {
        var state = try SchemaGraphStateRecord.fetchOne(db, key: profileID) ?? SchemaGraphStateRecord(profileID: profileID)
        let (selected, checked) = (state.selectedSchemas, state.lastCheckedAt)
        try update(&state)
        // A token describes the catalog of one scope. Kept across a change of
        // scope, it would stop the next pass before it lists the new one.
        if state.selectedSchemas != selected { state.versionToken = nil }
        let isCheck = state.lastCheckedAt != checked
        let deleted: Date? = try isCheck ? deletedByOthers(profileID: profileID, db) : nil
        try state.save(db)
        if isCheck { try recordCheck(profileID: profileID, deleted: deleted, db) }
    }

    /// Whether a current row is one the upgrade from the per-node graph wrote:
    /// it has a definition but no fingerprint, no earlier version and no change
    /// row. A row this code writes always carries a change row, so a pass over
    /// an engine that reports no fingerprints cannot mistake its own first
    /// version for an upgraded one.
    private static func isUpgradedRow(_ row: Row) -> Bool {
        (row["fingerprint"] as String?) == nil && (row["previousID"] as Int64?) == nil && (row["changeID"] as Int64?) == nil
    }

    /// Whether the definition an upgrade copied, `stored`, equals `new` once
    /// the columns of each are sorted by name and the new columns' defaults,
    /// which the copy could not record, are left out. Indexes are compared as
    /// stored: both sides keep them sorted by name.
    private static func sameUpgradedDefinition(_ stored: String, _ new: String) -> Bool {
        guard let stored = comparableColumns(of: stored, droppingDefaults: false),
              let new = comparableColumns(of: new, droppingDefaults: true)
        else { return false }
        return stored == new
    }

    private static func comparableColumns(of definition: String, droppingDefaults: Bool) -> String? {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(definition.utf8))) as? [String: Any],
              var columns = object["columns"] as? [[String: Any]]
        else { return nil }
        if droppingDefaults {
            columns = columns.map { $0.filter { $0.key != "defaultValue" } }
        }
        object["columns"] = columns.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
