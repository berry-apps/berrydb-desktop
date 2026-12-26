import Foundation
import GRDB

/// A comparison of the schemas of two connections to run again: its sides and
/// what a person decided about it, not its result.
public struct SavedSchemaComparison: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var sourceProfileID: UUID
    public var targetProfileID: UUID
    /// The schemas, ignored differences and renames, as the comparison
    /// encodes them.
    public var settingsJSON: String
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), name: String, sourceProfileID: UUID, targetProfileID: UUID, settingsJSON: String, updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.sourceProfileID = sourceProfileID
        self.targetProfileID = targetProfileID
        self.settingsJSON = settingsJSON
        self.updatedAt = updatedAt
    }
}

extension SavedSchemaComparison: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "schema_comparison"
}

extension BerryStore {
    /// By name. Those of a deleted connection were deleted with it.
    public func savedSchemaComparisons() throws -> [SavedSchemaComparison] {
        try read { db in
            try SavedSchemaComparison.order(Column("name").collating(.nocase).asc, Column("id").asc).fetchAll(db)
        }
    }

    public func save(_ comparison: SavedSchemaComparison) throws {
        try write { db in try comparison.save(db) }
    }

    public func deleteSchemaComparison(id: UUID) throws {
        _ = try write { db in try SavedSchemaComparison.deleteOne(db, key: id) }
    }
}
