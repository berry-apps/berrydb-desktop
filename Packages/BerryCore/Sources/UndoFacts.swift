import BerryDriverKit

/// What the catalog says about a table that taking a save back depends on.
public struct UndoFacts: Sendable {
    /// The table's keys and those that refer to it.
    let keys: [ForeignKeyConstraint]
    let table: TableRef
    let triggers: [TableTrigger]
    let rules: TableInsertRules
    /// Every column, also those that `SELECT *` leaves out: an invisible one
    /// of MySQL (https://dev.mysql.com/doc/refman/8.4/en/invisible-columns.html)
    /// and a hidden one of SQL Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql).
    /// Nil where the rows of a table differ in their columns.
    let columns: [String]?
    let limits: RowLimits

    init(
        table: TableRef, keys: [ForeignKeyConstraint] = [], triggers: [TableTrigger] = [],
        rules: TableInsertRules = TableInsertRules(), columns: [String]? = nil, limits: RowLimits = RowLimits()
    ) {
        self.table = table
        self.keys = keys
        self.triggers = triggers
        self.rules = rules
        self.columns = columns
        self.limits = limits
    }

    /// The permission without which the account can undo no save of the table.
    public var missingPermission: String? { limits.missingPermission }

    /// Whether an undo made from `other` does what it was reviewed for.
    func isSame(as other: UndoFacts) -> Bool {
        Set(keys) == Set(other.keys) && triggers == other.triggers && rules == other.rules
            && columns == other.columns && limits == other.limits
    }

    /// The names of the triggers that run for any of `events`.
    func triggers(on events: Set<TableTrigger.Event>) -> [String] {
        triggers.filter { !$0.events.isDisjoint(with: events) }.map(\.name)
    }

    private var incoming: [ForeignKeyConstraint] { keys.filter { $0.isEnforced != false && isTable($0.target) } }

    /// Whether an account that deletes rows of `table` may not see all that
    /// the server deletes or changes with them.
    private var hidesFollowers: Bool {
        incoming.contains { $0.changesRowsOnDelete && limits.filteredTables.contains($0.source) }
    }

    /// Why the delete of a row can do more than its values tell, whatever row
    /// it is.
    var obstacleToDeleting: LastSave.Obstacle? {
        // The row can be of a table below, with columns that were not read.
        if limits.tablesBelow == .inheriting { return .isInherited }
        let below = limits.keysBelow.filter(\.changesRowsOnDelete)
        if !below.isEmpty { return .isReferencedBelow(below.map(\.source.name).withoutRepeats) }
        return hidesFollowers ? .effectsUnknown : nil
    }

    /// Whether it may not see all rows of `table` itself.
    var hidesRows: Bool { limits.filteredTables.contains(table) }

    /// The columns to write that `row` does not have.
    func columns(missingIn row: [String]) -> [String] {
        let known = Set(row.map { $0.lowercased() })
        return (columns ?? []).filter { !known.contains($0.lowercased()) && !rules.generatedColumns.contains($0) }
    }

    private func isTable(_ ref: TableRef) -> Bool {
        guard ref.name.caseInsensitiveCompare(table.name) == .orderedSame else { return false }
        guard let schema = table.database, let other = ref.database else { return true }
        return schema == other
    }

