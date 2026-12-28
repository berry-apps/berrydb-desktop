import BerryDriverKit
import BerryStore
import Foundation

/// Reads one side of a comparison from the recorded history of a connection
/// instead of its server. It opens no connection.
public struct RecordedSchemaReader: Sendable {
    public enum Refusal: Error, Equatable {
        /// No schema of the connection was ever recorded.
        case nothingRecorded
        /// Before the first recording, or in a time whose details were
        /// deleted.
        case tooEarly(earliest: Date)
        /// Schemas that were not recorded at that date, or not all the time
        /// since.
        case schemasNotRecorded([String])
        /// The engine has no rules that can be read, and so no comparison.
        case engineNotCompared
        /// The pass at that date stopped before it had read everything.
        case checkNotFinished
        /// Facts of so many tables and views of that date are not stored.
        case notAllStored(Int)
        /// Fewer schemas were chosen since then, which deletes the others.
        case schemasDeleted
    }

    private let store: BerryStore

    public init(store: BerryStore) { self.store = store }

    /// The dates that can be asked for, or nil when nothing was recorded.
    public func span(profileID: UUID) throws -> RecordedSchemaSpan? { try store.recordedSchemaSpan(profileID: profileID) }

    /// The schema as it was at `date`. A date after the last check gives the
    /// state of that check, and `readAt` says so.
    ///
    /// - Parameter counterpart: the engine of the other side. The history
    ///   knows the driver of the connection alone until a pass has recorded
    ///   the version of the server, and MySQL and MariaDB share one.
    public func read(
        profileID: UUID, driver: DriverID, at date: Date, schemas: [String]?, counterpart: SchemaSnapshot.Engine? = nil
    ) throws -> SchemaSnapshot {
        guard let recorded = try store.recordedSchema(profileID: profileID, asOf: date) else { throw Refusal.nothingRecorded }
        guard let rows = recorded.rows else { throw Refusal.tooEarly(earliest: recorded.span.from) }
        return try snapshot(of: rows, asOf: recorded.asOf, driver: driver, schemas: schemas, counterpart: counterpart)
    }

    /// The schema as the pass at `date` found it, for a copy that is kept. It
    /// is refused where `read` leaves out what is not stored any more, since
    /// the copy would lack it for good.
    public func readWhole(profileID: UUID, driver: DriverID, at date: Date) throws -> SchemaSnapshot {
        guard let recorded = try store.recordedSchema(profileID: profileID, asOf: date) else { throw Refusal.nothingRecorded }
        guard let rows = recorded.rows else { throw Refusal.tooEarly(earliest: recorded.span.from) }
        // After a pass that stopped, the state of the check before it is
        // returned, or a part of the changes that the next one found.
        guard recorded.asOf == date, rows.unchecked == nil else { throw Refusal.checkNotFinished }
        // The present scope comes first, then the one of that date.
        if let left = Self.covered(rows.scopes), rows.scopes.count > 1 {
            guard let then = Self.covered([rows.scopes[1]]), Set(then).isSubset(of: left) else { throw Refusal.schemasDeleted }
        }
        let snapshot = try snapshot(of: rows, asOf: date, driver: driver, schemas: nil, counterpart: nil)
        // The type of a generated column on SQLite is never recorded.
        let lacking = snapshot.objects.filter { !$0.unrecorded.subtracting(["generated_type"]).isEmpty }.count
        guard lacking == 0 else { throw Refusal.notAllStored(lacking) }
        return snapshot
    }

    /// The schema as the last whole pass left it, at a cost that does not grow
    /// with the history.
    public func latest(profileID: UUID, driver: DriverID, counterpart: SchemaSnapshot.Engine? = nil) throws -> SchemaSnapshot {
        guard let recorded = try store.currentRecordedSchema(profileID: profileID), let rows = recorded.rows else {
            throw Refusal.nothingRecorded
        }
        return try snapshot(of: rows, asOf: recorded.asOf, driver: driver, schemas: nil, counterpart: counterpart)
    }

