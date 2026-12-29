import Foundation
import GRDB

/// One text that explains a table, a view or a column, such as its display
/// name. The store does not know the kinds, fields, states and sources, so
/// those of a later version are kept as they are.
///
/// `catalog`, `database` and `column` are nil where there is none and are
/// stored as `''`, for the reason given at `SchemaObjectRecord`. Raw SQL must
/// compare with `''`, never with `IS NULL`.
public struct SchemaAnnotationRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    public static let databaseTableName = "schema_annotation"

    /// Nil until the record is stored.
    public var id: Int64?
    public var profileID: UUID
    /// Nil where the names carry the database, as on MySQL, and for a file.
    public var catalog: String? {
        get { SchemaNamespace.read(storedCatalog) }
        set { storedCatalog = SchemaNamespace.stored(newValue) }
    }
    private var storedCatalog: String
    public var database: String? {
        get { SchemaNamespace.read(storedDatabase) }
        set { storedDatabase = SchemaNamespace.stored(newValue) }
    }
    private var storedDatabase: String
    public var name: String
    public var kind: String
    /// Nil for the object itself. SQLite allows a column whose name is empty;
    /// it can have no entry, since that would be the one of its table.
    public var column: String? {
        get { SchemaNamespace.read(storedColumn) }
        set { storedColumn = SchemaNamespace.stored(newValue) }
    }
    private var storedColumn: String
    public var field: String
    public var value: String
    public var state: String
    public var source: String
    public var author: String?
    public var changedAt: Date
    /// What the person saw, as JSON of the layer above.
    public var seenJSON: String?
    /// What a later version wrote and this one does not know.
    public var moreJSON: String?
    /// `placeFingerprint(database:)` of the connection for `catalog` when the
    /// text was written. The entries follow a connection that is changed to
    /// lead elsewhere, and this tells which of them were written before. The
    /// store fills it in, see `changeSchemaAnnotations`.
    public package(set) var place: String?

    public init(
        id: Int64? = nil, profileID: UUID, catalog: String? = nil, database: String? = nil, name: String, kind: String,
        column: String? = nil, field: String, value: String, state: String, source: String, author: String? = nil, changedAt: Date,
        seenJSON: String? = nil, moreJSON: String? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.storedCatalog = SchemaNamespace.stored(catalog)
        self.storedDatabase = SchemaNamespace.stored(database)
        self.name = name
        self.kind = kind
        self.storedColumn = SchemaNamespace.stored(column)
        self.field = field
        self.value = value
        self.state = state
        self.source = source
        self.author = author
        self.changedAt = changedAt
        self.seenJSON = seenJSON
        self.moreJSON = moreJSON
    }

    private enum CodingKeys: String, CodingKey {
        case id, profileID, storedCatalog = "catalog", storedDatabase = "database", name, kind, storedColumn = "column"
        case field, value, state, source, author, changedAt, seenJSON, moreJSON, place
    }

    /// The date as it is read again: the store keeps milliseconds.
    package static func stored(_ date: Date) -> Date { Date.fromDatabaseValue(date.databaseValue) ?? date }

    /// Whether both are for the same object, column and field of a database.
    fileprivate func hasSubject(of other: SchemaAnnotationRecord) -> Bool {
        database == other.database && name == other.name && kind == other.kind && column == other.column && field == other.field
    }

    /// GRDB binds a text up to its first U+0000, so a name with one would
    /// become the name of another table.
    fileprivate var isCutWhenStored: Bool {
        let optional = [author, seenJSON, moreJSON].compactMap { $0 }
        return ([storedCatalog, storedDatabase, name, kind, storedColumn, field, value, state, source] + optional)
            .contains { $0.utf8.contains(0) }
    }
}

/// Why `changeSchemaAnnotations` wrote nothing.
public enum SchemaAnnotationRefusal: Error, Equatable, Sendable {
    /// Two records have the same ID.
    case repeatedID
    /// The date is outside the years 1 to 9999.
    case date
    /// A text holds U+0000.
    case text
}

