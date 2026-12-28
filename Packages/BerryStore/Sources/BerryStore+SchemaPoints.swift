import Foundation
import GRDB

/// A schema that somebody named to compare with it later, without the copy of
/// it. The store does not know the shape of the JSON value.
public struct SchemaPointRecord: Codable, FetchableRecord, Equatable, Sendable {
    public let id: UUID
    public let profileID: UUID
    public let name: String
    public let note: String
    /// The time whose schema it is.
    public let takenAt: Date
    /// What the copy holds.
    public let coverageJSON: String
    /// What the copy takes in the store.
    public let storedBytes: Int
}

/// The named points of a connection may not take more than `limit` bytes.
public struct SchemaPointsFull: Error, Equatable, Sendable {
    public let used: Int
    public let needed: Int
    public let limit: Int
}

/// Apart from the tables of the history, which are cleaned up and can be
/// deleted while the connection stays.
extension BerryStore {
    static func createSchemaPoints(_ db: Database) throws {
        // The copy stands last, as in `schema_baseline`: a list then does not
        // read the pages it takes.
        try db.create(table: "schema_point") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().indexed().references("connection_profile", onDelete: .cascade)
            t.column("name", .text).notNull()
            t.column("note", .text).notNull()
            t.column("takenAt", .datetime).notNull()
            t.column("coverageJSON", .text).notNull()
            t.column("storedBytes", .integer).notNull()
            t.column("copy", .blob).notNull()
        }
    }

    /// The latest first.
    public func schemaPoints(profileID: UUID) throws -> [SchemaPointRecord] {
        try read { db in
            try SchemaPointRecord.fetchAll(db, sql: """
                SELECT id, profileID, name, note, takenAt, coverageJSON, storedBytes FROM schema_point
                WHERE profileID = ? ORDER BY takenAt DESC, rowid DESC
                """, arguments: [profileID])
        }
    }

    /// Nil when the point was deleted.
    public func schemaPointCopy(id: UUID) throws -> String? {
        try read { try StoredDefinition.fetchOne($0, sql: "SELECT copy FROM schema_point WHERE id = ?", arguments: [id])?.text }
    }

    /// Throws `SchemaPointsFull` and stores nothing when the points of the
    /// connection would take more than `limit` bytes with this one.
    public func addSchemaPoint(
        profileID: UUID, name: String, note: String, takenAt: Date, coverageJSON: String, copy: String, limit: Int
    ) throws -> SchemaPointRecord {
        // Compressed before the transaction, which other writers wait for.
        let stored = StoredDefinition(text: copy).databaseValue
        let size = switch stored.storage {
        case let .blob(data): data.count
        case let .string(text): text.utf8.count
        case .null, .int64, .double: 0
        }
        let point = SchemaPointRecord(
            id: UUID(), profileID: profileID, name: name, note: note, takenAt: takenAt, coverageJSON: coverageJSON, storedBytes: size
        )
        try write { db in
            let used = try Int.fetchOne(
                db, sql: "SELECT COALESCE(SUM(storedBytes), 0) FROM schema_point WHERE profileID = ?", arguments: [profileID]
            ) ?? 0
            guard used + size <= limit else { throw SchemaPointsFull(used: used, needed: size, limit: limit) }
            try db.execute(sql: """
                INSERT INTO schema_point (id, profileID, name, note, takenAt, coverageJSON, storedBytes, copy)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [point.id, profileID, name, note, takenAt, coverageJSON, size, stored])
        }
        return point
    }

    /// Returns false when the point was deleted.
    public func updateSchemaPoint(id: UUID, name: String, note: String) throws -> Bool {
        try write { db in
            try db.execute(sql: "UPDATE schema_point SET name = ?, note = ? WHERE id = ?", arguments: [name, note, id])
            return db.changesCount > 0
        }
    }

    public func deleteSchemaPoint(id: UUID) throws {
        try write { try $0.execute(sql: "DELETE FROM schema_point WHERE id = ?", arguments: [id]) }
    }
}
