import BerryDriverKit

/// What the catalog says about a table that taking a save back depends on.
public struct UndoFacts: Sendable {
    /// The table's keys and those that refer to it.
    let keys: [ForeignKeyConstraint]
    let table: TableRef
    let triggers: [TableTrigger]
    let rules: TableInsertRules

    init(
        table: TableRef, keys: [ForeignKeyConstraint] = [], triggers: [TableTrigger] = [],
        rules: TableInsertRules = TableInsertRules()
    ) {
        self.table = table
        self.keys = keys
        self.triggers = triggers
        self.rules = rules
    }

    /// The names of the triggers that ran for a row of this kind.
    func triggers(on kind: LastSave.Kind) -> [String] {
        let event: TableTrigger.Event = switch kind {
        case .changed: .update
        case .added: .insert
        case .deleted: .delete
        }
        return triggers.filter { $0.events.contains(event) }.map(\.name)
    }

    private var incoming: [ForeignKeyConstraint] { keys.filter { $0.isEnforced != false && isTable($0.target) } }

    private func isTable(_ ref: TableRef) -> Bool {
        guard ref.name.caseInsensitiveCompare(table.name) == .orderedSame else { return false }
        guard let schema = table.database, let other = ref.database else { return true }
        return schema == other
    }

    /// The tables whose references a change of `columns` sets to NULL or a
    /// default. One that follows the change follows it back too.
    func keysChanged(by columns: [String]) -> [String] {
        let changed = Set(columns.map { $0.lowercased() })
        let hit = incoming.filter { key in
            guard key.onUpdate == .setNull || key.onUpdate == .setDefault else { return false }
            return key.pairs.contains { pair in pair.referencedColumn.map { changed.contains($0.lowercased()) } ?? true }
        }
        return hit.map(\.source.name).withoutRepeats
    }

    /// The tables with rows that refer to each of `rows`, for those that have
    /// any. With `thatFollow` only those the server deletes or changes along
    /// with the row.
    func referring(
        to rows: [Int: SavedRowReader.Row], thatFollow: Bool, on session: Session
    ) async throws -> [Int: [String]] {
        guard !rows.isEmpty else { return [:] }
        var names: [Int: [String]] = [:]
        for key in incoming {
            if thatFollow, key.onDelete == .noAction || key.onDelete == .restrict { continue }
            var wanted: [Int: [BerryValue]] = [:]
            for (index, row) in rows {
                let values = key.pairs.map { pair in pair.referencedColumn.flatMap(row.value(of:)) }
                // One with a NULL refers to nothing. One whose column is not
                // known is taken for a reference.
                if values.contains(where: { $0?.isNull == true }) { continue }
                let known = values.compactMap(\.self)
                if known.count == values.count { wanted[index] = known } else { names[index, default: []].append(key.source.name) }
            }
            for index in try await Self.found(wanted, in: key.pairs.map(\.column), of: key.source, on: session) {
                names[index, default: []].append(key.source.name)
            }
        }
        return names.mapValues(\.withoutRepeats)
    }

    /// The tables without the row that each of `rows` refers to, for those
    /// that miss any. A row of the same table can come back with it.
    func missing(for rows: [Int: SavedRowReader.Row], on session: Session) async throws -> [Int: [String]] {
        guard !rows.isEmpty else { return [:] }
        var names: [Int: [String]] = [:]
        for key in keys where key.isEnforced != false && isTable(key.source) && !isTable(key.target) {
            let columns = key.pairs.compactMap(\.referencedColumn)
            guard columns.count == key.pairs.count else { continue }
            var wanted: [Int: [BerryValue]] = [:]
            for (index, row) in rows {
                let values = key.pairs.compactMap { row.value(of: $0.column) }
                if values.count == columns.count, !values.contains(where: \.isNull) { wanted[index] = values }
            }
            let found = try await Self.found(wanted, in: columns, of: key.target, on: session)
            for index in wanted.keys where !found.contains(index) { names[index, default: []].append(key.target.name) }
        }
        return names.mapValues(\.withoutRepeats)
    }

    /// Which of `wanted` a row of `table` has in `columns`.
    private static func found(
        _ wanted: [Int: [BerryValue]], in columns: [String], of table: TableRef, on session: Session
    ) async throws -> Set<Int> {
        let dialect = session.dialect
        let list = columns.map(dialect.quoteIdentifier).joined(separator: ", ")
        let other = ChangeSet(table: table, pkColumns: columns)
        let rows = wanted.sorted { $0.key < $1.key }
        var found: Set<Int> = []
        for start in stride(from: 0, to: rows.count, by: SavedRowReader.keysPerStatement) {
            let chunk = rows[start..<min(start + SavedRowReader.keysPerStatement, rows.count)]
            let conditions = chunk.map { row in
                let key = Dictionary(zip(columns, row.value)) { first, _ in first }
                return "(\(other.whereClause(pk: key, dialect: dialect)))"
            }
            let sql = "SELECT DISTINCT \(list) FROM \(dialect.qualifiedName(of: table)) WHERE "
                + conditions.joined(separator: " OR ")
            for row in try await SavedRowReader.rows(of: sql, on: session) {
                let values = row.values.map(SavedRowReader.comparable)
                let same = chunk.filter { $0.value.map(SavedRowReader.comparable) == values }.map(\.key)
                // A collation can take two texts for one, and then it may be
                // any of them.
                found.formUnion(same.isEmpty ? chunk.map(\.key) : same)
            }
        }
        return found
    }
}

extension [String] {
    fileprivate var withoutRepeats: [String] {
        var seen: Set<String> = []
        return filter { seen.insert($0).inserted }
    }
}

extension SchemaCatalog {
    /// Nil when the catalog does not say all of it.
    public func undoFacts(of table: TableRef) async -> UndoFacts? {
        // It has neither triggers nor foreign keys.
        if driver == .dynamodb { return UndoFacts(table: table) }
        return try? await read(table.catalog) { introspector -> UndoFacts? in
            guard let triggers = introspector as? any TableTriggerReading, let dump = introspector as? any SchemaDumping
            else { return nil }
            let keys = try await introspector.foreignKeyConstraints(.touching([TableRef(database: table.database, name: table.name)]))
            return UndoFacts(
                table: table, keys: keys, triggers: try await triggers.triggers(of: table),
                rules: try await dump.insertRules(for: table)
            )
        }
    }
}