    private func snapshot(
        of rows: RecordedSchemaRows, asOf date: Date, driver: DriverID, schemas: [String]?, counterpart: SchemaSnapshot.Engine?
    ) throws -> SchemaSnapshot {
        let facts = rows.facts.flatMap(CatalogFacts.init(json:))
        let latest = rows.latestFacts.flatMap(CatalogFacts.init(json:))
        let known = facts?.version ?? latest?.version
        guard var engine = SchemaSnapshot.Engine(driver: driver, version: known ?? "") else { throw Refusal.engineNotCompared }
        if known == nil, engine.schemaIsDatabase, let counterpart, counterpart.schemaIsDatabase { engine = counterpart }

        let covered = Self.covered(rows.scopes) ?? (engine.schemaIsDatabase ? latest?.database.map { [$0] } : nil)
        if let schemas, let covered {
            let missing = schemas.filter { !covered.contains($0) }
            guard missing.isEmpty else { throw Refusal.schemasNotRecorded(missing) }
        }
        let objects = try describe(rows, engine: engine, schemas: schemas ?? covered)
        // The database a name belongs to does not depend on the time, and
        // texts of SQL Server cannot be compared without it.
        let told = facts ?? latest.map { CatalogFacts(database: $0.database, collation: nil, seesEverything: false) }
        var snapshot = SchemaSnapshot(
            engine: engine, version: facts?.version ?? "", readAt: date,
            schemas: schemas ?? Set(objects.compactMap(\.key.database)).sorted(), objects: objects, facts: told
        )
        snapshot.origin = .history
        snapshot.limitedTo = schemas ?? covered
        snapshot.unchecked = rows.unchecked
        return snapshot
    }

    /// The schemas that every scope since then has, or nil for all.
    private static func covered(_ scopes: [String?]) -> [String]? {
        let lists = scopes.compactMap { $0 }.map { (try? JSONDecoder().decode([String].self, from: Data($0.utf8))) ?? [] }
        guard let first = lists.first else { return nil }
        return lists.dropFirst().reduce(Set(first)) { $0.intersection($1) }.sorted()
    }

    private func describe(
        _ rows: RecordedSchemaRows, engine: SchemaSnapshot.Engine, schemas: [String]?
    ) throws -> [SchemaSnapshot.Object] {
        var texts: [SchemaObjectKey: String] = [:]
        for rule in rows.rules { texts[SchemaObjectKey(database: rule.database, name: rule.name, kind: rule.kind)] = rule.rules }
        let relations = Dictionary(grouping: rows.relations) { TableRef(database: $0.srcDatabase, name: $0.srcName) }
        let chosen = schemas.map(Set.init)
        var objects: [SchemaSnapshot.Object] = []
        for row in rows.objects {
            try Task.checkCancellation()
            if let chosen, let schema = row.database, !chosen.contains(schema) { continue }
            // A harvest lists them, and the reader of a server leaves them out.
            if engine == .sqlserver, SchemaSnapshotReader.isUnnamedHistory(row.name) { continue }
            let key = SchemaObjectKey(database: row.database, name: row.name, kind: row.kind)
            guard let listed = GraphReader.definition(of: row)?.withoutPasswords() else {
                objects.append(SchemaSnapshot.Object(key: key, definition: nil, rules: nil, unread: .noAnswer))
                continue
            }
            // As the other side is read. What an earlier version stored can have
            // a comment as it was written.
            let known = texts[key].flatMap(TableRules.init(json:))?.withoutPasswords()
            let definition = known.map { listed.taking(typesOf: $0.columns) } ?? listed
            var unrecorded = Self.missing(in: definition, of: row, engine: engine)
            var rules: TableRules
            if let known {
                rules = known
                rules.dropTypes()
                // SQLite gives the type of such a column with its expression,
                // and the history keeps the expression alone.
                if engine == .sqlite, known.columns.contains(where: { $0.expression != nil }) { unrecorded.insert("generated_type") }
            } else {
                let keys = Self.keys(relations[TableRef(database: row.database, name: row.name)] ?? [])
                rules = TableRules(foreignKeys: keys ?? [])
                unrecorded.formUnion(["indexes", "columns", "options"])
                // A view has neither constraints nor foreign keys.
                let isView = row.kind == SchemaObjectKind.view.rawValue
                unrecorded.formUnion(isView ? ["view_text"] : ["constraints", keys == nil ? "foreign_keys" : "key_rules"])
            }
            var object = SchemaSnapshot.Object(key: key, definition: definition, rules: rules)
            object.unrecorded = unrecorded
            if definition != listed { object.listed = listed }
            objects.append(object)
        }
        return objects
    }

