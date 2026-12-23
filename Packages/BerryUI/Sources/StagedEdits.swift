import BerryCore
import BerryDriverKit
import Foundation

/// How far a save without a transaction got.
struct ApplyProgress: Equatable, Sendable {
    let saved: Int
    let total: Int
}

/// What stays staged in a grid when a save without a transaction stops
/// part-way, where it belongs once the saved edits are rows of the grid, and
/// what is said about both.
enum StagedEdits {
    /// A new row that sends a statement. One with nothing set sends none.
    static func isFilled(_ row: [NewCell]) -> Bool { row.contains { $0 != .unset } }

    /// Removes the first `count` edits that were sent: the change set's, then
    /// the new rows. A new row with nothing set was not sent and stays.
    static func remove(applied count: Int, changeSet: inout ChangeSet, insertedRows: inout [[NewCell]]) {
        var insertsLeft = max(0, count - changeSet.count)
        changeSet.removeFirst(count)
        insertedRows.removeAll { row in
            guard insertsLeft > 0, isFilled(row) else { return false }
            insertsLeft -= 1
            return true
        }
    }

    /// Where `buffer` shows the key columns; empty when it lacks one of them.
    @MainActor
    static func keyPositions(_ keyColumns: [String], in buffer: ResultBuffer) -> [Int] {
        let positions = keyColumns.compactMap { name in
            buffer.columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        return positions.count == keyColumns.count ? positions : []
    }

    /// The row of `buffer` each key of `changeSet`'s table names.
    @MainActor
    static func rowsByKey(of changeSet: ChangeSet, in buffer: ResultBuffer) -> [ChangeSet.RowKey: Int] {
        let keyColumns = changeSet.pkColumns.map { name in
            (name: name, index: buffer.columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame })
        }
        var rowOfKey: [ChangeSet.RowKey: Int] = [:]
        for (row, values) in buffer.rows.enumerated() {
            var key: ChangeSet.RowKey = [:]
            for column in keyColumns { key[column.name] = column.index.map { values[$0] } }
            rowOfKey[key] = row
        }
        return rowOfKey
    }

    /// Where the change set's edits show in the rows of `buffer`. An edit
    /// whose row is not among them is left out here and stays in the change
    /// set.
    @MainActor
    static func overlay(
        of changeSet: ChangeSet, in buffer: ResultBuffer
    ) -> (display: [Int: [Int: BerryValue]], deleted: Set<Int>) {
        guard !changeSet.isEmpty else { return ([:], []) }
        let rowOfKey = rowsByKey(of: changeSet, in: buffer)
        var display: [Int: [Int: BerryValue]] = [:]
        var deleted: Set<Int> = []
        for change in changeSet.changes {
            switch change {
            case .update(let key, let cells):
                guard let row = rowOfKey[key] else { continue }
                for cell in cells {
                    guard let column = buffer.columns.firstIndex(where: { $0.name == cell.column }) else { continue }
                    display[row, default: [:]][column] = cell.value
                }
            case .delete(let key):
                if let row = rowOfKey[key] { deleted.insert(row) }
            case .insert:
                continue
            }
        }
        return (display, deleted)
    }

    /// How many rows the edits change, add and delete.
    static func summary(of edits: ChangeSet, bundle: Bundle = berryModuleBundle) -> String {
        var changed = 0, added = 0, deleted = 0
        for change in edits.changes {
            switch change {
            case .update: changed += 1
            case .insert: added += 1
            case .delete: deleted += 1
            }
        }
        return [
            String(localized: "Rows changed: \(changed)", bundle: bundle),
            String(localized: "Rows added: \(added)", bundle: bundle),
            String(localized: "Rows deleted: \(deleted)", bundle: bundle),
        ].joined(separator: " · ")
    }

