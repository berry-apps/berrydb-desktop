import Foundation
import GRDB

/// A diagram that is kept under a name with its connection. Stored locally
/// only, and gone with the connection.
public struct SavedDiagram: Identifiable, Codable, Sendable, Equatable {
    public var id: UUID
    public var profileID: UUID
    public var name: String
    /// The database that its tables are in, for a person to read.
    public var database: String
    /// What is on it, as JSON. The app reads and writes it.
    public var content: Data
    public var updatedAt: Date

    public init(id: UUID = UUID(), profileID: UUID, name: String, database: String, content: Data, updatedAt: Date = Date()) {
        self.id = id
        self.profileID = profileID
        self.name = name
        self.database = database
        self.content = content
        self.updatedAt = updatedAt
    }
}

extension SavedDiagram: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "saved_diagram"
}

/// What a list of the diagrams needs, without what is on them.
public struct SavedDiagramItem: Identifiable, Codable, Sendable, Hashable, FetchableRecord {
    public let id: UUID
    public let name: String
    public let database: String
}

extension BerryStore {
    /// By name, as a person sorts names.
    public func savedDiagrams(profileID: UUID) throws -> [SavedDiagramItem] {
        let items = try read { db in
            try SavedDiagram.select(Column("id"), Column("name"), Column("database"))
                .filter(Column("profileID") == profileID)
                .order(Column("name"), Column("id"))
                .asRequest(of: SavedDiagramItem.self)
                .fetchAll(db)
        }
        return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func savedDiagram(id: UUID) throws -> SavedDiagram? {
        try read { try SavedDiagram.fetchOne($0, key: id) }
    }

    public func addDiagram(_ diagram: SavedDiagram) throws {
        try write { try diagram.insert($0) }
    }

    /// Changes nothing else, and brings no diagram back: a tab can write after
    /// its diagram was renamed or deleted in another window.
    /// - Returns: false when it was deleted.
    @discardableResult
    public func updateDiagram(id: UUID, database: String, content: Data) throws -> Bool {
        try write { db in
            try db.execute(
                sql: "UPDATE saved_diagram SET database = ?, content = ?, updatedAt = ? WHERE id = ?",
                arguments: [database, content, Date(), id]
            )
            return db.changesCount > 0
        }
    }

    public func renameDiagram(id: UUID, to name: String) throws {
        try write { try $0.execute(sql: "UPDATE saved_diagram SET name = ? WHERE id = ?", arguments: [name, id]) }
    }

    public func deleteDiagram(id: UUID) throws {
        _ = try write { try SavedDiagram.deleteOne($0, key: id) }
    }
}
