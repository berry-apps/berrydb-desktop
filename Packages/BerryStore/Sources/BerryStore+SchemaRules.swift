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

/// Rules are of the present only, apart from the versions of
/// `schema_object`: a version compares by its definition, and rules inside
/// it would make every table read by an earlier version of the app look
/// changed at its next read. A stored object without a row here has not had
/// its rules read.
extension BerryStore {
    /// Writes the rules of the objects that are still current and whose
    /// rules are not stored like this yet, in one transaction. Returns whether
    /// it wrote any.
    ///
    /// The write is refused with `ScopeChanged` like the other writes of a
    /// pass.
    @discardableResult
    public func applySchemaRules(profileID: UUID, rules: [SchemaRulesRecord], scope: PassScope?) throws -> Bool {
        try write { db in
            try Self.requireScope(scope, profileID: profileID, db)
            let isCurrent = try db.cachedStatement(sql: """
                SELECT 1 FROM schema_object
                WHERE profileID = ? AND database = ? AND name = ? AND kind = ? AND removedAt IS NULL
                """)
            let stored = try db.cachedStatement(sql: """
                SELECT rules FROM schema_object_rules WHERE profileID = ? AND database = ? AND name = ? AND kind = ?
                """)
            let save = try db.cachedStatement(sql: """
                INSERT OR REPLACE INTO schema_object_rules (profileID, database, name, kind, rules) VALUES (?, ?, ?, ?, ?)
                """)
            var isChanged = false
            for object in rules {
                let key: StatementArguments = [profileID, SchemaNamespace.stored(object.database), object.name, object.kind]
                guard try Bool.fetchOne(isCurrent, arguments: key) == true else { continue }
                if try StoredDefinition.fetchOne(stored, arguments: key)?.text == object.rules { continue }
                try save.execute(arguments: key + [StoredDefinition(text: object.rules)])
                isChanged = true
            }
            // The revision stays: the graphs kept by it hold no rules.
            return isChanged
        }
    }

    /// The stored rules of the current objects called `names`, or of all.
    public func schemaRules(profileID: UUID, names: [String]? = nil) throws -> [SchemaRulesRecord] {
        try read { db in
            var sql = "SELECT database, name, kind, rules FROM schema_object_rules WHERE profileID = ?"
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

    /// The current objects, those without rules first.
    public func schemaObjectsByRules(profileID: UUID) throws -> [(object: SchemaListedObject, hasRules: Bool)] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT o.database, o.name, o.kind, r.name IS NOT NULL AS hasRules FROM schema_object o
                LEFT JOIN schema_object_rules r
                  ON r.profileID = o.profileID AND r.database = o.database AND r.name = o.name AND r.kind = o.kind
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
