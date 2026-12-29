import BerryCore
import BerryDriverKit
import SwiftUI

/// A row that taking a save back leaves as it is, as the review shows it.
struct RowLeftOut: Identifiable {
    /// A value of the row as it was saved, as it is, and as it was before.
    struct Cell {
        let column: String
        let saved: String
        let current: String
        let earlier: String
    }

    let id: Int
    let name: String
    let reason: String
    let cells: [Cell]
}

extension SaveUndo {
    func rowsLeftOut(bundle: Bundle = berryModuleBundle) -> [RowLeftOut] {
        leftOut.enumerated().map { index, row in
            var cells: [RowLeftOut.Cell] = []
            if case .changedSince(let changed) = row.obstacle {
                cells = changed.map { cell in
                    RowLeftOut.Cell(
                        column: cell.column, saved: RowConflictError.shown(cell.saved),
                        current: cell.current.map(RowConflictError.shown) ?? "–",
                        earlier: cell.earlier.map(RowConflictError.shown) ?? "–"
                    )
                }
            }
            let name = RowConflictError.name(of: row.key) ?? String(localized: "new row", bundle: bundle)
            return RowLeftOut(id: index, name: name, reason: row.reason(bundle: bundle), cells: cells)
        }
    }
}

/// Names inside a sentence. One like `edited` would read as a word of it
/// without the quotation marks.
func quotedNames(_ names: [String]) -> String {
    names.map { "“\($0)”" }.joined(separator: ", ")
}

extension LastSave.Row {
    fileprivate func reason(bundle: Bundle) -> String {
        switch obstacle {
        case .changedSince:
            String(localized: "It was changed after the save.", bundle: bundle)
        case .gone:
            String(localized: "It was deleted after the save.", bundle: bundle)
        case .keyTaken:
            String(localized: "Another row has its key now.", bundle: bundle)
        case .changedOtherTables(let names):
            String(localized: "The save also deleted or changed rows in: \(names.joined(separator: ", ")).", bundle: bundle)
        case .ranTriggers(let names):
            String(localized: "Deleting it ran these triggers: \(quotedNames(names)). They may have changed other rows.", bundle: bundle)
        case .isReferenced(let names):
            String(localized: "Rows refer to it in: \(names.joined(separator: ", ")).", bundle: bundle)
        case .refersToNothing(let names):
            String(localized: "The row it referred to is gone from: \(names.joined(separator: ", ")).", bundle: bundle)
        case .unwritable(let columns):
            String(localized: "The earlier values of these columns cannot be written back exactly: \(columns.joined(separator: ", ")).", bundle: bundle)
        case .indistinct(let columns):
            String(localized: "A later change of these columns could not be told from what was saved: \(columns.joined(separator: ", ")).", bundle: bundle)
        case .tooLarge:
            String(localized: "The save was too large to keep its earlier values.", bundle: bundle)
        case .keyUnknown:
            String(localized: "The server made its key and did not say which.", bundle: bundle)
        case .notComparable:
            String(localized: "Only edits can be undone in this database, since it cannot check that a whole row is as it was saved.", bundle: bundle)
        case .ignoresRollback:
            String(localized: "The storage engine of the table has no transactions, so an undo that fails halfway could not be taken back.", bundle: bundle)
        case .unchanged:
            String(localized: "It already holds its earlier values.", bundle: bundle)
        case .relatedNotRead(let names):
            String(localized: "These tables could not be read, so its foreign keys could not be checked: \(names.joined(separator: ", ")).", bundle: bundle)
        case .isInherited:
            String(localized: "Other tables inherit from this one, and the row can be one of theirs, with columns that are not shown here.", bundle: bundle)
        case .isReferencedBelow(let names):
            String(localized: "These tables refer directly to a partition or to a table that inherits from this one, and their rows can change with it: \(names.joined(separator: ", ")).", bundle: bundle)
        case .changesPartition:
            String(localized: "Its new key can have moved it to another partition. The server then deletes and adds it, and what that did in other tables could not be undone.", bundle: bundle)
        case .effectsUnknown:
            String(localized: "It could not be found out whether rows of other tables change with it.", bundle: bundle)
        case .permissionMissing(let permission):
            String(localized: "The account needs the permission \(permission) on the database. Without it, nobody can tell which foreign keys and triggers act on the row.", bundle: bundle)
        case .notRead, nil:
            String(localized: "Its values could not be read when it was saved.", bundle: bundle)
        }
    }
}

/// Why taking a save back did nothing.
func undoFailureMessage(_ error: any Error, on session: Session, bundle: Bundle = berryModuleBundle) -> String {
    guard let conflict = error as? RowConflictError else { return gridWriteFailureMessage(error, on: session, bundle: bundle) }
    if conflict.reason == .setupChanged {
        return String(
            localized: "Nothing was undone: while this list was open, the columns, foreign keys or triggers of the table or the time zone of the session changed, or they could not be read again. Close it and undo again.",
            bundle: bundle
        )
    }
    let row = conflict.rowName ?? String(localized: "new row", bundle: bundle)
    if case .notRestored(let columns) = conflict.reason {
        return String(
            localized: "Nothing was undone: the server did not store the earlier values of the row “\(row)” (\(columns.joined(separator: ", "))). A trigger or a setting of the session may set others.",
            bundle: bundle
        )
    }
    if case .isReferenced(let tables) = conflict.reason {
        return String(
            localized: "Nothing was undone: rows in \(tables.joined(separator: ", ")) refer to the row “\(row)” now, and deleting it could change them.",
            bundle: bundle
        )
    }
    // Its reads show the rows as they were when the transaction first read
    // (https://dev.mysql.com/doc/refman/8.4/en/innodb-consistent-read.html),
    // so the list would be the same again.
    if session.config.driver == .mysql, SessionStateTracker.shared.state(for: session.id).hasOpenTransaction {
        return String(
            localized: "Nothing was undone: the row “\(row)” was changed or deleted, which the open transaction may not show. End the transaction and undo again to see the current values.",
            bundle: bundle
        )
    }
    return String(
        localized: "Nothing was undone: the row “\(row)” was changed or deleted while this list was open. Close it and undo again to see the current values.",
        bundle: bundle
    )
}

/// The rows an undo leaves as they are, above its statements, where nobody
/// has to scroll to learn of them.
struct RowsLeftOutList: View {
    let rows: [RowLeftOut]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            AccessNote(
                text: L("Not undone: \(rows.count)"), symbol: "exclamationmark.triangle", color: .orange, font: .callout.weight(.medium)
            )
            .accessibilityAddTraits(.isHeader)
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(databaseText: row.name).font(.system(.callout, design: .monospaced)).lineLimit(2)
                    Text(databaseText: row.reason).font(.caption).foregroundStyle(.secondary)
                    if !row.cells.isEmpty { cells(of: row) }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
    }

    private func cells(of row: RowLeftOut) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 2) {
            GridRow {
                ForEach([L("Column"), L("Saved"), L("Now"), L("Before the save")], id: \.self) { title in
                    Text(verbatim: title).foregroundStyle(.secondary)
                }
            }
            ForEach(row.cells.indices, id: \.self) { index in
                let cell = row.cells[index]
                GridRow {
                    ForEach(Array([cell.column, cell.saved, cell.current, cell.earlier].enumerated()), id: \.offset) { _, text in
                        Text(verbatim: text).lineLimit(2)
                    }
                }
            }
        }
        .font(.caption)
    }
}
