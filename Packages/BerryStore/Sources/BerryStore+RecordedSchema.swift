import Foundation
import GRDB

/// What the history of a connection holds of one instant, as it was written.
public struct RecordedSchemaRows: Sendable {
    /// The versions of the tables and views that were current.
    public let objects: [SchemaObjectRecord]
    public let relations: [SchemaRelationRecord]
    /// Of the objects whose rules at that instant are known.
    public let rules: [SchemaRulesRecord]
    /// What was known of the database itself, as the reader of the catalog
    /// wrote it, or nil when nothing was recorded yet.
    public let facts: String?
    /// The latest known, whatever the instant.
    public let latestFacts: String?
    /// The scopes that applied from that instant until now, each a JSON array
    /// of schemas or nil for all. One applies until the first check after
    /// another was chosen, since nothing is known of the others before. A
    /// schema that one of them leaves out has no history that reaches from
    /// there to here.
    public let scopes: [String?]
    /// The last check before the instant and the next one that found changes,
    /// when the instant is between them. These changes can be older than it.
    public var unchecked: RecordedSchemaSpan?
}

/// From when until when the history of a connection can say what its schema
/// was.
public struct RecordedSchemaSpan: Sendable, Equatable {
    public let from: Date
    /// The last check. The schema of a later instant is not known.
    public let to: Date

    public init(from: Date, to: Date) {
        self.from = from
        self.to = to
    }
}

/// The answer of the history for one instant.
public struct RecordedSchema: Sendable {
    public let span: RecordedSchemaSpan
    /// The instant asked for, or the last check when that is earlier.
    public let asOf: Date
    /// Nil for an instant before the span.
    public let rows: RecordedSchemaRows?
}

