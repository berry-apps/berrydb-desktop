import Foundation
import GRDB

/// The schema a connection is meant to have, as somebody pinned it. The store
/// does not know the shape of the JSON values.
public struct SchemaBaselineRecord: Codable, FetchableRecord, Equatable, Sendable {
    /// Another one with every pin, so that a check of the one before is not
    /// written to this.
    public let id: UUID
    public let profileID: UUID
    /// Where the schema was taken from.
    public let sourceJSON: String
    /// The time whose schema it is.
    public let takenAt: Date
    public let pinnedAt: Date
    /// The differences that are ignored.
    public var settingsJSON: String
    /// The differences that somebody accepted.
    public var acceptedJSON: String
    /// What the last check found, or nil before the first one.
    public var checkJSON: String?

    public init(
        id: UUID = UUID(), profileID: UUID, sourceJSON: String, takenAt: Date, pinnedAt: Date, settingsJSON: String, acceptedJSON: String
    ) {
        self.id = id
        self.profileID = profileID
        self.sourceJSON = sourceJSON
        self.takenAt = takenAt
        self.pinnedAt = pinnedAt
        self.settingsJSON = settingsJSON
        self.acceptedJSON = acceptedJSON
    }
}

/// A time in which the schema of a connection differed from its baseline.
public struct SchemaDriftRecord: Codable, FetchableRecord, Identifiable, Equatable, Sendable {
    public enum End: String, Codable, Sendable {
        /// The schema was as in the baseline again.
        case matched
        /// Every difference that was left had been accepted.
        case accepted
        /// Another baseline was pinned.
        case renewed
        /// The baseline was removed.
        case removed
    }

    public let id: Int64
    public let profileID: UUID
    /// The time whose schema the baseline has.
    public let baselineAt: Date
    /// The check that found the first difference.
    public let beganAt: Date
    /// The check, or the decision, that ended it. Nil while it lasts.
    public let endedAt: Date?
    public let reason: End?
}

/// What a check does to the drift of its connection.
public enum SchemaDriftMove: Equatable, Sendable {
    /// Nothing when one lasts already.
    case begins(at: Date)
    /// Nothing when none lasts.
    case ends(at: Date, SchemaDriftRecord.End)
}

