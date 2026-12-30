import BerryDriverKit
import Foundation
import GRDB

/// One number that was read from the rows of a table, and how it is known. The
/// store does not know the measures or the shape of the evidence, so those of
/// a later version are kept as they are.
///
/// `catalog`, `schema`, `column` and `target` are nil where there is none and
/// are stored as `''`, for the reason given at `SchemaObjectRecord`. Raw SQL
/// must compare with `''`, never with `IS NULL`.
public struct MeasurementRecord: Codable, FetchableRecord, Sendable, Equatable {
    public var profileID: UUID
    /// Nil where the names carry the database, as on MySQL, and for a file.
    public var catalog: String? {
        get { SchemaNamespace.read(storedCatalog) }
        set { storedCatalog = SchemaNamespace.stored(newValue) }
    }
    private var storedCatalog: String
    /// `ConnectionProfile.placeFingerprint(database:)` of the connection as it
    /// was opened for the reading.
    public var placeFingerprint: String
    public var schema: String? {
        get { SchemaNamespace.read(storedSchema) }
        set { storedSchema = SchemaNamespace.stored(newValue) }
    }
    private var storedSchema: String
    public var table: String
    /// Nil for the table itself, and for a column of SQLite whose name is
    /// empty. `measure` tells the two apart.
    public var column: String? {
        get { SchemaNamespace.read(storedColumn) }
        set { storedColumn = SchemaNamespace.stored(newValue) }
    }
    private var storedColumn: String
    /// An open word, so that one of a later version is kept.
    public var measure: String
    /// The parent whose keys were looked for, as its text in an annotation.
    public var target: String? {
        get { SchemaNamespace.read(storedTarget) }
        set { storedTarget = SchemaNamespace.stored(newValue) }
    }
    private var storedTarget: String
    /// Whether the number is of every row. One of a part is kept beside it.
    public var isWhole: Bool
    /// When the reading ended. Nil when it is not known.
    public var readAt: Date?
    /// Nil when there is no number, which is not 0. The evidence says why.
    public var value: Int64?
    /// `Evidence` as JSON, without anything of a row.
    public var evidenceJSON: String
    /// Of the columns and keys, to tell that the table has changed.
    public var tableMark: String?

    public init(
        profileID: UUID, catalog: String? = nil, placeFingerprint: String, schema: String? = nil, table: String, column: String? = nil,
        measure: String, target: String? = nil, isWhole: Bool, readAt: Date? = nil, value: Int64? = nil, evidenceJSON: String,
        tableMark: String? = nil
    ) {
        self.profileID = profileID
        self.storedCatalog = SchemaNamespace.stored(catalog)
        self.placeFingerprint = placeFingerprint
        self.storedSchema = SchemaNamespace.stored(schema)
        self.table = table
        self.storedColumn = SchemaNamespace.stored(column)
        self.measure = measure
        self.storedTarget = SchemaNamespace.stored(target)
        self.isWhole = isWhole
        self.readAt = readAt
        self.value = value
        self.evidenceJSON = evidenceJSON
        self.tableMark = tableMark
    }

    private enum CodingKeys: String, CodingKey {
        case profileID, storedCatalog = "catalog", placeFingerprint = "place", storedSchema = "database", table = "name"
        case storedColumn = "column", measure, storedTarget = "target", isWhole, readAt, value, evidenceJSON, tableMark
    }

    /// What tells it from every other number but `isWhole`, in the order of
    /// `BerryStore.measurementSubject`.
    fileprivate var subject: [(any DatabaseValueConvertible)?] {
        [profileID, placeFingerprint, storedCatalog, storedSchema, table, storedColumn, measure, storedTarget]
    }
}

extension BerryStore {
    static func createMeasurements(_ db: Database) throws {
        try db.create(table: "measurement") { t in
            t.column("profileID", .blob).notNull().references("connection_profile", onDelete: .cascade)
            t.column("place", .text).notNull()
            t.column("catalog", .text).notNull()
            t.column("database", .text).notNull()
            t.column("name", .text).notNull()
            t.column("column", .text).notNull()
            t.column("measure", .text).notNull()
            t.column("target", .text).notNull()
            t.column("isWhole", .boolean).notNull()
            t.column("readAt", .datetime)
            t.column("value", .integer)
            t.column("evidenceJSON", .text).notNull()
            t.column("tableMark", .text)
        }
        // It also serves every read here and the deletion of a connection. An
        // index can be replaced later, a constraint of the table cannot.
        try db.execute(sql: """
            CREATE UNIQUE INDEX measurement_subject
            ON measurement (profileID, place, catalog, database, name, "column", measure, target, isWhole)
            """)
    }