/// Apart from the tables of the stored schema: a person wrote these texts, so
/// they stay when the stored schema is deleted or a table is gone.
extension BerryStore {
    static func createSchemaAnnotations(_ db: Database) throws {
        // An ID is never given out again: the list a caller holds can be older
        // than a deletion in another window.
        try db.create(table: "schema_annotation") { t in
            t.autoIncrementedPrimaryKey("id")
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            t.column("catalog", .text).notNull()
            t.column("database", .text).notNull()
            t.column("name", .text).notNull()
            t.column("kind", .text).notNull()
            t.column("column", .text).notNull()
            t.column("field", .text).notNull()
            t.column("value", .text).notNull()
            t.column("state", .text).notNull()
            t.column("source", .text).notNull()
            t.column("author", .text)
            t.column("changedAt", .datetime).notNull()
            t.column("seenJSON", .text)
            t.column("moreJSON", .text)
            t.column("place", .text)
        }
        // One text for each subject of a connection, wherever it led when the
        // text was written. The place is not part of it, so a text that is
        // written for another server replaces the one before.
        //
        // It also serves every read here and the deletion of a connection. An
        // index can be replaced later, a constraint of the table cannot.
        try db.execute(sql: """
            CREATE UNIQUE INDEX schema_annotation_subject
            ON schema_annotation (profileID, catalog, database, name, kind, "column", field)
            """)
    }

    /// Those of one database, by object, column and field. `catalog` is
    /// compared as it is written: pass it as `annotatedCatalogs` has it.
    public func schemaAnnotations(profileID: UUID, catalog: String?) throws -> [SchemaAnnotationRecord] {
        try read { try Self.annotations(profileID: profileID, catalog: catalog, $0) }
    }

    private static func annotations(profileID: UUID, catalog: String?, _ db: Database) throws -> [SchemaAnnotationRecord] {
        try SchemaAnnotationRecord.fetchAll(db, sql: """
            SELECT * FROM schema_annotation WHERE profileID = ? AND catalog = ? ORDER BY database, name, kind, "column", field
            """, arguments: [profileID, SchemaNamespace.stored(catalog)])
    }

    /// Those of one table or view with its columns. Its name is compared as it
    /// is written, like `catalog`: pass it as `annotatedObjects` has it.
    package func schemaAnnotations(profileID: UUID, catalog: String?, of object: SchemaObjectKey) throws -> [SchemaAnnotationRecord] {
        try read { db in
            try SchemaAnnotationRecord.fetchAll(db, sql: """
                SELECT * FROM schema_annotation WHERE profileID = ? AND catalog = ? AND database = ? AND name = ? AND kind = ?
                ORDER BY "column", field
                """, arguments: [
                    profileID, SchemaNamespace.stored(catalog), SchemaNamespace.stored(object.database), object.name, object.kind,
                ])
        }
    }