    /// What each statement leaves to the server or sets to NULL, by its
    /// position. An INSERT does not name the columns it leaves out, and a
    /// NULL is easily missed among other values. `uncompared` holds the
    /// columns of an UPDATE that its WHERE does not compare with what was
    /// read (`ChangeSet.uncomparedColumns`).
    static func notes(
        on edits: ChangeSet, columns: [String], driver: DriverID?, uncompared: [Int: [String]] = [:],
        bundle: Bundle = berryModuleBundle
    ) -> [Int: String] {
        let shown = Set(columns.map { $0.lowercased() })
        let all = columns + edits.catalogTypes.keys.filter { !shown.contains($0.lowercased()) }.sorted()
        var notes: [Int: String] = [:]
        for (index, change) in edits.changes.enumerated() {
            var nulls: [String] = []
            var unset: [String] = []
            switch change {
            case .update(_, let cells):
                nulls = cells.filter { $0.value.isNull }.map(\.column)
            case .insert(let values):
                nulls = all.filter { values[$0]?.isNull == true }
                unset = all.filter { values[$0] == nil }
            case .delete:
                break
            }
            var parts: [String] = []
            if !nulls.isEmpty {
                parts.append(String(localized: "NULL: \(nulls.joined(separator: ", "))", bundle: bundle))
            }
            if !unset.isEmpty {
                let names = unset.joined(separator: ", ")
                parts.append(driver == .dynamodb
                    ? String(localized: "Not set: \(names)", bundle: bundle)
                    : String(localized: "DEFAULT: \(names)", bundle: bundle))
            }
            if let columns = uncompared[index] {
                parts.append(String(
                    localized: "Overwritten even if changed since: \(columns.joined(separator: ", "))", bundle: bundle
                ))
            }
            if !parts.isEmpty { notes[index] = parts.joined(separator: " · ") }
        }
        return notes
    }

    /// What the review says about the rows it saves. It speaks of edited cells
    /// alone: a row to delete is found by its key, whatever else it holds now,
    /// and a change to a cell that was not edited is kept. The read that looks
    /// at a row again is described and not listed among the statements: it
    /// runs only when a statement did not change exactly its one row, and it
    /// changes nothing. Nil where the edits are saved one by one, since there
    /// is nothing to look at a row in.
    static func checkExplanation(savesTogether: Bool, bundle: Bundle = berryModuleBundle) -> String? {
        guard savesTogether else { return nil }
        return String(
            localized: "Nothing is saved if an edited cell was changed or its row deleted since it was read. To tell, BerryDB may read that row again before it commits.",
            bundle: bundle
        )
    }

