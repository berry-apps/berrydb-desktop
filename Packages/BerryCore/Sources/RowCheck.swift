import BerryDriverKit
import Foundation

/// Tells whether a statement of a change set did what it was for, inside the
/// save's transaction and before it commits. One changed row is the answer in
/// almost every save and costs nothing more. Any other count is looked into
/// with one read of the row.
struct RowCheck: Sendable {
    enum Finding: Equatable {
        case done
        /// Another client had deleted the row before this save did.
        case wasDeletedBefore
    }

    let changes: ChangeSet
    let session: Session
    /// The approval of the save's statements.
    let authorization: WriteAuthorization

    /// `rows` is what the server reported, nil when it did not say. Throws
    /// `RowConflictError` when the edit was not saved.
    func confirm(_ change: ChangeSet.Change, changedRows rows: Int64?) async throws -> Finding {
        if rows == 1 { return .done }
        switch change {
        case .update(let key, let cells):
            if let rows, rows > 1 { throw conflict(key, .keyNotUnique(rows: Int(rows))) }
            try await confirmUpdate(key, cells, rows: rows)
        case .delete(let key):
            if let rows, rows > 1 { throw conflict(key, .keyNotUnique(rows: Int(rows))) }
            guard try await read(key) == nil else { throw conflict(key, .notDeleted) }
            if rows == 0 { return .wasDeletedBefore }
        case .insert(let values):
            // PostgreSQL reports no row for an INSERT that a trigger put into
            // another table, such as a partition
            // (https://www.postgresql.org/docs/16/ddl-partitioning.html#DDL-PARTITIONING-USING-INHERITANCE).
            let key = SavedRowReader.key(ofInserted: values, in: changes, driver: session.config.driver)
            guard let key, let found = try await read(key), Self.holds(values.map { (column: $0.key, value: $0.value) }, in: found.row)
            else { throw conflict(key, .notInserted) }
        }
        return .done
    }

    private func confirmUpdate(_ key: ChangeSet.RowKey, _ cells: [ChangeSet.Cell], rows: Int64?) async throws {
        let sent = cells.map { (column: $0.column, value: $0.value) }
        if rows == nil {
            var newKey = key
            for column in key.keys {
                let edit = cells.first { $0.column.caseInsensitiveCompare(column) == .orderedSame }
                if let edit { newKey[column] = edit.value }
            }
            if newKey != key, let found = try await read(newKey), Self.holds(sent, in: found.row) { return }
        }
        guard let found = try await read(key, comparing: cells) else { throw conflict(key, .missing) }
        if Self.holds(sent, in: found.row) { return }
        if found.isUnchanged {
            // MySQL counts the rows an UPDATE changed, not those it found, so
            // it reports none for a value that is stored as it was
            // (https://dev.mysql.com/doc/c-api/8.4/en/mysql-affected-rows.html).
            if rows == 0, session.config.driver == .mysql { return }
            throw conflict(key, .notUpdated)
        }
        let changed = cells.compactMap { cell -> RowConflictError.ChangedCell? in
            guard let original = cell.original, let current = found.row.value(of: cell.column),
                  SavedRowReader.comparable(original) != SavedRowReader.comparable(current)
            else { return nil }
            return RowConflictError.ChangedCell(column: cell.column, read: original, current: current)
        }
        let reason: RowConflictError.Reason = changed.isEmpty
            ? .indistinguishable(columns: cells.map(\.column)) : .changed(changed)
        throw conflict(key, reason, current: found.row)
    }

    private func conflict(
        _ key: ChangeSet.RowKey?, _ reason: RowConflictError.Reason, current: SavedRowReader.Row? = nil
    ) -> RowConflictError {
        RowConflictError(table: changes.table, key: key, reason: reason, current: current)
    }

    // MARK: Reading the row

    private struct Found {
        let row: SavedRowReader.Row
        /// The edited columns still hold what was read, by the conditions of
        /// the UPDATE.
        let isUnchanged: Bool
    }

    private static let flag = "berrydb_unchanged"

    /// The row with `key`, read on the save's connection, or nil when there
    /// is none. It is left out of the history like every read the user did
    /// not write.
    ///
    /// On MySQL it is a locking read. Under REPEATABLE READ, the default, a
    /// plain one returns the row as it was when the transaction first read,
    /// while an UPDATE sees the latest version
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html),
    /// so it would find nothing changed where the UPDATE did.
    private func read(_ key: ChangeSet.RowKey, comparing cells: [ChangeSet.Cell] = []) async throws -> Found? {
        let dialect = session.dialect
        let conditions = changes.originalConditions(cells, dialect: dialect)
        let unchanged = conditions.isEmpty ? "1" : "CASE WHEN \(conditions.joined(separator: " AND ")) THEN 1 ELSE 0 END"
        let sql = "SELECT \(unchanged) AS \(Self.flag), edited.* FROM \(dialect.qualifiedName(of: changes.table)) edited"
            + " WHERE " + changes.whereClause(pk: key, dialect: dialect)
            + (session.config.driver == .mysql ? " FOR UPDATE" : "")
        let approval = authorization.covering(rowCheck: sql, driver: session.config.driver)
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        var zones: Set<String> = []
        let events = QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: false, authorization: approval
        )
        for try await event in events {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows += batch
            case .complete(let stats): zones = stats.timestampZones
            }
        }
        // A stream that is cancelled ends without an error.
        try Task.checkCancellation()
        guard rows.count <= 1 else { throw conflict(key, .keyNotUnique(rows: rows.count)) }
        guard let values = rows.first else { return nil }
        var row = SavedRowReader.Row(columns: Array(columns.dropFirst()), values: Array(values.dropFirst()))
        row.timestampZones = zones
        return Found(row: row, isUnchanged: values.first == .int(1))
    }

    /// Whether `row` has every value that was sent. A value the server
    /// stored in another form counts as another one, which is the safe side:
    /// it is asked only when the server did not confirm the write.
    static func holds(_ sent: [(column: String, value: BerryValue)], in row: SavedRowReader.Row) -> Bool {
        sent.allSatisfy { column, value in row.value(of: column).map { isSame(value, $0) } ?? false }
    }

    private static func isSame(_ sent: BerryValue, _ stored: BerryValue) -> Bool {
        let sent = SavedRowReader.comparable(sent), read = SavedRowReader.comparable(stored)
        if sent == read { return true }
        // `1.5` stored in a column with two decimals reads back as `1.50`.
        guard stored.numericValue != nil, case .text(let one) = sent, case .text(let other) = read,
              SQLNumericLiteral.isValid(one), let number = Decimal(string: one)
        else { return false }
        return number == Decimal(string: other)
    }
}

extension WriteAuthorization {
    /// The approval of a save, for the read that finds out what became of one
    /// of its statements. MySQL's read locks the row, which production asks
    /// about like a write; a question in the middle of the save would hold
    /// its transaction open, and the save holds a lock on such a row anyway.
    /// Nil when this approval has ended or `sql` does more than read.
    func covering(rowCheck sql: String, driver: DriverID?) -> WriteAuthorization? {
        let operations = DangerGuard.classify(sql, driver: driver)
        guard !allowance.isFinished, externalTool == nil, !operations.isEmpty,
              operations.allSatisfy({ $0.effect == .read || $0.effect == .lockingRead })
        else { return nil }
        return WriteAuthorization(sessionID: sessionID, policy: policy, allowance: Allowance(statements: [sql]))
    }
}