/// The history as a source: what a comparison with the past needs beyond the
/// list of changes. That list leaves out what is no change of the schema to a
/// reader, such as the comment of a column, and a comparison has to find it.
extension BerryStore {
    static func createRecordedSchema(_ db: Database) throws {
        // The rules an object had before, each from `firstSeen` until
        // `removedAt`. Those it has now are in `schema_object_rules`, from
        // `recordedFrom` on.
        try db.create(table: "schema_rules_version") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull()
            t.column("database", .text).notNull()
            t.column("name", .text).notNull()
            t.column("kind", .text).notNull()
            t.column("rules", .blob).notNull()
            t.column("firstSeen", .datetime).notNull()
            t.column("removedAt", .datetime).notNull()
        }
        try db.execute(sql: "CREATE INDEX schema_rules_version_history ON schema_rules_version (profileID, removedAt)")
        // Rules read before this column was there are known from now on: when
        // they were read first is not stored.
        try db.alter(table: "schema_object_rules") { t in t.add(column: "recordedFrom", .datetime) }
        try db.execute(sql: "UPDATE schema_object_rules SET recordedFrom = ?", arguments: [Date()])
        try db.create(table: "schema_catalog_facts") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull().indexed()
            t.column("recordedFrom", .datetime).notNull()
            t.column("facts", .text).notNull()
        }
        // The scope that applied until `at`, the first check after another one
        // was chosen. Without a time there was no check since.
        try db.create(table: "schema_scope_change") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull().indexed()
            t.column("at", .datetime)
            t.column("selectedSchemas", .text)
        }
        // Up to here versions were deleted for their age or their number.
        try db.alter(table: "schema_graph_state") { t in t.add(column: "detailsFrom", .datetime) }
        // The last check of a version of the app that writes `detailsFrom`.
        try db.alter(table: "schema_graph_state") { t in t.add(column: "recordedCheckAt", .datetime) }
    }

    // MARK: Writing

    /// Keeps the rules of one object as those it had until `date`. `key` is
    /// profile, namespace, name and kind. Rules that are outdated were kept
    /// when they became so.
    static func closeRules(of key: StatementArguments, at date: Date, _ db: Database) throws {
        let end: StatementArguments = [date]
        try db.execute(sql: """
            INSERT INTO schema_rules_version (profileID, database, name, kind, rules, firstSeen, removedAt)
            SELECT profileID, database, name, kind, rules, recordedFrom, ?1 FROM schema_object_rules
            WHERE NOT isOutdated AND recordedFrom < ?1 AND profileID = ?2 AND database = ?3 AND name = ?4 AND kind = ?5
            """, arguments: end + key)
    }

    static func closeRulesOfRemovedObjects(profileID: UUID, at date: Date, _ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO schema_rules_version (profileID, database, name, kind, rules, firstSeen, removedAt)
            SELECT profileID, database, name, kind, rules, recordedFrom, ?1 FROM schema_object_rules
            WHERE NOT isOutdated AND recordedFrom < ?1 AND profileID = ?2 AND NOT EXISTS (
                SELECT 1 FROM schema_object o
                WHERE o.profileID = ?2 AND o.database = schema_object_rules.database AND o.name = schema_object_rules.name
                  AND o.kind = schema_object_rules.kind AND o.removedAt IS NULL
            )
            """, arguments: [date, profileID])
    }

    static func recordScopeChange(profileID: UUID, to selected: String?, _ db: Database) throws {
        let row = try Row.fetchOne(
            db, sql: "SELECT selectedSchemas FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
        )
        guard let row else { return }
        let before: String? = row["selectedSchemas"]
        guard before != selected else { return }
        try db.execute(
            sql: "INSERT INTO schema_scope_change (profileID, selectedSchemas) VALUES (?, ?)", arguments: [profileID, before]
        )
    }

    /// Up to when a version of the app that says nothing of it can have
    /// deleted details, or nil when the last check was not one of its. It kept
    /// what ended in the 90 days before that check, and of that the latest
    /// 50,000 versions.
    static func deletedByOthers(profileID: UUID, _ db: Database) throws -> Date? {
        try Date.fetchOne(db, sql: """
            SELECT MAX(
                strftime('%Y-%m-%d %H:%M:%f', lastCheckedAt, '-90 days'),
                COALESCE((SELECT removedAt FROM schema_object WHERE profileID = ?1 AND removedAt IS NOT NULL
                          ORDER BY removedAt DESC LIMIT 1 OFFSET 49999), ''),
                COALESCE((SELECT removedAt FROM schema_relation WHERE profileID = ?1 AND removedAt IS NOT NULL
                          ORDER BY removedAt DESC LIMIT 1 OFFSET 49999), '')
            ) FROM schema_graph_state
            WHERE profileID = ?1 AND lastCheckedAt IS NOT NULL AND lastCheckedAt IS NOT recordedCheckAt
            """, arguments: [profileID])
    }

    /// Notes that this version made the check in the state. `deleted` is the
    /// answer of `deletedByOthers` before it. The schemas chosen last are
    /// known from this check on.
    static func recordCheck(profileID: UUID, deleted: Date?, _ db: Database) throws {
        if let deleted { try recordDeletion(profileID: profileID, upTo: deleted, db) }
        try db.execute(sql: "UPDATE schema_graph_state SET recordedCheckAt = lastCheckedAt WHERE profileID = ?", arguments: [profileID])
        try db.execute(sql: """
            UPDATE schema_scope_change SET at = (SELECT lastCheckedAt FROM schema_graph_state WHERE profileID = ?1)
            WHERE profileID = ?1 AND at IS NULL
            """, arguments: [profileID])
    }

    static func recordDeletion(profileID: UUID, upTo date: Date, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE schema_graph_state SET detailsFrom = MAX(COALESCE(detailsFrom, ''), ?) WHERE profileID = ?",
            arguments: [date, profileID]
        )
    }

    /// Records what a pass at `date` learned of the database itself, when it
    /// is not what was known, and returns whether it did. The store does not
    /// know its shape.
    @discardableResult
    public func recordCatalogFacts(_ facts: String, profileID: UUID, at date: Date) throws -> Bool {
        try write { db -> Bool in
            // A connection that was deleted while the pass ran has no state.
            let isKnown = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM schema_graph_state WHERE profileID = ?)", arguments: [profileID]
            )
            guard isKnown == true, try Self.catalogFacts(profileID: profileID, asOf: nil, db) != facts else { return false }
            try db.execute(
                sql: "INSERT INTO schema_catalog_facts (profileID, recordedFrom, facts) VALUES (?, ?, ?)", arguments: [profileID, date, facts]
            )
            return true
        }
    }

    static func catalogFacts(profileID: UUID, asOf date: Date?, _ db: Database) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT facts FROM schema_catalog_facts WHERE profileID = ?1 AND (?2 IS NULL OR recordedFrom <= ?2) ORDER BY id DESC LIMIT 1
            """, arguments: [profileID, date])
    }

    // MARK: Reading

    /// Whether anything is known of the database of the profile itself.
    public func hasCatalogFacts(profileID: UUID) throws -> Bool {
        try read { try Self.catalogFacts(profileID: profileID, asOf: nil, $0) != nil }
    }

    /// Nil when no table or view was ever recorded.
    public func recordedSchemaSpan(profileID: UUID) throws -> RecordedSchemaSpan? {
        try read { try Self.recordedSpan(profileID: profileID, $0) }
    }

    private static func recordedSpan(profileID: UUID, _ db: Database) throws -> RecordedSchemaSpan? {
        let first = try Date.fetchOne(db, sql: "SELECT MIN(firstSeen) FROM schema_object WHERE profileID = ?", arguments: [profileID])
        let state = try Row.fetchOne(
            db, sql: "SELECT lastCheckedAt, detailsFrom FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
        )
        guard let first, let state else { return nil }
        let (checked, kept): (Date?, Date?) = (state["lastCheckedAt"], state["detailsFrom"])
        guard let checked else { return nil }
        let deleted = try deletedByOthers(profileID: profileID, db)
        let from = max(first, kept ?? first, deleted ?? first)
        return RecordedSchemaSpan(from: from, to: max(from, checked))
    }

    /// A pass that was stopped wrote a change without being a check, and rules
    /// have a time of their own, so any later change can reach back.
    private static func unchecked(profileID: UUID, at date: Date, _ db: Database) throws -> RecordedSchemaSpan? {
        let row = try Row.fetchOne(db, sql: """
            SELECT previousCheckAt, at FROM schema_change WHERE profileID = ?1 AND at > ?2 AND previousCheckAt < ?2 ORDER BY at LIMIT 1
            """, arguments: [profileID, date])
        return row.map { RecordedSchemaSpan(from: $0["previousCheckAt"], to: $0["at"]) }
    }

    /// What was current at `date`, read together with the span. Nil when
    /// nothing was ever recorded.
    public func recordedSchema(profileID: UUID, asOf date: Date) throws -> RecordedSchema? {
        try read { db -> RecordedSchema? in
            guard let span = try Self.recordedSpan(profileID: profileID, db) else { return nil }
            let asOf = min(date, span.to)
            guard asOf >= span.from else { return RecordedSchema(span: span, asOf: asOf, rows: nil) }
            let objects = try SchemaObjectRecord.fetchAll(db, sql: """
                SELECT * FROM schema_object WHERE profileID = ?1 AND firstSeen <= ?2 AND (removedAt IS NULL OR removedAt > ?2)
                ORDER BY database, name, kind
                """, arguments: [profileID, asOf])
            let relations = try SchemaRelationRecord.fetchAll(db, sql: """
                SELECT * FROM schema_relation WHERE profileID = ?1 AND firstSeen <= ?2 AND (removedAt IS NULL OR removedAt > ?2)
                ORDER BY srcDatabase, srcName, constraintName, keyID, position, id
                """, arguments: [profileID, asOf])
            let rules = try Row.fetchAll(db, sql: """
                SELECT database, name, kind, rules FROM schema_object_rules
                WHERE profileID = ?1 AND NOT isOutdated AND recordedFrom <= ?2
                UNION ALL SELECT database, name, kind, rules FROM schema_rules_version
                WHERE profileID = ?1 AND firstSeen <= ?2 AND removedAt > ?2
                """, arguments: [profileID, asOf]
            ).map { row in
                let text: StoredDefinition = row["rules"]
                return SchemaRulesRecord(
                    database: SchemaNamespace.read(row["database"]), name: row["name"], kind: row["kind"], rules: text.text
                )
            }
            let current = try String.fetchOne(
                db, sql: "SELECT selectedSchemas FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
            )
            var scopes: [String?] = [current]
            let earlier = try Row.fetchAll(
                db, sql: "SELECT selectedSchemas FROM schema_scope_change WHERE profileID = ? AND (at IS NULL OR at > ?) ORDER BY id",
                arguments: [profileID, asOf]
            )
            for row in earlier {
                let scope: String? = row["selectedSchemas"]
                scopes.append(scope)
            }
            let rows = RecordedSchemaRows(
                objects: objects, relations: relations, rules: rules,
                facts: try Self.catalogFacts(profileID: profileID, asOf: asOf, db),
                latestFacts: try Self.catalogFacts(profileID: profileID, asOf: nil, db), scopes: scopes,
                unchecked: try Self.unchecked(profileID: profileID, at: asOf, db)
            )
            return RecordedSchema(span: span, asOf: asOf, rows: rows)
        }
    }
}