extension BerryStore {
    static func createSchemaBaseline(_ db: Database) throws {
        // The copy of the schema stands last: SQLite then reads the columns
        // before it without the pages the copy takes
        // (https://www.sqlite.org/fileformat2.html#cell_payload_overflow_pages).
        try db.create(table: "schema_baseline") { t in
            t.primaryKey("profileID", .blob).references("connection_profile", onDelete: .cascade)
            t.column("id", .blob).notNull()
            t.column("sourceJSON", .text).notNull()
            t.column("takenAt", .datetime).notNull()
            t.column("pinnedAt", .datetime).notNull()
            t.column("settingsJSON", .text).notNull()
            t.column("acceptedJSON", .text).notNull()
            t.column("checkJSON", .text)
            t.column("copy", .blob).notNull()
        }
        // Kept when the baseline is removed: the timeline goes on telling of
        // the times it was not met.
        try db.create(table: "schema_drift") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            t.column("baselineAt", .datetime).notNull()
            t.column("beganAt", .datetime).notNull()
            t.column("endedAt", .datetime)
            t.column("reason", .text)
        }
        try db.execute(sql: "CREATE INDEX schema_drift_profile ON schema_drift (profileID, beganAt)")
        // At most one lasts for each connection.
        try db.execute(sql: "CREATE UNIQUE INDEX schema_drift_open ON schema_drift (profileID) WHERE endedAt IS NULL")
    }

    // MARK: Reading

    private static func baseline(of profileID: UUID, _ db: Database) throws -> SchemaBaselineRecord? {
        try SchemaBaselineRecord.fetchOne(db, sql: """
            SELECT id, profileID, sourceJSON, takenAt, pinnedAt, settingsJSON, acceptedJSON, checkJSON
            FROM schema_baseline WHERE profileID = ?
            """, arguments: [profileID])
    }

    /// Without the copy of the schema.
    public func schemaBaseline(profileID: UUID) throws -> SchemaBaselineRecord? {
        try read { try Self.baseline(of: profileID, $0) }
    }

    /// Nil when another baseline was pinned since, or this one was removed.
    public func schemaBaselineCopy(profileID: UUID, id: UUID) throws -> String? {
        try read { db in
            let copy = try StoredDefinition.fetchOne(
                db, sql: "SELECT copy FROM schema_baseline WHERE profileID = ? AND id = ?", arguments: [profileID, id]
            )
            return copy?.text
        }
    }

    /// The latest first.
    public func schemaDrifts(profileID: UUID, limit: Int) throws -> [SchemaDriftRecord] {
        try read { db in
            try SchemaDriftRecord.fetchAll(
                db, sql: "SELECT * FROM schema_drift WHERE profileID = ? ORDER BY beganAt DESC, id DESC LIMIT ?", arguments: [profileID, limit]
            )
        }
    }

    // MARK: Writing

    /// Takes the place of the baseline there was, whose drift ends with it.
    public func pinSchemaBaseline(_ baseline: SchemaBaselineRecord, copy: String) throws {
        try write { db in
            try Self.move(.ends(at: baseline.pinnedAt, .renewed), of: baseline.profileID, baselineAt: baseline.takenAt, db)
            try db.execute(sql: """
                INSERT OR REPLACE INTO schema_baseline
                    (profileID, id, sourceJSON, takenAt, pinnedAt, settingsJSON, acceptedJSON, checkJSON, copy)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    baseline.profileID, baseline.id, baseline.sourceJSON, baseline.takenAt, baseline.pinnedAt, baseline.settingsJSON,
                    baseline.acceptedJSON, baseline.checkJSON, StoredDefinition(text: copy),
                ])
        }
    }

    public func deleteSchemaBaseline(profileID: UUID, at date: Date) throws {
        try write { db in
            try Self.move(.ends(at: date, .removed), of: profileID, baselineAt: date, db)
            try db.execute(sql: "DELETE FROM schema_baseline WHERE profileID = ?", arguments: [profileID])
        }
    }

    /// Changes the baseline `id` and the drift together. Returns what is
    /// stored then, or nil when that baseline is no longer the one of the
    /// profile.
    @discardableResult
    public func updateSchemaBaseline(
        profileID: UUID, id: UUID, _ change: (inout SchemaBaselineRecord) throws -> SchemaDriftMove?
    ) throws -> SchemaBaselineRecord? {
        try write { db -> SchemaBaselineRecord? in
            guard var baseline = try Self.baseline(of: profileID, db), baseline.id == id else { return nil }
            let before = baseline
            let move = try change(&baseline)
            if baseline != before {
                try db.execute(
                    sql: "UPDATE schema_baseline SET settingsJSON = ?, acceptedJSON = ?, checkJSON = ? WHERE profileID = ?",
                    arguments: [baseline.settingsJSON, baseline.acceptedJSON, baseline.checkJSON, profileID]
                )
            }
            if let move { try Self.move(move, of: profileID, baselineAt: baseline.takenAt, db) }
            return baseline
        }
    }

    private static func move(_ move: SchemaDriftMove, of profileID: UUID, baselineAt: Date, _ db: Database) throws {
        switch move {
        case let .begins(date):
            // Two of them never overlap, also when a schema that was read
            // before the end of the last one is compared after it.
            try db.execute(sql: """
                INSERT INTO schema_drift (profileID, baselineAt, beganAt)
                SELECT ?1, ?2, MAX(?3, COALESCE((SELECT MAX(endedAt) FROM schema_drift WHERE profileID = ?1), ''))
                WHERE NOT EXISTS (SELECT 1 FROM schema_drift INDEXED BY schema_drift_open WHERE profileID = ?1 AND endedAt IS NULL)
                """, arguments: [profileID, baselineAt, date])
        case let .ends(date, end):
            // A decision can be dated by a clock that was set back.
            try db.execute(sql: """
                UPDATE schema_drift INDEXED BY schema_drift_open SET endedAt = MAX(beganAt, ?), reason = ?
                WHERE profileID = ? AND endedAt IS NULL
                """, arguments: [date, end.rawValue, profileID])
        }
    }

    // MARK: The schema to check

    /// Nil for a connection that is not saved.
    public func driverID(ofProfile id: UUID) throws -> String? {
        try read { try String.fetchOne($0, sql: "SELECT driverID FROM connection_profile WHERE id = ?", arguments: [id]) }
    }

    /// The latest recorded schema of a profile, or nil before the first whole
    /// check. Unlike `recordedSchema(profileID:asOf:)` it reads the current
    /// rows alone, so its cost does not grow with the history.
    public func currentRecordedSchema(profileID: UUID) throws -> RecordedSchema? {
        try read { db -> RecordedSchema? in
            let state = try Row.fetchOne(
                db, sql: "SELECT lastCheckedAt, selectedSchemas FROM schema_graph_state WHERE profileID = ?", arguments: [profileID]
            )
            guard let state else { return nil }
            let (last, scope): (Date?, String?) = (state["lastCheckedAt"], state["selectedSchemas"])
            guard let checked = last else { return nil }
            let objects = try SchemaObjectRecord.fetchAll(db, sql: Self.currentObjectsSQL, arguments: [profileID])
            let relations = try SchemaRelationRecord.fetchAll(db, sql: Self.currentRelationsSQL, arguments: [profileID])
            // Those without a time are of a version of the app that keeps none,
            // and can be out of date.
            let rules = try Row.fetchAll(db, sql: """
                SELECT database, name, kind, rules FROM schema_object_rules
                WHERE profileID = ? AND NOT isOutdated AND recordedFrom IS NOT NULL
                """, arguments: [profileID]
            ).map { row in
                let text: StoredDefinition = row["rules"]
                return SchemaRulesRecord(
                    database: SchemaNamespace.read(row["database"]), name: row["name"], kind: row["kind"], rules: text.text
                )
            }
            let facts = try Self.catalogFacts(profileID: profileID, asOf: nil, db)
            let rows = RecordedSchemaRows(
                objects: objects, relations: relations, rules: rules, facts: facts, latestFacts: facts, scopes: [scope]
            )
            return RecordedSchema(span: RecordedSchemaSpan(from: checked, to: checked), asOf: checked, rows: rows)
        }
    }

    static let currentObjectsSQL = """
        SELECT * FROM schema_object INDEXED BY schema_object_current
        WHERE profileID = ? AND removedAt IS NULL ORDER BY database, name, kind
        """

    static let currentRelationsSQL = """
        SELECT * FROM schema_relation INDEXED BY schema_relation_current
        WHERE profileID = ? AND removedAt IS NULL ORDER BY srcDatabase, srcName, constraintName, keyID, position, id
        """
}