    /// What a change of `columns` does to the rows that refer to them. Set to
    /// NULL or a default, they are not found again; one that follows the
    /// change follows it back too. MariaDB does not say the action to an
    /// account that may only read the other table.
    ///
    /// `key` are the columns that tell the rows apart, and with them the
    /// partitions
    /// (https://www.postgresql.org/docs/current/ddl-partitioning.html#DDL-PARTITIONING-DECLARATIVE-LIMITATIONS).
    /// A row that changes its partition is deleted and added: other triggers
    /// run, and before PostgreSQL 15 the ON DELETE actions
    /// (https://www.postgresql.org/docs/current/trigger-definition.html,
    /// https://www.postgresql.org/docs/release/15.0/).
    func obstacle(toChanging columns: [String], key: [String]) -> LastSave.Obstacle? {
        let changed = Set(columns.map { $0.lowercased() })
        let hit = incoming.filter { key in
            key.pairs.contains { pair in pair.referencedColumn.map { changed.contains($0.lowercased()) } ?? true }
        }
        let names = hit.filter { $0.onUpdate == .setNull || $0.onUpdate == .setDefault }.map(\.source.name).withoutRepeats
        if !names.isEmpty { return .changedOtherTables(names) }
        let below = limits.keysBelow.filter { !changed.isDisjoint(with: $0.columns.map { $0.lowercased() }) }
        if !below.isEmpty { return .isReferencedBelow(below.map(\.source.name).withoutRepeats) }
        if limits.tablesBelow == .partitions, !changed.isDisjoint(with: key.map { $0.lowercased() }) { return .changesPartition }
        return hit.contains { $0.onUpdate == nil } ? .effectsUnknown : nil
    }

    /// Names of tables by the position of the row they were looked at for.
    struct Related: Sendable {
        var tables: [Int: [String]] = [:]
        /// Those that could not be read. The server checks a foreign key also
        /// for an account that may not read the other table.
        var unread: [Int: [String]] = [:]

        fileprivate var withoutRepeats: Related {
            Related(tables: tables.mapValues(\.withoutRepeats), unread: unread.mapValues(\.withoutRepeats))
        }
    }

    /// The tables with rows that refer to each of `rows`, for those that have
    /// any. With `thatFollow` only those the server deletes or changes along
    /// with the row. With `approval`, that of the statements that follow, no
    /// row comes to refer to them until the transaction ends, provided that
    /// `rows` are locked.
    ///
    /// A table that cannot be read is an error, unless `allowsUnread`.
    func referring(
        to rows: [Int: SavedRowReader.Row], thatFollow: Bool, on session: Session, approval: WriteAuthorization? = nil,
        allowsUnread: Bool = false
    ) async throws -> Related {
        var related = Related()
        guard !rows.isEmpty else { return related }
        for key in incoming {
            if thatFollow, !key.changesRowsOnDelete { continue }
            var wanted: [Int: [BerryValue]] = [:]
            for (index, row) in rows {
                let values = key.pairs.map { pair in pair.referencedColumn.flatMap(row.value(of:)) }
                // One with a NULL refers to nothing. One whose column is not
                // known is taken for a reference.
                if values.contains(where: { $0?.isNull == true }) { continue }
                let known = values.compactMap(\.self)
                if known.count == values.count { wanted[index] = known } else { related.tables[index, default: []].append(key.source.name) }
            }
            do {
                for index in try await Self.found(wanted, in: key.pairs.map(\.column), of: key.source, on: session, approval: approval) {
                    related.tables[index, default: []].append(key.source.name)
                }
            } catch {
                guard allowsUnread, !error.endsTheReads else { throw error }
                for index in wanted.keys { related.unread[index, default: []].append(key.source.name) }
            }
        }
        return related.withoutRepeats
    }

    /// The tables without the row that each of `rows` refers to, for those
    /// that miss any. A row of the same table can come back with it.
    func missing(for rows: [Int: SavedRowReader.Row], on session: Session) async throws -> Related {
        var related = Related()
        guard !rows.isEmpty else { return related }
        for key in keys where key.isEnforced != false && isTable(key.source) && !isTable(key.target) {
            let columns = key.pairs.compactMap(\.referencedColumn)
            guard columns.count == key.pairs.count else { continue }
            var wanted: [Int: [BerryValue]] = [:]
            for (index, row) in rows {
                let values = key.pairs.compactMap { row.value(of: $0.column) }
                if values.count == columns.count, !values.contains(where: \.isNull) { wanted[index] = values }
            }
            do {
                let found = try await Self.found(wanted, in: columns, of: key.target, on: session)
                for index in wanted.keys where !found.contains(index) { related.tables[index, default: []].append(key.target.name) }
            } catch {
                guard !error.endsTheReads else { throw error }
                for index in wanted.keys { related.unread[index, default: []].append(key.target.name) }
            }
        }
        return related.withoutRepeats
    }

