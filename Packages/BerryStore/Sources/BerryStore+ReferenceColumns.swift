import BerryDriverKit
import Foundation
import GRDB

/// The columns of a referenced table that the user chose to see beside its
/// key, for each connection and table.
extension BerryStore {
    /// Nil while none were chosen.
    public func referenceColumns(profileID: UUID, of table: TableRef) throws -> [String]? {
        let columns = try read { db in
            try String.fetchOne(
                db, sql: """
                    SELECT columnsJSON FROM reference_columns
                    WHERE profileID = ? AND catalogName = ? AND schemaName = ? AND tableName = ?
                    """,
                arguments: [profileID, table.catalog ?? "", table.database ?? "", table.name]
            )
        }
        return try columns.map { try JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }

    /// Throws for a connection that is not saved.
    public func setReferenceColumns(_ columns: [String], profileID: UUID, of table: TableRef) throws {
        let json = String(decoding: try JSONEncoder().encode(columns), as: UTF8.self)
        try write { db in
            try db.execute(
                sql: """
                    INSERT INTO reference_columns (profileID, catalogName, schemaName, tableName, columnsJSON) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (profileID, catalogName, schemaName, tableName) DO UPDATE SET columnsJSON = excluded.columnsJSON
                    """,
                arguments: [profileID, table.catalog ?? "", table.database ?? "", table.name, json]
            )
        }
    }

    static func createReferenceColumns(_ db: Database) throws {
        try db.create(table: "reference_columns") { t in
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            // Empty where the engine has none.
            t.column("catalogName", .text).notNull()
            t.column("schemaName", .text).notNull()
            t.column("tableName", .text).notNull()
            t.column("columnsJSON", .text).notNull()
            t.primaryKey(["profileID", "catalogName", "schemaName", "tableName"])
        }
    }
}
