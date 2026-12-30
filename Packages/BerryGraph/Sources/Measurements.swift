import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// The numbers that were read from the rows of one database, each with how and
/// when it was read. It opens no connection. The store is read and written on
/// the thread of the caller.
public struct Measurements: Sendable {
    private let store: BerryStore
    private let profileID: UUID
    private let catalog: String?
    private let placeFingerprint: String

    /// - Parameter catalog: as the server writes it, since `TableRef.catalog`
    ///   is compared with it. Nil where the names carry the database, as on
    ///   MySQL, and for a file.
    /// - Parameter placeFingerprint: `ConnectionProfile.placeFingerprint(database:)`
    ///   of the connection as it was opened, so that the numbers of a test
    ///   server do not show as those of another one.
    public init(store: BerryStore, profileID: UUID, catalog: String?, placeFingerprint: String) {
        self.store = store
        self.profileID = profileID
        self.catalog = catalog
        self.placeFingerprint = placeFingerprint
    }

    /// Keeps the numbers of `result`, as `BerryStore.saveMeasurements(_:)`
    /// says. The values of a column and the mark to go on from are data of the
    /// rows and are left out, and so is what could not be read back. Nothing is
    /// kept for a table of another database or for a connection that is not
    /// saved.
    ///
    /// - Parameters:
    ///   - columns: of the table as it was when it was read.
    ///   - marks: of that table and of the one whose keys were looked for, for
    ///     the rows without a match.
    /// - Returns: whether anything was kept.
    @discardableResult
    public func keep(
        _ result: ReadingResult, of reading: TableReading, columns: [ColumnInfo], marks: RelationshipCheck.Marks? = nil
    ) throws -> Bool {
        guard isOfThisDatabase(reading.table) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let mark = Self.mark(of: columns)
        let records = try result.numbers.compactMap { number -> MeasurementRecord? in
            guard let subject = Self.subject(of: number.measure, in: reading.table) else { return nil }
            let evidence = Self.withoutWords(number.evidence)
            let record = MeasurementRecord(
                profileID: profileID, catalog: catalog, placeFingerprint: placeFingerprint, schema: reading.table.database,
                table: reading.table.name, column: subject.column, measure: subject.word.rawValue, target: subject.target,
                isWhole: evidence.count == .exact, readAt: evidence.readAt, value: number.value,
                evidenceJSON: String(decoding: try encoder.encode(evidence), as: UTF8.self),
                tableMark: number.measure.parentKey == nil ? mark : marks?.text
            )
            return Self.measure(of: record, in: reading.table) == nil ? nil : record
        }
        return try store.saveMeasurements(records)
    }

    /// What is known of `table`. A measure can be there twice: of the whole
    /// table, and after it of a part that was read later. What only a later
    /// version of the app can read stays in the store and is left out here.
    /// Empty for a table of another database.
    public func numbers(of table: TableRef) throws -> [ReadingResult.Number] { try kept(of: table).map(\.number) }

    /// A number with what the table was like when it was read.
    public struct Kept: Sendable, Equatable {
        public let number: ReadingResult.Number
        /// `mark(of:)` of the columns at that time, and for the rows without a
        /// match `RelationshipCheck.Marks`. Nil when it is not known.
        public let tableMark: String?
        /// False for one that only the screen has.
        public let isStored: Bool

        public init(number: ReadingResult.Number, tableMark: String?, isStored: Bool = true) {
            self.number = number
            self.tableMark = tableMark
            self.isStored = isStored
        }
    }

    /// The same as `numbers(of:)`, so that a screen can say that the table has
    /// changed since.
    public func kept(of table: TableRef) throws -> [Kept] {
        guard isOfThisDatabase(table) else { return [] }
        let decoder = JSONDecoder()
        return try records(of: table).compactMap { Self.kept($0, of: table, by: decoder) }
    }

    /// What `kept(of:)` gives, for every table of the database that has
    /// numbers, in one read of the store. The tables have no `catalog`, so
    /// look one up by its schema and name alone.
    ///
    /// For relationships use `relationships(in:)`, which puts together the
    /// numbers of one reading. Their `tableMark` is of two tables.
    public func all() throws -> [TableRef: [Kept]] { try Self.byTable(records()) }

    /// Those of `all()` whose rows were compared with the keys of another
    /// table. The others are left out before their evidence is decoded.
    func keptOfRelationships() throws -> [TableRef: [Kept]] {
        let records = try self.records()
        let tables = Set(records.filter { $0.measure == Word.withoutParent.rawValue }.map(Self.table(of:)))
        return Self.byTable(records.filter { tables.contains(Self.table(of: $0)) })
    }

    /// Of every table with nil.
    private func records(of table: TableRef? = nil) throws -> [MeasurementRecord] {
        try store.measurements(profileID: profileID, catalog: catalog, placeFingerprint: placeFingerprint, table: table)
    }

    private static func byTable(_ records: [MeasurementRecord]) -> [TableRef: [Kept]] {
        let decoder = JSONDecoder()
        return records.reduce(into: [:]) { all, record in
            let owner = Self.table(of: record)
            guard let kept = Self.kept(record, of: owner, by: decoder) else { return }
            all[owner, default: []].append(kept)
        }
    }