    /// Which of `wanted` a row of `table` has in `columns`.
    ///
    /// With `approval` the read sees what others have committed, and keeps
    /// them from adding such a row. A lock on the row referred to does the
    /// latter on PostgreSQL and MySQL, whose foreign key checks lock it too
    /// (https://www.postgresql.org/docs/current/explicit-locking.html#LOCKING-ROWS,
    /// https://dev.mysql.com/doc/refman/8.4/en/innodb-locks-set.html).
    /// - PostgreSQL sees the rows in READ COMMITTED. In a stricter isolation
    ///   it refuses to cascade to a row the transaction cannot see
    ///   (`ri_PerformCheck` in `src/backend/utils/adt/ri_triggers.c`).
    /// - MySQL reads a transaction's snapshot, unless the read locks
    ///   (https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html).
    /// - SQL Server's check only shares the lock of the row referred to, so
    ///   the range of the referring keys is locked instead
    ///   (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table).
    private static func found(
        _ wanted: [Int: [BerryValue]], in columns: [String], of table: TableRef, on session: Session,
        approval: WriteAuthorization? = nil
    ) async throws -> Set<Int> {
        let (hint, end) = switch session.config.driver {
        case .mysql where approval != nil: ("", " LOCK IN SHARE MODE")
        case .sqlserver where approval != nil: (" WITH (HOLDLOCK)", "")
        default: ("", "")
        }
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
            let sql = "SELECT DISTINCT \(list) FROM \(dialect.qualifiedName(of: table))\(hint) WHERE "
                + conditions.joined(separator: " OR ") + end
            for row in try await SavedRowReader.rows(of: sql, on: session, approval: approval) {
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

extension ForeignKeyConstraint {
    /// Of its own table. True when the action is not known.
    fileprivate var changesRowsOnDelete: Bool { onDelete != .noAction && onDelete != .restrict }
}

extension Error {
    /// The user gave up, or the transaction or the connection is gone, so
    /// another read would not tell more.
    var endsTheReads: Bool { self is OpenTransactionLost || isCancellation || isLostConnection }
}

extension [String] {
    fileprivate var withoutRepeats: [String] {
        var seen: Set<String> = []
        return filter { seen.insert($0).inserted }
    }
}

extension SchemaCatalog {
    /// Nil when the catalog does not say all of it within `bound`: a save
    /// waits for the answer. With `missingPermission` the rest is not read.
    public func undoFacts(of table: TableRef, within bound: Duration = .seconds(10)) async -> UndoFacts? {
        // It has neither triggers nor foreign keys.
        if driver == .dynamodb { return UndoFacts(table: table) }
        let facts = try? await boundedResult(within: bound) {
            try await SavedRowReader.guarded(on: self.session) { try await self.readUndoFacts(of: table) }
        }
        return facts ?? nil
    }

    private func readUndoFacts(of table: TableRef) async throws -> UndoFacts? {
        try await read(table.catalog) { introspector -> UndoFacts? in
            guard let triggers = introspector as? any TableTriggerReading, let dump = introspector as? any SchemaDumping
            else { return nil }
            let keys = try await introspector.foreignKeyConstraints(.touching([TableRef(database: table.database, name: table.name)]))
            // Such a key does not say which rows go with a deleted one.
            guard keys.allSatisfy(\.isWhole) else { return nil }
            let named = try await introspector.tableDetail(table).columns.map(\.name)
            guard !named.isEmpty else { return nil }
            let followers = keys.filter(\.changesRowsOnDelete).map(\.source)
            let limits = try await triggers.rowLimits(of: table, followedBy: followers)
            if limits.missingPermission != nil { return UndoFacts(table: table, limits: limits) }
            var rules = try await dump.insertRules(for: table)
            rules.generatedColumns.formUnion(limits.refusedColumns)
            return UndoFacts(
                table: table, keys: keys, triggers: try await triggers.triggers(of: table), rules: rules,
                // SQLite describes a table without its generated columns.
                columns: named + rules.generatedColumns.subtracting(named).sorted(), limits: limits
            )
        }
    }
}