    private static let measurementSubject = """
        profileID = ? AND place = ? AND catalog = ? AND database = ? AND name = ? AND "column" = ? AND measure = ? AND target = ?
        """

    /// Keeps each number as the last one of its table, column and measure. One
    /// of a part never takes the place of one of the whole table, which ends
    /// those of a part that are older. A reading that found no number leaves
    /// the number of another one, whichever is saved first.
    ///
    /// A connection that is not saved keeps none.
    ///
    /// - Returns: whether one of them has a place here, on a saved connection.
    @discardableResult
    public func saveMeasurements(_ records: [MeasurementRecord]) throws -> Bool {
        guard !records.isEmpty else { return false }
        return try write { db -> Bool in
            let saved = try UUID.fetchSet(db, sql: "SELECT id FROM connection_profile")
            // A number that was read while the clock was ahead would refuse
            // every later one until then. When it was read is not known.
            let forgetTimeAhead = try db.cachedStatement(sql: """
                UPDATE measurement SET readAt = NULL WHERE \(Self.measurementSubject) AND readAt > ?
                """)
            let now = Date()
            // Of two windows that read at once, the one that read first can
            // come last.
            let save = try db.cachedStatement(sql: """
                INSERT INTO measurement
                    (profileID, place, catalog, database, name, "column", measure, target, isWhole, readAt, value, evidenceJSON, tableMark)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (profileID, place, catalog, database, name, "column", measure, target, isWhole) DO UPDATE SET
                    readAt = excluded.readAt, value = excluded.value, evidenceJSON = excluded.evidenceJSON, tableMark = excluded.tableMark
                WHERE CASE
                    WHEN measurement.value IS NULL AND excluded.value IS NOT NULL THEN 1
                    WHEN measurement.value IS NOT NULL AND excluded.value IS NULL THEN 0
                    ELSE measurement.readAt IS NULL OR excluded.readAt >= measurement.readAt
                END
                """)
            let deleteOlderParts = try db.cachedStatement(sql: """
                DELETE FROM measurement WHERE \(Self.measurementSubject) AND isWhole = 0
                    AND COALESCE(readAt, '') <= (SELECT readAt FROM measurement WHERE \(Self.measurementSubject) AND isWhole = 1)
                """)
            for record in records where saved.contains(record.profileID) {
                let rest: [(any DatabaseValueConvertible)?] = [
                    record.isWhole, record.readAt, record.value, record.evidenceJSON, record.tableMark,
                ]
                try forgetTimeAhead.execute(arguments: StatementArguments(record.subject + [now]))
                try save.execute(arguments: StatementArguments(record.subject + rest))
                try deleteOlderParts.execute(arguments: StatementArguments(record.subject + record.subject))
            }
            return records.contains { saved.contains($0.profileID) }
        }
    }

    /// Those of one database at one place, of every table or of `table` alone.
    /// A number of the whole table comes before one of a part. Names are
    /// compared as they are written.
    public func measurements(
        profileID: UUID, catalog: String?, placeFingerprint: String, table: TableRef? = nil
    ) throws -> [MeasurementRecord] {
        let owner = Self.measurementOwner(profileID, catalog, placeFingerprint, table)
        return try read { db in
            try MeasurementRecord.fetchAll(db, sql: """
                SELECT * FROM measurement WHERE \(owner.condition)
                ORDER BY database, name, "column", measure, target, isWhole DESC
                """, arguments: owner.arguments)
        }
    }

    /// Those of one database at one place, of every table or of `table` alone.
    /// All of a connection go with its stored schema and with itself.
    func deleteMeasurements(profileID: UUID, catalog: String?, placeFingerprint: String, table: TableRef? = nil) throws {
        let owner = Self.measurementOwner(profileID, catalog, placeFingerprint, table)
        try write { try $0.execute(sql: "DELETE FROM measurement WHERE \(owner.condition)", arguments: owner.arguments) }
    }

    private static func measurementOwner(
        _ profileID: UUID, _ catalog: String?, _ placeFingerprint: String, _ table: TableRef?
    ) -> (condition: String, arguments: StatementArguments) {
        var condition = "profileID = ? AND place = ? AND catalog = ?"
        var arguments: [(any DatabaseValueConvertible)?] = [profileID, placeFingerprint, SchemaNamespace.stored(catalog)]
        if let table {
            condition += " AND database = ? AND name = ?"
            arguments += [SchemaNamespace.stored(table.database), table.name]
        }
        return (condition, StatementArguments(arguments))
    }
}