    static func note(notRead: Int, notFound: Int, alreadyDeleted: Int = 0, bundle: Bundle = berryModuleBundle) -> String? {
        var notes: [String] = []
        if notRead > 0 {
            notes.append(String(
                localized: "Saved rows shown as they were sent, not re-read from the server: \(notRead).", bundle: bundle
            ))
        }
        if notFound > 0 {
            notes.append(String(
                localized: "Saved rows not found when they were read again: \(notFound). Reload to see the table's rows.",
                bundle: bundle
            ))
        }
        if alreadyDeleted > 0 {
            notes.append(String(
                localized: "Rows to delete that were already gone: \(alreadyDeleted).", bundle: bundle
            ))
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}

/// Saved edits as changes to the rows of a grid.
@MainActor
struct SavedEdits {
    /// What reading the touched rows gave.
    enum ReadBack {
        /// The rows that were found, by position in `keys`.
        case rows([Int: SavedRowReader.Row])
        /// The rows were not read, or the read failed.
        case nothing
    }

    private struct ChangedRow {
        let row: Int
        var key: ChangeSet.RowKey
        var sent: [Int: BerryValue] = [:]
    }

    private struct AddedRow {
        /// Nil when a key column was left to the server.
        let key: ChangeSet.RowKey?
        let sent: [BerryValue]
    }

    private let edits: ChangeSet
    private let columns: [ColumnMeta]
    private let shownRows: [[BerryValue]]
    /// DynamoDB stores an item exactly as it was sent, with no defaults and no
    /// triggers, and a read right after a write can still return the item
    /// from before it
    /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/HowItWorks.ReadConsistency.html).
    /// What was sent is then the better answer.
    private let storesWhatWasSent: Bool
    private var changed: [ChangedRow] = []
    private var removed: Set<Int> = []
    private var added: [AddedRow] = []

    init(_ saved: some Sequence<ChangeSet.Change>, of edits: ChangeSet, in buffer: ResultBuffer, driver: DriverID?) {
        self.edits = edits
        columns = buffer.columns
        shownRows = buffer.rows
        storesWhatWasSent = driver == .dynamodb
        let rowOfKey = StagedEdits.rowsByKey(of: edits, in: buffer)
        var changedRows: [Int: ChangedRow] = [:]
        for change in saved {
            switch change {
            case .update(let key, let cells):
                guard let row = rowOfKey[key] else { continue }
                var changedRow = ChangedRow(row: row, key: key)
                for cell in cells {
                    guard let column = columns.firstIndex(where: { $0.name == cell.column }) else { continue }
                    changedRow.sent[column] = cell.value
                    let keyColumn = edits.pkColumns.first { $0.caseInsensitiveCompare(cell.column) == .orderedSame }
                    if let keyColumn { changedRow.key[keyColumn] = cell.value }
                }
                changedRows[row] = changedRow
            case .delete(let key):
                if let row = rowOfKey[key] { removed.insert(row) }
            case .insert(let values):
                added.append(AddedRow(
                    key: SavedRowReader.key(ofInserted: values, in: edits, driver: driver),
                    sent: columns.map { values[$0.name] ?? .null }
                ))
            }
        }
        changed = changedRows.values.sorted { $0.row < $1.row }
    }

    /// A new row is in the table under a key only the server knows. False for
    /// a table without a key, whose rows cannot be told apart at all.
    var hasRowWithUnknownKey: Bool {
        !edits.pkColumns.isEmpty && !storesWhatWasSent && added.contains { $0.key == nil }
    }

    private var keys: [ChangeSet.RowKey] {
        changed.map(\.key) + (storesWhatWasSent ? [] : added.compactMap(\.key))
    }

    func readBack(on session: Session) async -> ReadBack {
        do {
            return .rows(try await SavedRowReader.rows(withKeys: keys, of: edits, on: session))
        } catch {
            // The edits are saved whatever became of this read; the note on
            // the grid says that the rows are not the server's.
            return .nothing
        }
    }

    struct Rows {
        var changed: [Int: [BerryValue]] = [:]
        var removed: Set<Int> = []
        var added: [[BerryValue]] = []
        /// Rows that show what was sent.
        var notRead = 0
        /// Changed rows the table no longer has under their key.
        var notFound = 0
    }

    func rows(with readBack: ReadBack) -> Rows {
        var rows = Rows(removed: removed)
        var found: [Int: SavedRowReader.Row]?
        if case .rows(let read) = readBack { found = read }
        for (position, row) in changed.enumerated() where !removed.contains(row.row) {
            let read = found?[position]
            var values = read.map(self.values(of:)) ?? shownRows[row.row]
            if storesWhatWasSent || found == nil {
                for (column, value) in row.sent { values[column] = value }
            }
            if read == nil, !storesWhatWasSent {
                if found == nil { rows.notRead += 1 } else { rows.notFound += 1 }
            }
            rows.changed[row.row] = values
        }
        var position = changed.count
        for row in added {
            var read: SavedRowReader.Row?
            if !storesWhatWasSent, row.key != nil {
                read = found?[position]
                position += 1
            }
            rows.added.append(read.map(values(of:)) ?? row.sent)
            if read == nil, !storesWhatWasSent { rows.notRead += 1 }
        }
        return rows
    }

    private func values(of row: SavedRowReader.Row) -> [BerryValue] {
        columns.map { row.value(of: $0.name) ?? .null }
    }
}
