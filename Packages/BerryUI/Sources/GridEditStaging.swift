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
    var insertedRows: [[NewCell]] { staging.insertedRows }
    var pendingDisplay: [Int: [Int: BerryValue]] { staging.pendingDisplay }
    var deletedRowIndexes: Set<Int> { staging.deletedRowIndexes }
    var isApplying: Bool { staging.isApplying }
    var applyProgress: ApplyProgress? { staging.applyProgress }
    var applyError: String? { staging.applyError }
    var editError: String? { staging.editError }

    func displayValue(row: Int, column: Int) -> BerryValue? { staging.displayValue(row: row, column: column) }
    func isUnset(row: Int, column: Int) -> Bool { staging.isUnset(row: row, column: column) }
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

    func useDefault(row: Int, column: Int) {
        guard canInsert else { return }
        staging.useDefault(row: row, column: column)
    }

    func stageDeleteRows(_ rows: [Int]) {
        guard canInsert else { return }
        staging.stageDeleteRows(rows)
    }

    func previewStatements(session: Session) -> [String] { staging.statements(dialect: session.dialect) }

    /// Changed rows, deleted rows and the new rows that hold something to
    /// save. A blank new row sends no statement.
    var pendingCount: Int { staging.pendingCount }

    /// New rows sit below the loaded ones and are addressed by row number, so
    /// rows arriving in between would shift them under an open edit.
    var holdsBackLoadingMore: Bool { pendingCount > 0 || !insertedRows.isEmpty }
}