    /// The tables and views of a database that have entries. The index alone
    /// answers it.
    package func annotatedObjects(profileID: UUID, catalog: String?) throws -> [SchemaObjectKey] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT DISTINCT database, name, kind FROM schema_annotation WHERE profileID = ? AND catalog = ? ORDER BY database, name, kind
                """, arguments: [profileID, SchemaNamespace.stored(catalog)]
            ).map { SchemaObjectKey(database: SchemaNamespace.read($0[0]), name: $0[1], kind: $0[2]) }
        }
    }

    /// The databases of the connection that have entries, with their number.
    public func annotatedCatalogs(profileID: UUID) throws -> [(catalog: String?, count: Int)] {
        try read { db in
            try Row.fetchAll(db, sql: """
                SELECT catalog, COUNT(*) FROM schema_annotation WHERE profileID = ? GROUP BY catalog ORDER BY catalog
                """, arguments: [profileID]
            ).map { (catalog: SchemaNamespace.read($0[0]), count: $0[1]) }
        }
    }

    /// Where the texts of `catalog` are written now: where `opened` leads, the
    /// connection as a window has it open, since the saved one can have been
    /// edited meanwhile. Without a window it is where the saved one leads.
    package func annotationPlace(profileID: UUID, catalog: String?, opened: ConnectionProfile?) throws -> String? {
        try read { try Self.annotationPlace(profileID: profileID, catalog: catalog, opened: opened, $0) }
    }

    private static func annotationPlace(
        profileID: UUID, catalog: String?, opened: ConnectionProfile?, _ db: Database
    ) throws -> String? {
        try (opened ?? ConnectionProfile.fetchOne(db, key: profileID))?.placeFingerprint(database: catalog)
    }

    /// The dates that can be read again: one with a year of five digits would
    /// make every later read of the database throw.
    private static let annotationDates = Date(timeIntervalSince1970: -62_135_596_800)...Date(timeIntervalSince1970: 253_402_300_799)

    /// Reads, decides and writes in one transaction, so that two windows do
    /// not undo each other. `change` gets the entries of the database. Other
    /// writes wait meanwhile, so call it off the main actor.
    ///
    /// What it returns is kept for this connection and this database, whatever
    /// a record names. A record with the ID of one of the entries changes that
    /// entry, which can move to another object. Any other record is new. Other
    /// IDs to delete are passed over.
    ///
    /// Names are compared as they are written. Whether `Orders` and `orders`
    /// are one table depends on the server, so the caller finds the entry by
    /// the rule of the engine and passes its ID.
    ///
    /// Nothing is overwritten that the caller did not name. When two entries
    /// would have the same object, column and field, it throws and writes
    /// nothing. So it does when `change` throws, for every
    /// `SchemaAnnotationRefusal` and for a connection that is not saved.
    ///
    /// - Parameter keepsPlaces: whether each record says itself where its text
    ///   was written, as one that comes back does. Otherwise a text that is new
    ///   or changed gets that of `annotationPlace`.
    /// - Parameter opened: as for `annotationPlace`.
    public func changeSchemaAnnotations<Result>(
        profileID: UUID, catalog: String?, keepsPlaces: Bool = false, opened: ConnectionProfile? = nil,
        _ change: ([SchemaAnnotationRecord]) throws -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Result)
    ) throws -> Result {
        try write { db -> Result in
            let entries = try Self.annotations(profileID: profileID, catalog: catalog, db)
            let (save, delete, result) = try change(entries)
            guard Set(save.compactMap(\.id)).count == save.count(where: { $0.id != nil }) else { throw SchemaAnnotationRefusal.repeatedID }
            guard save.allSatisfy({ Self.annotationDates.contains($0.changedAt) }) else { throw SchemaAnnotationRefusal.date }
            guard !save.contains(where: \.isCutWhenStored) else { throw SchemaAnnotationRefusal.text }

            var kept: [Int64: SchemaAnnotationRecord] = [:]
            for entry in entries { if let id = entry.id { kept[id] = entry } }
            let deletion = try db.cachedStatement(sql: "DELETE FROM schema_annotation WHERE id = ?")
            for id in delete where kept.removeValue(forKey: id) != nil {
                try deletion.execute(arguments: [id])
            }
            let place = try Self.annotationPlace(profileID: profileID, catalog: catalog, opened: opened, db)
            let records = save.map { record -> SchemaAnnotationRecord in
                var record = record
                record.profileID = profileID
                record.catalog = catalog
                let entry = record.id.flatMap { kept[$0] }
                if entry == nil { record.id = nil }
                if keepsPlaces { return record }
                // One that only moves with its table was not written again.
                let isWritten = entry?.value != record.value || entry?.state != record.state || entry?.changedAt != record.changedAt
                record.place = isWritten ? place : entry?.place
                return record
            }
            // SQLite checks the unique index row by row. Entries that move,
            // as after two columns swapped names, all leave first.
            let leaving = try db.cachedStatement(sql: """
                UPDATE schema_annotation SET name = '', "column" = '', field = id WHERE id = ?
                """)
            for record in records {
                guard let id = record.id, let entry = kept[id], !entry.hasSubject(of: record) else { continue }
                try leaving.execute(arguments: [id])
            }
            for record in records {
                if record.id == nil {
                    try record.insert(db)
                } else {
                    try record.update(db)
                }
            }
            return result
        }
    }
}