    /// Whether the recorded type of a SQL Server column says all of it. Of a
    /// type with a length or a precision, and of a type of the database, the
    /// rules have the whole text, with a parenthesis or a schema; without it
    /// only the name was recorded.
    public static func isWholeType(_ type: String) -> Bool {
        type.contains(where: { "([.".contains($0) }) || wholeTypes.contains(type.lowercased())
    }

    /// The types of SQL Server whose name says all of them
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/data-types-transact-sql).
    private static let wholeTypes: Set<String> = [
        "bigint", "bit", "date", "datetime", "float", "geography", "geometry", "hierarchyid", "image", "int", "json", "money", "ntext",
        "real", "smalldatetime", "smallint", "smallmoney", "sql_variant", "sysname", "text", "timestamp", "tinyint", "uniqueidentifier", "xml",
    ]

    private static func missing(
        in definition: SchemaDefinition, of row: SchemaObjectRecord, engine: SchemaSnapshot.Engine
    ) -> Set<String> {
        var missing: Set<String> = []
        // The first graph kept the columns in no order and without defaults.
        // Its versions belong to no pass.
        if row.changeID == nil, row.previousID == nil, row.fingerprint == nil { missing.formUnion(["default", "column_order"]) }
        if engine == .sqlserver, !definition.columns.allSatisfy({ isWholeType($0.type) }) { missing.insert("type_length") }
        return missing
    }

    /// The foreign keys of one table, or nil when the rows are of the first
    /// graph, which did not say which pairs of columns belong to one key.
    private static func keys(_ rows: [SchemaRelationRecord]) -> [TableRules.ForeignKey]? {
        guard rows.allSatisfy({ !$0.keyID.isEmpty && !$0.keyID.hasPrefix("name:") }) else { return nil }
        let groups = Dictionary(grouping: rows, by: \.keyID).sorted { $0.key < $1.key }
        return groups.enumerated().compactMap { ordinal, group in
            let pairs = group.value.sorted { $0.position < $1.position }
            guard let first = pairs.first else { return nil }
            return TableRules.ForeignKey(ForeignKeyConstraint(
                source: TableRef(database: first.srcDatabase, name: first.srcName),
                target: TableRef(database: first.dstDatabase, name: first.dstName), name: first.constraintName, ordinal: ordinal,
                pairs: pairs.map { ForeignKeyConstraint.Pair(column: $0.srcColumn, referencedColumn: $0.dstColumn) },
                isEnforced: nil, isValidated: nil
            ))
        }
    }
}

extension TableRules {
    /// Puts the types of `ColumnTypeReading` in, in the order of the table.
    mutating func take(typesOf typed: [Column]) {
        let own = Dictionary(columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let names = Set(typed.map(\.name))
        let all = typed.map { type -> Column in
            var column = own[type.name] ?? Column(name: type.name)
            column.exactType = type.exactType
            return column
        }
        columns = all.filter { !$0.isPlain } + columns.filter { !names.contains($0.name) }
    }

    /// A comparison takes the types from the definition, so they are not
    /// compared twice.
    fileprivate mutating func dropTypes() {
        for place in columns.indices { columns[place].exactType = nil }
        columns.removeAll(where: \.isPlain)
    }
}

extension SchemaDefinition {
    fileprivate func taking(typesOf typed: [TableRules.Column]) -> SchemaDefinition {
        let types = Dictionary(typed.compactMap { column in column.exactType.map { (column.name, $0) } }, uniquingKeysWith: { first, _ in first })
        guard !types.isEmpty else { return self }
        let whole = columns.map { column in
            Column(
                name: column.name, type: types[column.name] ?? column.type, nullable: column.nullable, defaultValue: column.defaultValue,
                primaryKey: column.primaryKey
            )
        }
        return SchemaDefinition(columns: whole, indexes: indexes)
    }
}

extension CatalogFacts {
    /// With sorted keys, so equal facts are equal texts.
    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    init?(json: String) {
        guard let facts = try? JSONDecoder().decode(CatalogFacts.self, from: Data(json.utf8)) else { return nil }
        self = facts
    }
}