/// The edits staged on one grid until they are saved: changed cells, new
/// rows and deleted rows of `buffer`, which belong to one table. A table tab
/// and an editor result each hold one, so both stage, write and save alike.
/// The holder decides whether its grid takes edits at all. Nothing reaches
/// the server before the review sheet, which shows every statement, is
/// committed.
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
    /// New rows, shown below the rows of the buffer; cells are in the order
    /// of its columns.
    private(set) var insertedRows: [[NewCell]] = []
    private(set) var isApplying = false
    /// Counts the saved edits while they are applied without a transaction.
    private(set) var applyProgress: ApplyProgress?
    var applyError: String?
    /// Set when typed text does not fit the cell's type and was not staged;
    /// cleared by the next accepted edit or by a discard.
    var editError: String?
    /// Says which rows show the values that were sent rather than those the
    /// server holds; nil when none do.
    private(set) var savedRowsNote: String?
    /// The staged edits as SQL, while the sheet that shows them is open.
    var review: ReviewChangesSheetModel?

    /// Edits are now those of `changeSet`'s table on the rows of `buffer`.
    func open(_ changeSet: ChangeSet, pkColumns: [String], buffer: ResultBuffer) {
        self.changeSet = changeSet
        self.pkColumns = pkColumns
        self.buffer = buffer
    }

    var pendingCount: Int {
        (changeSet?.count ?? 0) + insertedRows.filter(StagedEdits.isFilled).count
    }

    // MARK: - Rows

    private var bufferRowCount: Int { buffer?.rowCount ?? 0 }

    /// Without a buffer nothing was opened for editing, so no row was added.
    private func isInsertedRow(_ row: Int) -> Bool { buffer != nil && row >= bufferRowCount }

    func displayValue(row: Int, column: Int) -> BerryValue? {
        if isInsertedRow(row) {
            let insertIndex = row - bufferRowCount
            guard insertIndex < insertedRows.count, column < insertedRows[insertIndex].count else {
                return .null
            }
            return insertedRows[insertIndex][column].sent ?? .null
        }
        return pendingDisplay[row]?[column]
    }

    /// A cell of a new row that is left to the column's default.
    func isUnset(row: Int, column: Int) -> Bool {
        let insertIndex = row - bufferRowCount
        guard insertedRows.indices.contains(insertIndex), column < insertedRows[insertIndex].count else { return false }
        return insertedRows[insertIndex][column] == .unset
    }

    func isRowDeleted(_ row: Int) -> Bool { deletedRowIndexes.contains(row) }

    /// Primary-key values of a row, read from the ORIGINAL buffer content —
    /// never from the overlay, so a staged edit cannot corrupt its own WHERE.
    /// Nil when they do not tell the row apart: without key columns the WHERE
    /// would be empty, and a NULL in the key is a value only the server knows
    /// or, on SQLite, one several rows can share
    /// (https://www.sqlite.org/lang_createtable.html#the_primary_key).
    private func pkValues(forRow row: Int) -> ChangeSet.RowKey? {
        guard !pkColumns.isEmpty, let buffer, row < buffer.rowCount else { return nil }
        var key: ChangeSet.RowKey = [:]
        for pkColumn in pkColumns {
            guard let index = buffer.columns.firstIndex(where: {
                $0.name.caseInsensitiveCompare(pkColumn) == .orderedSame
            }) else { return nil }
            let value = buffer.rows[row][index]
            guard !value.isNull else {
                editError = L("This row has no key value to find it by. If it was just added, reload the rows to edit it.")
                return nil
            }
            key[pkColumn] = value
        }
        return key
    }

    // MARK: - Staging

    /// Appends a staged new row with nothing set, so column DEFAULTs apply
    /// for anything the user leaves untouched. Not while rows are being
    /// loaded: they would land above it and shift it.
    func addInsertRow() {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(Array(repeating: .unset, count: buffer.columns.count))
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
    ///
    /// A field for a binary column is read as its bytes. One that holds only
    /// part of them refuses the whole paste: its characters would be saved in
    /// place of the value. So does a quote that nothing closes, behind which
    /// all rows would be one value. A row with more values than the grid has
    /// columns is pasted without them, which `editError` says.
    func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        let delimiter: Character = text.contains("\t") ? "\t" : ","
        let types = buffer.columns.map { ColumnText(catalogType: typeName(of: $0)) }
        var records: [CSVParser.Record] = []
        if let line = CSVParser.parse(text, delimiter: delimiter, { records.append($0) }) {
            editError = L("Nothing was pasted: a quote opens on line \(line) of the text and is never closed.")
            return
        }
        var rows: [[NewCell]] = []
        for record in records {
            var row = Array(repeating: NewCell.unset, count: types.count)
            for (column, field) in record.fields.prefix(types.count).enumerated() where !field.isEmpty {
                let field = removingFormulaProtection ? CSVFormulaProtection.unprotect(field) : field
                guard let value = types[column].imported(field) else {
                    editError = L("Nothing was pasted: a value for the binary column “\(buffer.columns[column].name)” is not complete hexadecimal text such as 0x48656C6C6F.")
                    return
                }
                row[column] = .value(value)
            }
            rows.append(row)
        }
        let tooLong = records.first { $0.fields.dropFirst(types.count).contains { !$0.isEmpty } }
        editError = tooLong.map {
            L("Some pasted values were left out: line \($0.line) holds \($0.fields.count), the grid has \(types.count) columns. Discard the new rows if those values are needed.")
        }
        insertedRows.append(contentsOf: rows)
    }

    /// The type of a column as the catalog names it. DynamoDB declares only
    /// those of the key; for any other attribute the type of the values read
    /// is what is known.
    private func typeName(of column: ColumnMeta) -> String {
        changeSet?.catalogType(of: column.name) ?? column.declaredType
    }

    /// Stages a cell edit typed as text; the new value is parsed against the
    /// ORIGINAL value's type so numbers stay numbers.
    /// Ignored while edits are applied, like every other staging call: the
    /// rows are read again afterwards, which drops what the save did not hold.
    ///
    /// The text the cell shows is not an edit. The cell viewer submits it when
    /// nothing was typed, and it is not always the value: a long binary value
    /// is shown shortened, and one of an undecoded type is only named. The text
    /// of the stored value takes a staged change back, for the same reason
    /// also where that text is not the value.
    func stageEdit(row: Int, column: Int, text: String) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        let stored = isInsertedRow(row) ? nil : buffer.rows[row][column]
        let shown = displayValue(row: row, column: column) ?? stored
        if let shownText = shown?.displayString, text == shownText { return }
        let catalogType = typeName(of: buffer.columns[column])
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            // The other kinds of value a new row holds were typed or pasted
            // as text, and say nothing about the column.
            var like = BerryValue.null
            if let shown, case .bytes = shown { like = shown }
            guard let value = Self.parse(text: text, like: like, catalogType: catalogType) else {
                editError = Self.rejectedEditMessage(text, like: like, catalogType: catalogType)
                return
            }
            editError = nil
            insertedRows[insertIndex][column] = .value(value)
            return
        }
        guard let pk = pkValues(forRow: row), row < buffer.rowCount else { return }
        let original = buffer.rows[row][column]
        if text == original.displayString { return takeBack(row: row, column: column, pk: pk) }
        // Bytes staged over NULL are shown shortened like stored ones.
        var like = original
        if let shown, case .bytes = shown { like = shown }
        guard let newValue = Self.parse(text: text, like: like, catalogType: catalogType) else {
            editError = Self.rejectedEditMessage(text, like: like, catalogType: catalogType)
            return
        }
        guard newValue != original else { return takeBack(row: row, column: column, pk: pk) }
        editError = nil
        changeSet?.stageUpdate(pk: pk, column: buffer.columns[column].name, value: newValue, original: original)
        pendingDisplay[row, default: [:]][column] = newValue
    }

    /// The cell of a stored row shows and keeps its stored value again.
    private func takeBack(row: Int, column: Int, pk: ChangeSet.RowKey) {
        guard let buffer else { return }
        editError = nil
        changeSet?.unstageUpdate(pk: pk, column: buffer.columns[column].name)
        pendingDisplay[row]?[column] = nil
        if pendingDisplay[row]?.isEmpty == true { pendingDisplay[row] = nil }
    }

    /// Explicit NULL — distinct from an empty string, and in a new row from a
    /// cell left to the column's default.
    func stageNull(row: Int, column: Int) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        editError = nil
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            insertedRows[insertIndex][column] = .explicitNull
            return
        }
        guard let pk = pkValues(forRow: row) else { return }
        guard !buffer.rows[row][column].isNull else { return takeBack(row: row, column: column, pk: pk) }
        changeSet?.stageUpdate(
            pk: pk, column: buffer.columns[column].name, value: .null, original: buffer.rows[row][column]
        )
        pendingDisplay[row, default: [:]][column] = .null
    }

    /// Leaves a cell of a new row to the column's default again. A stored row
    /// has no such state: its cells hold values.
    func useDefault(row: Int, column: Int) {
        let insertIndex = row - bufferRowCount
        guard !isApplying, insertedRows.indices.contains(insertIndex), column < insertedRows[insertIndex].count
        else { return }
        editError = nil
        insertedRows[insertIndex][column] = .unset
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
        savedRowsNote = nil
    }

    // MARK: - Statements

    /// ChangeSet + staged inserts combined — the exact statements previewed
    /// and applied. Cells nobody touched are left out of INSERTs so column
    /// DEFAULTs take effect; a NULL the user chose is written.
    func combinedChangeSet() -> ChangeSet? {
        guard var combined = changeSet, let buffer else { return nil }
        for rowValues in insertedRows {
            var values: ChangeSet.RowKey = [:]
            for (index, cell) in rowValues.enumerated() {
                guard let value = cell.sent, index < buffer.columns.count else { continue }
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

    // MARK: - Review and save

    /// Reads the rows of the grid until the request is made.
    typealias ReadAgain = @MainActor (StopRequest) -> AsyncThrowingStream<ResultEvent, Error>?

    /// Opens the review of the staged edits, which runs nothing. The sheet
    /// and its Commit hold the same change set, so what was shown is what
    /// runs.
    ///
    /// `readAgain` reads all rows of the grid again, or is nil when that is
    /// not known to do nothing but read. It is asked only when a new row got
    /// its key from the server. `onSaved` runs once the edits are saved, and
    /// `onEnded` after each Commit, once the grid shows what became of it.
    func openReview(
        on session: Session, readAgain: @escaping ReadAgain,
        onSaved: @escaping @MainActor () -> Void = {}, onEnded: @escaping @MainActor () -> Void = {}
    ) {
        guard review == nil, !isApplying, let edits = combinedChangeSet(), !edits.isEmpty else { return }
        applyError = nil
        editError = nil
        review = ReviewChangesSheetModel(
            statements: edits.statements(dialect: session.dialect).map { PlannedStatement(sql: $0) },
            notes: StagedEdits.notes(
                on: edits, columns: buffer?.columns.map(\.name) ?? [], driver: session.config.driver,
                uncompared: edits.uncomparedColumns(dialect: session.dialect)
            ),
            summary: StagedEdits.summary(of: edits),
            explanation: StagedEdits.checkExplanation(savesTogether: session.supportsTransactions),
            session: session.requiring(database: edits.table.catalog),
            progress: { [weak self] in self?.applyProgress }
        ) { [weak self] authorization in
            defer { onEnded() }
            return await self?.save(edits, on: session, authorization: authorization, readAgain: readAgain, onSaved: onSaved)
        }
    }

    /// Saves `edits`, in a transaction where the engine has them, and brings
    /// the grid up to date with what was saved. Returns why nothing was
    /// saved, for the sheet, which then stays open.
    private func save(
        _ edits: ChangeSet, on session: Session, authorization: WriteAuthorization,
        readAgain: ReadAgain, onSaved: @MainActor () -> Void
    ) async -> String? {
        guard !isApplying else { return nil }
        isApplying = true
        applyError = nil
        savedRowsNote = nil
        let total = edits.count
        if !session.supportsTransactions { applyProgress = ApplyProgress(saved: 0, total: total) }
        defer {
            applyProgress = nil
            isApplying = false
        }
        let applied: ChangeSet.Applied
        do {
            applied = try await edits.apply(on: session, authorization: authorization, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: total)
            })
        } catch DriverError.cancelled {
            // The wait for the connection was given up: nothing ran, and
            // there is no error to show.
            return nil
        } catch let partial as PartialApplyError {
            // The statements in the sheet are no longer the ones left to run.
            review = nil
            applyError = gridWriteFailureMessage(partial, on: session)
            await show(savedFirst: partial.applied.count, of: edits, on: session, readAgain: { _ in nil })
            return nil
        } catch {
            let message = gridWriteFailureMessage(error, on: session)
            applyError = message
            guard let conflict = error as? RowConflictError, takeOver(conflict) else { return message }
            // The statements in the sheet compare with values that are gone.
            review = nil
            return nil
        }
        review = nil
        onSaved()
        await show(
            savedFirst: total, of: edits, on: session, alreadyDeleted: applied.alreadyDeleted, readAgain: readAgain
        )
        return nil
    }

    /// Shows the row of `conflict` as the server has it now, and keeps its
    /// edits staged on top of that, so that the next review compares with
    /// what is shown. False when there is no such row to show: the statements
    /// then stay as they were.
    private func takeOver(_ conflict: RowConflictError) -> Bool {
        guard let key = conflict.key, let current = conflict.current, let buffer, let changeSet,
              let row = StagedEdits.rowsByKey(of: changeSet, in: buffer)[key]
        else { return false }
        var values = buffer.rows[row]
        for (index, column) in buffer.columns.enumerated() where key[column.name] == nil {
            if let value = current.value(of: column.name) { values[index] = value }
        }
        buffer.merge(
            changed: [row: values], removed: [], added: [], keyedBy: StagedEdits.keyPositions(pkColumns, in: buffer)
        )
        var uncompared: [String] = []
        if case .indistinguishable(let columns) = conflict.reason { uncompared = columns }
        self.changeSet?.rebase(pk: key, on: current, uncompared: uncompared)
        return true
    }

    private func recordSaved(_ count: Int, of total: Int) {
        applyProgress = ApplyProgress(saved: count, total: total)
    }

    /// Shows the first `count` of `edits`, which were saved, as rows of the
    /// buffer and leaves the others staged. Only the rows they touched are
    /// read. Until then nothing of the grid changes, and whatever could not
    /// be read is shown as it was sent, with a note saying so.
    private func show(
        savedFirst count: Int, of edits: ChangeSet, on session: Session, alreadyDeleted: Int = 0,
        readAgain: ReadAgain
    ) async {
        guard let buffer else { return }
        let saved = SavedEdits(edits.changes.prefix(count), of: edits, in: buffer, driver: session.config.driver)
        // The rows cannot be found by a key the server made up, so all are
        // read again where that is safe.
        let enough = StopRequest()
        let everyRow = saved.hasRowWithUnknownKey ? readAgain(enough) : nil
        let read = everyRow == nil ? await saved.readBack(on: session) : .nothing
        let rows = saved.rows(with: read)
        buffer.merge(
            changed: rows.changed, removed: rows.removed, added: rows.added, keyedBy: StagedEdits.keyPositions(pkColumns, in: buffer)
        )
        if count == edits.count { discard() } else { settle(savedFirst: count) }
        savedRowsNote = StagedEdits.note(
            notRead: rows.notRead, notFound: rows.notFound, alreadyDeleted: alreadyDeleted
        )
        guard let everyRow else { return }
        let afterRefresh = StagedEdits.note(notRead: 0, notFound: 0, alreadyDeleted: alreadyDeleted)
        buffer.refresh(everyRow, until: enough) { [weak self] in self?.savedRowsNote = afterRefresh }
        await buffer.waitUntilFinished()
    }

    /// Drops the edits that were saved and puts the others where their rows
    /// are now.
    private func settle(savedFirst count: Int) {
        guard var remaining = changeSet, let buffer else { return }
        StagedEdits.remove(applied: count, changeSet: &remaining, insertedRows: &insertedRows)
        changeSet = remaining
        (pendingDisplay, deletedRowIndexes) = StagedEdits.overlay(of: remaining, in: buffer)
    }

    // MARK: - Text → BerryValue

    /// Parses typed text against the ORIGINAL value's type. Returns nil when
    /// the text is refused while editing instead of failing, or silently
    /// storing something else, at apply time: a decimal that is not a
    /// well-formed number, such as `1--`, or a float that parses only to
    /// infinity or NaN, such as a mistyped `1e999`. Also refused is anything
    /// but hexadecimal over a binary value, since what is left of a shortened
    /// one looks like any other text, and an edited placeholder of a value
    /// that cannot be shown. `catalogType` says what NULL does not: what the
    /// column holds.
    static func parse(text: String, like original: BerryValue, catalogType: String? = nil) -> BerryValue? {
        switch original {
        case .bytes:
            if text.isEmpty { return .bytes(Data()) }
            guard case .bytes(let data) = BinaryText.read(text) else { return nil }
            return .bytes(data)
        case .unknown(_, let typeName):
            return text.hasPrefix("<\(typeName): ") || text.hasSuffix(" bytes>") ? nil : .text(text)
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
            return ColumnText(catalogType: catalogType).typed(text)
        default:
            return .text(text)
        }
    }

    static func rejectedEditMessage(_ text: String, like original: BerryValue, catalogType: String? = nil) -> String {
        switch original {
        case .bytes:
            return L("A binary value is typed as complete hexadecimal text, such as 0x48656C6C6F. Nothing was changed.")
        case .null where BinaryText.isBinary(catalogType):
            return L("A binary value is typed as complete hexadecimal text, such as 0x48656C6C6F. Nothing was changed.")
        case .unknown:
            return L("The cell only names a value that cannot be shown here. Replace the whole text to set a new value. Nothing was changed.")
        default:
            return L("“\(text)” is not a valid number for this column")
        }
    }
}
