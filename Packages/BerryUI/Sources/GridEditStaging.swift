import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// A grid whose rows can be edited: a table tab or an editor result. What it
/// stages and saves is the same in both; only whether it takes edits differs.
@MainActor
protocol EditableGrid: AnyObject {
    var staging: GridEditStaging { get }
    /// Rows can be added. Changing or deleting a stored row also needs a key.
    var canInsert: Bool { get }
}

extension EditableGrid {
    var insertedRows: [[BerryValue]] { staging.insertedRows }
    var pendingDisplay: [Int: [Int: BerryValue]] { staging.pendingDisplay }
    var deletedRowIndexes: Set<Int> { staging.deletedRowIndexes }
    var isApplying: Bool { staging.isApplying }
    var applyProgress: ApplyProgress? { staging.applyProgress }
    var applyError: String? { staging.applyError }
    var editError: String? { staging.editError }

    func displayValue(row: Int, column: Int) -> BerryValue? { staging.displayValue(row: row, column: column) }
    func isRowDeleted(_ row: Int) -> Bool { staging.isRowDeleted(row) }

    func addInsertRow() {
        guard canInsert else { return }
        staging.addInsertRow()
    }

    func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        staging.pasteRows(text, removingFormulaProtection: removingFormulaProtection)
    }

    func stageEdit(row: Int, column: Int, text: String) {
        guard canInsert else { return }
        staging.stageEdit(row: row, column: column, text: text)
    }

    func stageNull(row: Int, column: Int) {
        guard canInsert else { return }
        staging.stageNull(row: row, column: column)
    }

    func stageDeleteRows(_ rows: [Int]) {
        guard canInsert else { return }
        staging.stageDeleteRows(rows)
    }

    func previewStatements(session: Session) -> [String] { staging.statements(dialect: session.dialect) }
}

/// The edits staged on one grid until they are saved: changed cells, new
/// rows and deleted rows of `buffer`, which belong to one table. A table tab
/// and an editor result each hold one, so both stage, write and save alike.
/// The holder decides whether its grid takes edits at all; nothing here
/// reaches the server before a save.
@MainActor
@Observable
final class GridEditStaging {
    /// The rows the edits are staged on. An editor result owns its buffer
    /// beside its staging, so this holds it weakly.
    private(set) weak var buffer: ResultBuffer?
    /// Changed and deleted rows. Nil while the table is not known.
    private(set) var changeSet: ChangeSet?
    /// The key columns that tell rows of the grid apart; empty when the table
    /// has none or the grid does not show them.
    private(set) var pkColumns: [String] = []
    /// Display overlay for staged edits: row → column index → new value.
    private(set) var pendingDisplay: [Int: [Int: BerryValue]] = [:]
    private(set) var deletedRowIndexes: Set<Int> = []
    /// New rows, shown below the rows of the buffer; values are keyed by
    /// column index, NULL until edited.
    private(set) var insertedRows: [[BerryValue]] = []
    private(set) var isApplying = false
    /// Counts the saved edits while they are applied without a transaction.
    private(set) var applyProgress: ApplyProgress?
    var applyError: String?
    /// Set when typed text does not fit the cell's type and was not staged;
    /// cleared by the next accepted edit or by a discard.
    private(set) var editError: String?

    /// Edits are now those of `changeSet`'s table on the rows of `buffer`.
    func open(_ changeSet: ChangeSet, pkColumns: [String], buffer: ResultBuffer) {
        self.changeSet = changeSet
        self.pkColumns = pkColumns
        self.buffer = buffer
    }

    /// New rows holding a value. A blank one sends no statement.
    var filledRowCount: Int {
        insertedRows.filter { row in row.contains { !$0.isNull } }.count
    }

    // MARK: - Rows

    private var bufferRowCount: Int { buffer?.rowCount ?? 0 }

    private func isInsertedRow(_ row: Int) -> Bool { row >= bufferRowCount }

    func displayValue(row: Int, column: Int) -> BerryValue? {
        if isInsertedRow(row) {
            let insertIndex = row - bufferRowCount
            guard insertIndex < insertedRows.count, column < insertedRows[insertIndex].count else {
                return .null
            }
            return insertedRows[insertIndex][column]
        }
        return pendingDisplay[row]?[column]
    }

    func isRowDeleted(_ row: Int) -> Bool { deletedRowIndexes.contains(row) }

    /// Primary-key values of a row, read from the ORIGINAL buffer content —
    /// never from the overlay, so a staged edit cannot corrupt its own WHERE.
    /// Nil without key columns: the WHERE would be empty.
    private func pkValues(forRow row: Int) -> ChangeSet.RowKey? {
        guard !pkColumns.isEmpty, let buffer, row < buffer.rowCount else { return nil }
        var key: ChangeSet.RowKey = [:]
        for pkColumn in pkColumns {
            guard let index = buffer.columns.firstIndex(where: {
                $0.name.caseInsensitiveCompare(pkColumn) == .orderedSame
            }) else { return nil }
            key[pkColumn] = buffer.rows[row][index]
        }
        return key
    }