    private static func table(of record: MeasurementRecord) -> TableRef { TableRef(database: record.schema, name: record.table) }

    private static func kept(_ record: MeasurementRecord, of table: TableRef, by decoder: JSONDecoder) -> Kept? {
        guard let measure = Self.measure(of: record, in: table),
              let evidence = try? decoder.decode(Evidence.self, from: Data(record.evidenceJSON.utf8)) else { return nil }
        return Kept(number: ReadingResult.Number(measure: measure, value: record.value, evidence: evidence), tableMark: record.tableMark)
    }

    /// After a `USE`, a table of the same schema and name can be of another
    /// database.
    private func isOfThisDatabase(_ table: TableRef) -> Bool { table.catalog == nil || table.catalog == catalog }

    // MARK: As the store has them

    /// The raw values stand in the store, so they never change.
    private enum Word: String {
        case rows, filled, longest
        case withoutParent = "without_parent"
    }

    /// Nil for the values of a column, which are not one number.
    private static func subject(of measure: ReadingMeasure, in table: TableRef) -> (word: Word, column: String?, target: String?)? {
        switch measure {
        case .rows: return (.rows, nil, nil)
        case .filled(let column): return (.filled, column, nil)
        case .longest(let column): return (.longest, column, nil)
        case .values: return nil
        case .withoutParent(let key):
            let owner = SchemaObjectKey(database: table.database, name: table.name, kind: SchemaObjectKind.table.rawValue)
            // Its text is part of the key in the store. In another form it
            // would not find the numbers that are there.
            let target = RelationshipTarget(table: key.parent, columns: key.key)
            return (.withoutParent, SchemaAnnotation.Place.referring(key.columns, of: owner).column, target.description)
        }
    }

    private static func measure(of record: MeasurementRecord, in table: TableRef) -> ReadingMeasure? {
        guard let word = Word(rawValue: record.measure) else { return nil }
        // SQLite allows a column whose name is empty.
        let column = record.column ?? ""
        switch word {
        case .rows: return .rows
        case .filled: return .filled(column)
        case .longest: return .longest(column)
        case .withoutParent:
            guard let target = record.target.flatMap({ RelationshipTarget($0) }) else { return nil }
            var columns = [column]
            if target.columns.count > 1 {
                let kind = SchemaAnnotation.Place.constraintKind
                let object = SchemaObjectKey(database: table.database, name: table.name, kind: kind)
                columns = SchemaAnnotation.Place(object: object, column: column).referringColumns ?? []
            }
            // A column with a comma in its name reads as two.
            guard columns.count == target.columns.count else { return nil }
            // The text does not name the database, which is that of the table.
            let parent = TableRef(database: target.table.database, name: target.table.name, catalog: table.catalog)
            return .withoutParent(ParentKey(columns: columns, parent: parent, key: target.columns))
        }
    }

    /// The words of a server can quote a value of a row. The other two texts
    /// name a right and a setting.
    private static func withoutWords(_ evidence: Evidence) -> Evidence {
        guard let reason = evidence.reason else { return evidence }
        // Without a default, so that a new reason with a text is looked at.
        switch reason {
        case .failed:
            return Evidence(
                count: evidence.count, source: evidence.source, readAt: evidence.readAt, readFrom: evidence.readFrom,
                rowsRead: evidence.rowsRead, sampleKind: evidence.sampleKind, reason: .serverError(code: nil),
                isKeptForADay: evidence.isKeptForADay, refreshCommand: evidence.refreshCommand
            )
        case .missingRight, .serverDoesNotCount, .serverError, .onlyWhenAsked, .readsWholeTable, .tookTooLong, .stopped, .runsView,
             .viewHoldsNoRows, .noStatistics, .notGiven, .engineHasNone, .stoppedByServer, .connectionLost, .cannotCompare, .overLimit,
             .rowsNotChecked, .rowsCheckedInPart, .tableChanged, .unknown:
            return evidence
        }
    }

    /// Of the names and types of the columns and of the primary key. The order
    /// of the columns, a default and whether a column can be NULL say nothing
    /// about what was counted. A type goes without its schema: PostgreSQL
    /// writes that by the search path of the session, so two readings of one
    /// table can give `mood` and `public.mood`.
    public static func mark(of columns: [ColumnInfo]) -> String {
        CatalogChecker.mark(columns.sorted { $0.name < $1.name }.flatMap { column -> [String?] in
            [column.name, SearchPath.withoutSchemas(column.exactType ?? column.declaredType), column.isPrimaryKey ? "key" : nil]
        })
    }

    /// The same mark, of a table or view as the stored schema has it, whose
    /// definition holds the whole types. Nil when its columns were not read,
    /// and where a type has only its name: once its length is read too, it
    /// would look like another one.
    public static func mark(of object: SchemaSnapshot.Object) -> String? {
        let table = CatalogChecker.Table(object)
        guard !table.columns.isEmpty, !table.columns.contains(where: { table.isCut($0.type) }) else { return nil }
        return mark(of: table.columns.map(\.asRead))
    }
}
