import BerryCore
import BerryDriverKit

/// How far a save without a transaction got.
struct ApplyProgress: Equatable, Sendable {
    let saved: Int
    let total: Int
}

/// What stays staged in a grid when a save without a transaction stops
/// part-way, and where it belongs once the rows were read again. Shared by
/// `TableTabState` and `ResultEditState`, which stage edits alike.
enum StagedEdits {
    /// Removes the first `count` edits that were sent: the change set's, then
    /// the new rows. A new row without a value sends no statement, so it is
    /// not among them and stays.
    static func remove(applied count: Int, changeSet: inout ChangeSet, insertedRows: inout [[BerryValue]]) {
        var insertsLeft = max(0, count - changeSet.count)
        changeSet.removeFirst(count)
        insertedRows.removeAll { row in
            guard insertsLeft > 0, row.contains(where: { !$0.isNull }) else { return false }
            insertsLeft -= 1
            return true
        }
    }

    /// The columns the staged edits hold a value for.
    static func columns(of changeSet: ChangeSet, insertedRows: [[BerryValue]], in columns: [ColumnMeta]) -> Set<String> {
        var names = Set(changeSet.changes.compactMap { change -> String? in
            if case .update(_, let column, _) = change { return column }
            return nil
        })
        for row in insertedRows {
            for (index, value) in row.enumerated() where !value.isNull && index < columns.count {
                names.insert(columns[index].name)
            }
        }
        return names
    }

    /// New rows hold their values by column position, and a read of a
    /// DynamoDB table can report other columns than the one before it.
    static func align(_ rows: [[BerryValue]], from old: [ColumnMeta], to new: [ColumnMeta]) -> [[BerryValue]] {
        guard old != new else { return rows }
        let sources = new.map { column in old.firstIndex { $0.name == column.name } }
        return rows.map { row in
            sources.map { source in
                guard let source, source < row.count else { return .null }
                return row[source]
            }
        }
    }

    /// Where the change set's edits show in rows that were read again. An
    /// edit whose row is not among them is left out here and stays in the
    /// change set.
    @MainActor
    static func overlay(
        of changeSet: ChangeSet, in buffer: ResultBuffer
    ) -> (display: [Int: [Int: BerryValue]], deleted: Set<Int>) {
        let keyColumns = changeSet.pkColumns.map { name in
            (name: name, index: buffer.columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame })
        }
        var rowOfKey: [ChangeSet.RowKey: Int] = [:]
        for (row, values) in buffer.rows.enumerated() {
            var key: ChangeSet.RowKey = [:]
            for column in keyColumns { key[column.name] = column.index.map { values[$0] } }
            rowOfKey[key] = row
        }
        var display: [Int: [Int: BerryValue]] = [:]
        var deleted: Set<Int> = []
        for change in changeSet.changes {
            switch change {
            case .update(let key, let name, let value):
                guard let row = rowOfKey[key], let column = buffer.columns.firstIndex(where: { $0.name == name })
                else { continue }
                display[row, default: [:]][column] = value
            case .delete(let key):
                if let row = rowOfKey[key] { deleted.insert(row) }
            case .insert:
                continue
            }
        }
        return (display, deleted)
    }
}