    // MARK: - Staging

    /// Appends a staged new row — all NULL until edited, so column DEFAULTs
    /// apply for anything the user leaves untouched. Not while rows are being
    /// loaded: they would land above it and shift it.
    func addInsertRow() {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(Array(repeating: .null, count: buffer.columns.count))
    }

    /// Paste-into-grid: parse clipboard text as TSV (Excel/Numbers/Sheets copy
    /// a cell range as tab-separated) or CSV (matches BerryDB's own "Copy as
    /// CSV", ClipboardFormatter.csv) and stage each line as an inserted row,
    /// same mechanism as `addInsertRow`. Reuses CSVParser (already the
    /// import parser) rather than a new one. Only guards on having columns to
    /// pad/truncate against: whether the grid takes new rows right now is the
    /// view layer's check (DataGridView only wires the Paste menu item when
    /// isEditable), same trust boundary ChangeSet itself uses.
    ///
    /// `removingFormulaProtection` is true when this app wrote the text with
    /// `CSVFormulaProtection` (`GridCopy.pasteText`): each field loses the
    /// apostrophe the protection added, so a copied value pastes as stored.
    func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(contentsOf: Self.pastedRows(
            text, columnCount: buffer.columns.count, removingFormulaProtection: removingFormulaProtection
        ))
    }

    private static func pastedRows(
        _ text: String, columnCount: Int, removingFormulaProtection: Bool
    ) -> [[BerryValue]] {
        let delimiter: Character = text.contains("\t") ? "\t" : ","
        return CSVParser.parse(text, delimiter: delimiter).map { record in
            var row = record.fields.map { field in
                field.isEmpty
                    ? BerryValue.null
                    : BerryValue.text(removingFormulaProtection ? CSVFormulaProtection.unprotect(field) : field)
            }
            if row.count > columnCount {
                row = Array(row.prefix(columnCount))
            } else if row.count < columnCount {
                row.append(contentsOf: Array(repeating: .null, count: columnCount - row.count))
            }
            return row
        }
    }

    /// Stages a cell edit typed as text; the new value is parsed against the
    /// ORIGINAL value's type so numbers stay numbers.
    /// Ignored while edits are applied, like every other staging call: the
    /// rows are read again afterwards, which drops what the save did not hold.
    func stageEdit(row: Int, column: Int, text: String) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            guard let value = Self.parse(text: text, like: .null) else {
                editError = Self.rejectedEditMessage(text)
                return
            }
            editError = nil
            insertedRows[insertIndex][column] = value
            return
        }
        guard let pk = pkValues(forRow: row), row < buffer.rowCount else { return }
        let original = buffer.rows[row][column]
        guard let newValue = Self.parse(text: text, like: original) else {
            // Leaving a cell without typing re-submits the text it shows,
            // which can be a stored value parse refuses, such as a NaN float
            // shown as `nan`, or a staged NULL, which the grid draws as
            // `NULL`; that is not an edit and gets no message.
            let shown = (displayValue(row: row, column: column) ?? original).displayString ?? "NULL"
            if text != shown { editError = Self.rejectedEditMessage(text) }
            return
        }
        editError = nil
        guard newValue != original else { return }
        changeSet?.stageUpdate(pk: pk, column: buffer.columns[column].name, value: newValue)
        pendingDisplay[row, default: [:]][column] = newValue
    }

    /// Explicit NULL — distinct from an empty string.
    func stageNull(row: Int, column: Int) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        editError = nil
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            insertedRows[insertIndex][column] = .null
            return
        }
        guard let pk = pkValues(forRow: row) else { return }
        changeSet?.stageUpdate(pk: pk, column: buffer.columns[column].name, value: .null)
        pendingDisplay[row, default: [:]][column] = .null
    }

    func stageDeleteRows(_ rows: [Int]) {
        guard !isApplying else { return }
        // Inserted rows are removed locally (descending order keeps indexes
        // stable); real rows stage a DELETE.
        for row in rows.filter(isInsertedRow).sorted(by: >) {
            let insertIndex = row - bufferRowCount
            if insertIndex < insertedRows.count {
                insertedRows.remove(at: insertIndex)
            }
        }
        for row in rows where !isInsertedRow(row) {
            guard let pk = pkValues(forRow: row) else { continue }
            changeSet?.stageDelete(pk: pk)
            deletedRowIndexes.insert(row)
            pendingDisplay[row] = nil
        }
    }

    func discard() {
        changeSet?.clear()
        pendingDisplay = [:]
        deletedRowIndexes = []
        insertedRows = []
        applyError = nil
        editError = nil
    }

    // MARK: - Statements

    /// ChangeSet + staged inserts combined — the exact statements previewed
    /// and applied. NULL cells are omitted from INSERTs so column DEFAULTs
    /// take effect.
    func combinedChangeSet() -> ChangeSet? {
        guard var combined = changeSet, let buffer else { return nil }
        for rowValues in insertedRows {
            var values: ChangeSet.RowKey = [:]
            for (index, value) in rowValues.enumerated() where !value.isNull {
                guard index < buffer.columns.count else { continue }
                values[buffer.columns[index].name] = value
            }
            if !values.isEmpty {
                combined.stageInsert(values: values)
            }
        }
        return combined
    }

    func statements(dialect: any SQLDialect) -> [String] {
        combinedChangeSet()?.statements(dialect: dialect) ?? []
    }

    // MARK: - Apply

    enum SaveResult {
        case saved
        /// Nothing was saved and every edit is still staged.
        case refused
        /// Some edits were saved before one failed, on an engine without
        /// transactions. Every edit is still staged.
        case savedInPart(PartialApplyError)
    }

    /// False when nothing is staged or a save is still running.
    func beginApply() -> Bool {
        guard combinedChangeSet()?.isEmpty == false, !isApplying else { return false }
        isApplying = true
        applyError = nil
        editError = nil
        return true
    }

    /// Saves the edits after `beginApply` returned true, in a transaction
    /// where the engine has them. The caller then brings the rows up to date
    /// and calls `endApply`.
    func save(on session: Session) async -> SaveResult {
        guard let edits = combinedChangeSet() else { return .refused }
        let total = edits.count
        if !session.supportsTransactions { applyProgress = ApplyProgress(saved: 0, total: total) }
        do {
            try await edits.apply(on: session, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: total)
            })
            return .saved
        } catch DriverError.cancelled {
            // Declined in the confirmation dialog: the staged edits stay, and
            // there is no error to show.
            return .refused
        } catch let partial as PartialApplyError {
            applyError = gridWriteFailureMessage(partial, on: session)
            return .savedInPart(partial)
        } catch {
            applyError = gridWriteFailureMessage(error, on: session)
            return .refused
        }
    }

    func endApply() {
        applyProgress = nil
        isApplying = false
    }

    private func recordSaved(_ count: Int, of total: Int) {
        applyProgress = ApplyProgress(saved: count, total: total)
    }

    /// Leaves only the edits that were not saved staged, so the next Apply
    /// does not send the saved ones again, and replaces the rows with those
    /// of `rows`, so the grid shows what the table holds now. When that read
    /// fails the old rows stay with the saved values drawn over them, and the
    /// status bar shows why. `onReplaced` runs as the rows are replaced.
    func keepUnapplied(
        _ partial: PartialApplyError, reading rows: AsyncThrowingStream<ResultEvent, Error>,
        onReplaced: @escaping @MainActor () -> Void = {}
    ) async {
        guard var remaining = changeSet, let buffer else { return }
        StagedEdits.remove(applied: partial.applied.count, changeSet: &remaining, insertedRows: &insertedRows)
        changeSet = remaining
        let shown = buffer.columns
        buffer.refresh(
            rows, keeping: StagedEdits.columns(of: remaining, insertedRows: insertedRows, in: shown)
        ) { [self] in
            onReplaced()
            guard let changeSet else { return }
            insertedRows = StagedEdits.align(insertedRows, from: shown, to: buffer.columns)
            (pendingDisplay, deletedRowIndexes) = StagedEdits.overlay(of: changeSet, in: buffer)
        }
        await buffer.waitUntilFinished()
    }

    // MARK: - Text → BerryValue

    /// Parses typed text against the ORIGINAL value's type. Returns nil when
    /// the text is refused while editing instead of failing, or silently
    /// storing something else, at apply time: a decimal that is not a
    /// well-formed number, such as `1--`, or a float that parses only to
    /// infinity or NaN, such as a mistyped `1e999`.
    static func parse(text: String, like original: BerryValue) -> BerryValue? {
        switch original {
        case .int:
            return Int64(text).map(BerryValue.int) ?? .text(text)
        case .double:
            guard let double = Double(text) else { return .text(text) }
            return double.isFinite ? .double(double) : nil
        case .decimal:
            return SQLNumericLiteral.isValid(text) ? .decimal(text) : nil
        case .bool:
            let lowered = text.lowercased()
            if ["1", "true", "t", "yes"].contains(lowered) { return .bool(true) }
            if ["0", "false", "f", "no"].contains(lowered) { return .bool(false) }
            return .text(text)
        case .null:
            // Typing into a NULL cell: finite numbers stay numeric, the rest
            // is text. `Double` also accepts words such as "nan" and
            // "Infinity", which stay text here.
            if let int = Int64(text) { return .int(int) }
            if let double = Double(text), double.isFinite { return .double(double) }
            return .text(text)
        default:
            return .text(text)
        }
    }

    static func rejectedEditMessage(_ text: String) -> String {
        L("“\(text)” is not a valid number for this column")
    }
}
