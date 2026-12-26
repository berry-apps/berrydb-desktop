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
    var insertedRows: [[NewCell]] { staging.newRows.map(\.cells) }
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

    /// The viewer of a cell, which edits where the row takes edits.
    func viewer(of target: CellTarget) -> CellViewerSheet {
        var save: ((String) -> String?)?
        if canInsert, !isApplying, staging.takesEdits(row: target.row) {
            save = { [weak self] text in
                guard let self else { return nil }
                return staging.problem(ofRow: target.row, target.stamp) { self.stageEdit(row: target.row, column: target.column, text: text) }
            }
        }
        return CellViewerSheet(
            value: target.value, columnName: target.columnName, isJSONColumn: target.isJSON,
            isJSONStoredAnew: target.isJSONStoredAnew, onSave: save
        )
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
    var holdsBackLoadingMore: Bool { pendingCount > 0 || !staging.newRows.isEmpty }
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
    /// What is staged. What the grid marks in the rows it shows follows from
    /// it (`showMarks`).
    private var staged = Staged()
    /// Changed and deleted rows. Nil while the table is not known.
    private(set) var changeSet: ChangeSet? {
        get { staged.changeSet }
        set { staged.changeSet = newValue }
    }
    /// New rows, shown below the rows of the buffer; cells are in the order
    /// of its columns.
    private(set) var newRows: [NewRow] {
        get { staged.newRows }
        set { staged.newRows = newValue }
    }
    @ObservationIgnored private var lastRowNumber = 0
    /// How the values of the columns are entered; empty while that is not
    /// known, and a value is then typed as text.
    private var inputs: [String: ColumnInput] = [:]
    /// The key columns that tell rows of the grid apart; empty when the table
    /// has none or the grid does not show them.
    private(set) var pkColumns: [String] = []
    /// Display overlay for staged edits: row → column index → new value.
    private(set) var pendingDisplay: [Int: [Int: BerryValue]] = [:]
    private(set) var deletedRowIndexes: Set<Int> = []
    private(set) var isApplying = false
    /// Counts the saved edits while they are applied without a transaction.
    private(set) var applyProgress: ApplyProgress?
    var applyError: String?
    /// Set when typed text does not fit the cell's type and was not staged;
    /// cleared by the next accepted edit or by a discard.
    var editError: String?
    static let unreadTypes = L("The types of the columns could not be read in full. Until the table is opened again, a value with more digits than its column keeps is rounded by the server.")
    /// Says which rows show the values that were sent rather than those the
    /// server holds; nil when none do.
    private(set) var savedRowsNote: String?
    /// What the last save changed, while it can be taken back.
    private(set) var lastSave: LastSave?
    private(set) var undoPreparation: Task<Void, Never>?
    /// The staged edits as SQL, while the sheet that shows them is open.
    var review: ReviewChangesSheetModel? {
        didSet { if review == nil { undoFacts?.cancel() } }
    }
    /// What the open review reads for a later undo.
    @ObservationIgnored private var undoFacts: Task<UndoFacts?, Never>?

    /// Edits are now those of `changeSet`'s table on the rows of `buffer`.
    func open(_ changeSet: ChangeSet, pkColumns: [String], inputs: [String: ColumnInput] = [:], buffer: ResultBuffer) {
        history = StagedHistory()
        self.inputs = inputs
        self.changeSet = changeSet
        self.pkColumns = pkColumns
        self.buffer = buffer
    }

    var pendingCount: Int {
        (changeSet?.count ?? 0) + newRows.count(where: StagedEdits.isFilled)
    }

    // MARK: - Rows

    private var bufferRowCount: Int { buffer?.rowCount ?? 0 }

    /// Without a buffer nothing was opened for editing, so no row was added.
    private func isInsertedRow(_ row: Int) -> Bool { buffer != nil && row >= bufferRowCount }

    func displayValue(row: Int, column: Int) -> BerryValue? {
        if isInsertedRow(row) {
            let insertIndex = row - bufferRowCount
            guard insertIndex < newRows.count, column < newRows[insertIndex].cells.count else {
                return .null
            }
            return newRows[insertIndex].cells[column].sent ?? .null
        }
        return pendingDisplay[row]?[column]
    }

    /// A cell of a new row that is left to the column's default.
    func isUnset(row: Int, column: Int) -> Bool {
        let insertIndex = row - bufferRowCount
        guard newRows.indices.contains(insertIndex), column < newRows[insertIndex].cells.count else { return false }
        return newRows[insertIndex].cells[column] == .unset
    }

    func isRowDeleted(_ row: Int) -> Bool { deletedRowIndexes.contains(row) }

    /// Whether the cells of `row` can get other values. A stored row needs a
    /// key to be found by, and an edit of one that is to be deleted would be
    /// saved after it is gone.
    func takesEdits(row: Int) -> Bool {
        !isRowDeleted(row) && (isInsertedRow(row) || !pkColumns.isEmpty)
    }

    /// Tells a row from another one that has its position later.
    struct RowStamp: Equatable {
        fileprivate let arrangement: Int
        fileprivate let newRow: Int?
    }

    func stamp(ofRow row: Int) -> RowStamp {
        let index = row - bufferRowCount
        return RowStamp(arrangement: buffer?.arrangement ?? 0, newRow: newRows.indices.contains(index) ? newRows[index].number : nil)
    }

    /// Whether `row` is the one an edit began on, for example when a rollback
    /// had the rows read again meanwhile. Says so when it is not.
    func isStill(_ stamp: RowStamp?, row: Int) -> Bool {
        guard let stamp, stamp != self.stamp(ofRow: row) else { return true }
        editError = L("The rows were read again while this value was edited. Nothing was changed.")
        return false
    }

    /// Makes an edit of the row it began on, and returns why it was refused.
    func problem(ofRow row: Int, _ stamp: RowStamp?, _ edit: () -> Void) -> String? {
        editError = nil
        if isStill(stamp, row: row) { edit() }
        return editError
    }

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

    /// How a column is entered. A time without a zone is read as the driver
    /// read those on screen: in UTC, or in the time zone of the connection
    /// where that is not known.
    func input(of column: ColumnMeta) -> ColumnInput? {
        let input = inputs[column.name.lowercased()]
        return buffer?.showsTimestampsInUTC == true ? input?.shownInUTC : input
    }

    /// By the name each column has in the grid.
    func inputs(of columns: [ColumnMeta]) -> [String: ColumnInput] {
        var found: [String: ColumnInput] = [:]
        for column in columns { found[column.name] = input(of: column) }
        return found
    }

    // MARK: - Staging

    /// Appends a staged new row with nothing set, so column DEFAULTs apply
    /// for anything the user leaves untouched. Not while rows are being
    /// loaded: they would land above it and shift it.
    func addInsertRow() {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        step(L("Add Row")) { append([Array(repeating: .unset, count: buffer.columns.count)]) }
        reveal = Place(row: buffer.rowCount + newRows.count - 1, column: 0)
    }

    /// The blank row an empty table opens with. Nobody added it, so there is
    /// no step to undo.
    func openWithBlankRow() {
        guard newRows.isEmpty, let buffer, !buffer.columns.isEmpty else { return }
        append([Array(repeating: .unset, count: buffer.columns.count)])
    }

    private func append(_ rows: [[NewCell]]) {
        for cells in rows {
            lastRowNumber += 1
            newRows.append(NewRow(number: lastRowNumber, cells: cells))
        }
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
    /// Such a text always starts with the names of its columns, which are left
    /// out, and its times are read as the grid shows them (`CellInput.edited`).
    /// Its empty fields are NULL and its `""` empty texts, where any other
    /// text leaves both to the default, and so does NULL in a column that
    /// takes none.
    ///
    /// A field for a binary column is read as its bytes. One that holds only
    /// part of them refuses the whole paste: its characters would be saved in
    /// place of the value. So does a quote that nothing closes, behind which
    /// all rows would be one value. A row with more values than the grid has
    /// columns is pasted without them, which `editError` says. Any other field
    /// is read as if it was typed, and one that its column cannot take refuses
    /// the paste as well.
    func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        let types = buffer.columns.map { (text: ColumnText(catalogType: typeName(of: $0)), input: input(of: $0)) }
        var records: [CSVParser.Record] = []
        if let line = CSVParser.parse(text, delimiter: CSVParser.clipboardDelimiter(of: text), { records.append($0) }) {
            editError = L("Nothing was pasted: a quote opens on line \(line) of the text and is never closed.")
            return
        }
        let isCopy = removingFormulaProtection
        if isCopy { records = records.dropFirst().map { $0.removingFormulaProtection() } }
        var rows: [[NewCell]] = []
        for record in records {
            var row = Array(repeating: NewCell.unset, count: types.count)
            for (column, field) in record.fields.prefix(types.count).enumerated() {
                let type = types[column]
                if field.isEmpty, !isCopy || !record.isQuotedEmpty(column) {
                    if isCopy, type.input?.isNullable != false { row[column] = .explicitNull }
                    continue
                }
                var sent: String? = field
                if let input = type.input {
                    do {
                        sent = try input.entered(isCopy ? input.input.edited(field) : field)
                    } catch {
                        let name = buffer.columns[column].name
                        editError = L("Nothing was pasted. Line \(record.line), column “\(name)”: \(error.message(for: field))")
                        return
                    }
                }
                guard let sent else {
                    row[column] = .explicitNull
                    continue
                }
                // A number is checked already.
                guard let value = type.input?.input.isNumber == true ? type.text.typed(sent) : type.text.imported(sent) else {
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
        guard !rows.isEmpty else { return }
        step(rows.count == 1 ? L("Paste Row") : L("Paste \(rows.count) Rows")) { append(rows) }
        reveal = Place(row: buffer.rowCount + newRows.count - rows.count, column: 0)
    }

    /// The type of a column as the catalog names it. DynamoDB declares only
    /// those of the key; for any other attribute the type of the values read
    /// is what is known.
    func typeName(of column: ColumnMeta) -> String {
        input(of: column)?.type ?? changeSet?.catalogType(of: column.name) ?? column.declaredType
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
    ///
    /// A type that is known decides what the text stands for
    /// (`ColumnInput.entered`), and an empty one can be NULL.
    func stageEdit(row: Int, column: Int, text: String) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        let stored = isInsertedRow(row) ? nil : buffer.rows[row][column]
        let shown = displayValue(row: row, column: column) ?? stored
        if let shownText = shown?.displayString, text == shownText { return }
        let catalogType = typeName(of: buffer.columns[column])
        let entry = input(of: buffer.columns[column])
        let storedText = stored?.displayString
        var isStored = text == storedText
        var text = text
        if let entry, !isStored {
            do {
                guard let sent = try entry.entered(text) else { return stageNull(row: row, column: column) }
                text = sent
            } catch {
                editError = error.message(for: text)
                return
            }
            if let storedText, let sent = try? entry.entered(entry.input.edited(storedText)) { isStored = sent == text }
        }
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < newRows.count else { return }
            // The other kinds of value a new row holds were typed or pasted
            // as text, and say nothing about the column.
            var like = BerryValue.null
            if let shown, case .bytes = shown { like = shown }
            guard let value = Self.parse(text: text, like: like, catalogType: catalogType) else {
                editError = Self.rejectedEditMessage(text, like: like, catalogType: catalogType)
                return
            }
            editError = nil
            step(L("Edit Cell")) { put(value, row: row, column: column, key: [:]) }
            return
        }
        guard !isRowDeleted(row), let pk = pkValues(forRow: row), row < buffer.rowCount else { return }
        let original = buffer.rows[row][column]
        if isStored { return takeBack(row: row, column: column, pk: pk, as: L("Edit Cell")) }
        // Bytes staged over NULL are shown shortened like stored ones.
        var like = original
        // `NaN` is no literal, and a value that is only named says nothing
        // about the number that takes its place.
        if entry?.input.isNumber == true, original.isShownShortened || !SQLNumericLiteral.isValid(text) { like = .null }
        if let shown, case .bytes = shown { like = shown }
        guard let newValue = Self.parse(text: text, like: like, catalogType: catalogType) else {
            editError = Self.rejectedEditMessage(text, like: like, catalogType: catalogType)
            return
        }
        editError = nil
        step(L("Edit Cell")) { put(newValue, row: row, column: column, key: pk) }
    }

    /// `key` is that of a stored row, for which the value it has is no change.
    private func put(_ value: BerryValue, row: Int, column: Int, key: ChangeSet.RowKey) {
        guard let buffer else { return }
        if isInsertedRow(row) { return newRows[row - buffer.rowCount].cells[column] = .value(value) }
        let original = buffer.rows[row][column]
        guard value != original else { return unstage(row: row, column: column, pk: key) }
        changeSet?.stageUpdate(pk: key, column: buffer.columns[column].name, value: value, original: original)
        pendingDisplay[row, default: [:]][column] = value
    }

    /// Fills the cells of a foreign key, given by the names of their columns,
    /// in one step.
    func stageKey(row: Int, _ values: [String: BerryValue]) {
        guard !isApplying, let buffer else { return }
        let cells = buffer.columns.indices.compactMap { index in
            values.first { $0.key.caseInsensitiveCompare(buffer.columns[index].name) == .orderedSame }.map { (column: index, value: $0.value) }
        }
        guard cells.count == values.count else {
            editError = L("The grid does not show all columns of this foreign key.")
            return
        }
        let isNew = isInsertedRow(row)
        guard isNew ? newRows.indices.contains(row - buffer.rowCount) : !isRowDeleted(row),
              let key = isNew ? [:] : pkValues(forRow: row)
        else { return }
        editError = nil
        step(L("Choose Row")) { for cell in cells { put(cell.value, row: row, column: cell.column, key: key) } }
    }

    /// The cell of a stored row shows and keeps its stored value again.
    private func takeBack(row: Int, column: Int, pk: ChangeSet.RowKey, as name: String) {
        editError = nil
        step(name) { unstage(row: row, column: column, pk: pk) }
    }

    private func unstage(row: Int, column: Int, pk: ChangeSet.RowKey) {
        guard let buffer else { return }
        changeSet?.unstageUpdate(pk: pk, column: buffer.columns[column].name)
        pendingDisplay[row]?[column] = nil
        if pendingDisplay[row]?.isEmpty == true { pendingDisplay[row] = nil }
    }

    /// What a changed cell of a stored row held when it was read; nil for any
    /// other cell.
    func originalValue(row: Int, column: Int) -> BerryValue? {
        guard pendingDisplay[row]?[column] != nil, let buffer, row < buffer.rowCount else { return nil }
        return buffer.rows[row][column]
    }

    func revertCell(row: Int, column: Int) {
        guard !isApplying, originalValue(row: row, column: column) != nil, let pk = pkValues(forRow: row) else { return }
        takeBack(row: row, column: column, pk: pk, as: L("Revert Cell"))
    }

    /// Those of `rows` whose stored values are changed or that are to be
    /// deleted.
    func revertible(_ rows: [Int]) -> [Int] { rows.filter { pendingDisplay[$0] != nil || deletedRowIndexes.contains($0) } }

    /// The rows hold their stored values again, and none of them is deleted.
    func revertRows(_ rows: [Int]) {
        let rows = revertible(rows)
        guard !isApplying, !rows.isEmpty else { return }
        editError = nil
        step(rows.count == 1 ? L("Revert Row") : L("Revert \(rows.count) Rows")) {
            changeSet?.unstage(Set(rows.compactMap(pkValues(forRow:))))
            for row in rows { pendingDisplay[row] = nil }
            deletedRowIndexes.subtract(rows)
        }
    }

    /// Explicit NULL — distinct from an empty string, and in a new row from a
    /// cell left to the column's default.
    func stageNull(row: Int, column: Int) {
        guard !isApplying, let buffer, column < buffer.columns.count else { return }
        editError = nil
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < newRows.count else { return }
            step(L("Set NULL")) { newRows[insertIndex].cells[column] = .explicitNull }
            return
        }
        guard !isRowDeleted(row), let pk = pkValues(forRow: row) else { return }
        guard !buffer.rows[row][column].isNull else { return takeBack(row: row, column: column, pk: pk, as: L("Set NULL")) }
        step(L("Set NULL")) {
            changeSet?.stageUpdate(
                pk: pk, column: buffer.columns[column].name, value: .null, original: buffer.rows[row][column]
            )
            pendingDisplay[row, default: [:]][column] = .null
        }
    }

    /// Leaves a cell of a new row to the column's default again. A stored row
    /// has no such state: its cells hold values.
    func useDefault(row: Int, column: Int) {
        let insertIndex = row - bufferRowCount
        guard !isApplying, newRows.indices.contains(insertIndex), column < newRows[insertIndex].cells.count
        else { return }
        editError = nil
        step(L("Use DEFAULT")) { newRows[insertIndex].cells[column] = .unset }
    }

    func stageDeleteRows(_ rows: [Int]) {
        guard !isApplying else { return }
        let added = rows.filter(isInsertedRow)
        let stored = rows.filter { !isInsertedRow($0) }.compactMap { row in pkValues(forRow: row).map { (row: row, key: $0) } }
        let count = added.count + stored.count
        step(count == 1 ? L("Delete Row") : L("Delete \(count) Rows")) {
            // Inserted rows are removed locally (descending order keeps indexes
            // stable); real rows stage a DELETE.
            for row in added.sorted(by: >) {
                let insertIndex = row - bufferRowCount
                if insertIndex < newRows.count {
                    newRows.remove(at: insertIndex)
                }
            }
            for (row, key) in stored {
                changeSet?.stageDelete(pk: key)
                deletedRowIndexes.insert(row)
                pendingDisplay[row] = nil
            }
        }
    }

    /// Drops the staged edits, which can be undone until the rows are read
    /// again.
    func discard() {
        guard !isApplying else { return }
        step(L("Discard Changes")) { clear() }
    }

    /// Drops the staged edits and every step, for rows that are read again.
    func reset() {
        clear()
        history = StagedHistory()
    }

    private func clear() {
        staged.changeSet?.clear()
        newRows = []
        pendingDisplay = [:]
        deletedRowIndexes = []
        applyError = nil
        editError = nil
        savedRowsNote = nil
    }

    // MARK: - Undo

    /// A cell of the grid, also below the rows of the buffer.
    struct Place: Equatable {
        let row: Int
        let column: Int
    }

    @ObservationIgnored private var history = StagedHistory()
    /// Where the grid scrolls to when it draws next.
    @ObservationIgnored private var reveal: Place?

    func takeReveal() -> Place? {
        defer { reveal = nil }
        return reveal
    }

    /// Makes a change that is undone as a whole. One that leaves everything
    /// as it was is no step.
    private func step(_ name: String, _ change: () -> Void) {
        let before = staged
        change()
        history.add(name, from: before, to: staged)
    }

    /// Rows that arrive move the new ones, and an open review shows the
    /// statements of what is staged.
    private var takesSteps: Bool { !isApplying && review == nil && buffer?.isAppending == false }
    /// The names of the steps that can be undone and redone now.
    var undoName: String? { takesSteps ? history.undoName : nil }
    var redoName: String? { takesSteps ? history.redoName : nil }

    /// Sends nothing: a read that is owed to the rows stays owed.
    func undo() { if undoName != nil { go { $0.undo(from: staged) } } }
    func redo() { if redoName != nil { go { $0.redo(from: staged) } } }

    private func go(_ move: (inout StagedHistory) -> Staged?) {
        guard let next = move(&history) else { return }
        let (rows, display, deleted) = (newRows, pendingDisplay, deletedRowIndexes)
        staged = next
        showMarks()
        applyError = nil
        editError = nil
        reveal = change(from: rows, display, deleted)
    }

    /// The first place that is not as it was. For a new row that is gone, the
    /// row that took its place or the last one.
    private func change(from rows: [NewRow], _ display: [Int: [Int: BerryValue]], _ deleted: Set<Int>) -> Place? {
        let changed = Set(display.keys).union(pendingDisplay.keys).filter { display[$0] != pendingDisplay[$0] }
        if let row = changed.union(deleted.symmetricDifference(deletedRowIndexes)).min() {
            let before = display[row] ?? [:], after = pendingDisplay[row] ?? [:]
            let columns = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }
            return Place(row: row, column: columns.min() ?? 0)
        }
        guard rows != newRows else { return nil }
        let index = zip(rows, newRows).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(rows.count, newRows.count)
        var column = 0
        if rows.count == newRows.count {
            column = zip(rows[index].cells, newRows[index].cells).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? 0
        }
        return Place(row: max(0, bufferRowCount + min(index, newRows.count - 1)), column: column)
    }

    /// Marks the rows of the buffer as `staged` has them.
    private func showMarks() {
        guard let buffer, let changeSet else { return }
        (pendingDisplay, deletedRowIndexes) = StagedEdits.overlay(of: changeSet, in: buffer)
    }

    // MARK: - Statements

    /// ChangeSet + staged inserts combined — the exact statements previewed
    /// and applied. Cells nobody touched are left out of INSERTs so column
    /// DEFAULTs take effect; a NULL the user chose is written.
    func combinedChangeSet() -> ChangeSet? {
        guard var combined = changeSet, let buffer else { return nil }
        // Where the times are moments, one without a zone is of a row that a
        // save read back after the session's zone had changed. A read that
        // was stopped has no statistics.
        combined.timestampZones = buffer.showsTimestampsInUTC ? [""] : buffer.timestampZones
        for row in newRows {
            var values: ChangeSet.RowKey = [:]
            for (index, cell) in row.cells.enumerated() {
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
    typealias ReadAgain = @MainActor (StatementRun) -> AsyncThrowingStream<ResultEvent, Error>?

    /// Opens the review of the staged edits, which runs nothing. The sheet
    /// and its Commit hold the same change set, so what was shown is what
    /// runs.
    ///
    /// `readAgain` reads all rows of the grid again, or is nil when that is
    /// not known to do nothing but read. It is asked only when a new row got
    /// its key from the server. `onSaved` runs once the edits are saved, and
    /// `onEnded` after each Commit, once the grid shows what became of it.
    ///
    /// `facts` is what taking the save back depends on; without it the save
    /// is not kept for that.
    func openReview(
        on session: Session, facts: Task<UndoFacts?, Never>? = nil, readAgain: @escaping ReadAgain,
        onSaved: @escaping @MainActor () -> Void = {}, onEnded: @escaping @MainActor () -> Void = {}
    ) {
        guard review == nil, !isApplying, let edits = combinedChangeSet(), !edits.isEmpty else { return }
        applyError = nil
        editError = nil
        undoFacts = facts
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
            return await self?.save(
                edits, on: session, facts: facts, authorization: authorization, readAgain: readAgain, onSaved: onSaved
            )
        }
    }

    // MARK: - Taking the last save back

    /// After a rollback that undid it.
    func forgetLastSave() { lastSave = nil }

    /// Whether there is a save to take back and nothing else going on.
    var canUndoSave: Bool {
        lastSave != nil && review == nil && !isApplying && pendingCount == 0 && undoPreparation == nil
    }

    /// Reads the rows of the last save again and opens the statements that
    /// give them their earlier values, with the rows that keep what they have.
    /// `facts` reads those of the table as it is now, here and at the Commit.
    @discardableResult
    func openUndo(
        on session: Session, facts: @escaping @MainActor () -> Task<UndoFacts?, Never>, readAgain: @escaping ReadAgain,
        onSaved: @escaping @MainActor () -> Void = {}, onEnded: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        guard canUndoSave, let lastSave else { return nil }
        applyError = nil
        editError = nil
        let task = Task { [weak self] in
            let read: Result<SaveUndo, any Error>
            let now = await facts().value
            do { read = .success(try await lastSave.undo(on: session, facts: now)) } catch { read = .failure(error) }
            guard let self else { return }
            undoPreparation = nil
            // Edits can have been staged meanwhile.
            guard review == nil, !isApplying, pendingCount == 0 else { return }
            switch read {
            case .success(let undo):
                review = undoReview(undo, on: session, facts: facts, readAgain: readAgain, onSaved: onSaved, onEnded: onEnded)
            case .failure(DriverError.cancelled): break
            case .failure(let error): applyError = writeFailureMessage(error)
            }
        }
        undoPreparation = task
        return task
    }

    private func undoReview(
        _ undo: SaveUndo, on session: Session, facts: @escaping @MainActor () -> Task<UndoFacts?, Never>, readAgain: @escaping ReadAgain,
        onSaved: @escaping @MainActor () -> Void, onEnded: @escaping @MainActor () -> Void
    ) -> ReviewChangesSheetModel {
        let edits = undo.changes
        var notices: [String] = []
        if !undo.ranTriggers.isEmpty {
            notices.append(L("The save ran triggers. What they changed in other rows is not undone: \(undo.ranTriggers.joined(separator: ", "))."))
        }
        if !undo.runsTriggers.isEmpty {
            notices.append(L("Commit runs triggers, which can change other rows: \(undo.runsTriggers.joined(separator: ", "))."))
        }
        let notPutBack = undo.columnsNotPutBack
        if !notPutBack.isEmpty {
            notices.append(L("The server sets these columns with every edit, so they do not get their earlier values back: \(notPutBack.joined(separator: ", "))."))
        }
        if undo.mayMissEffects, !edits.isEmpty {
            notices.append(L("This account may not see all triggers and foreign keys of the table. If there are others, what they change is not undone."))
        }
        return ReviewChangesSheetModel(
            title: L("Undo Last Save"),
            statements: edits.statements(dialect: session.dialect).map { PlannedStatement(sql: $0) },
            notes: StagedEdits.notes(on: edits, columns: buffer?.columns.map(\.name) ?? [], driver: session.config.driver),
            summary: StagedEdits.summary(of: edits),
            explanation: edits.isEmpty ? nil : L("Nothing is undone if one of these rows is changed before you commit."),
            cancelHint: L("Runs nothing."), notices: notices, leftOut: undo.rowsLeftOut(),
            session: session.requiring(database: edits.table.catalog),
            progress: { [weak self] in self?.applyProgress }
        ) { [weak self] authorization in
            defer { onEnded() }
            return await self?.save(undo, on: session, facts: facts, authorization: authorization, readAgain: readAgain, onSaved: onSaved)
        }
    }

    private func save(
        _ undo: SaveUndo, on session: Session, facts: @MainActor () -> Task<UndoFacts?, Never>, authorization: WriteAuthorization,
        readAgain: ReadAgain, onSaved: @MainActor () -> Void
    ) async -> String? {
        guard !isApplying else { return nil }
        let edits = undo.changes
        startApplying(edits, on: session)
        defer { endApplying() }
        do {
            let now = await facts().value
            try await undo.apply(on: session, facts: now, authorization: authorization, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: edits.count)
            })
        } catch DriverError.cancelled {
            return nil
        } catch let partial as PartialApplyError {
            // Undone again, the first ones would be reported as changed since.
            lastSave = lastSave.flatMap { undo.rest(of: $0, after: partial.applied.count) }
            review = nil
            applyError = gridWriteFailureMessage(partial, on: session)
            await show(savedFirst: partial.applied.count, of: edits, on: session, readAgain: { _ in nil })
            return nil
        } catch {
            return undoFailureMessage(error, on: session)
        }
        lastSave = nil
        review = nil
        onSaved()
        await show(savedFirst: edits.count, of: edits, on: session, readAgain: readAgain)
        return nil
    }

    private func startApplying(_ edits: ChangeSet, on session: Session) {
        isApplying = true
        applyError = nil
        savedRowsNote = nil
        if !session.supportsTransactions { applyProgress = ApplyProgress(saved: 0, total: edits.count) }
    }

    private func endApplying() {
        applyProgress = nil
        isApplying = false
    }

    /// Saves `edits`, in a transaction where the engine has them, and brings
    /// the grid up to date with what was saved. Returns why nothing was
    /// saved, for the sheet, which then stays open.
    private func save(
        _ edits: ChangeSet, on session: Session, facts: Task<UndoFacts?, Never>?, authorization: WriteAuthorization,
        readAgain: ReadAgain, onSaved: @MainActor () -> Void
    ) async -> String? {
        guard !isApplying else { return nil }
        let total = edits.count
        startApplying(edits, on: session)
        defer { endApplying() }
        var recorder: SaveRecorder?
        if let facts {
            let known = await facts.value
            // An offer to undo the save would only list all its rows with the
            // permission that is missing.
            if known?.missingPermission == nil { recorder = SaveRecorder(facts: known) }
        }
        let applied: ChangeSet.Applied
        do {
            applied = try await edits.apply(on: session, authorization: authorization, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: total)
            }, recorder: recorder)
        } catch DriverError.cancelled {
            // The wait for the connection was given up: nothing ran, and
            // there is no error to show.
            return nil
        } catch let partial as PartialApplyError {
            // The statements in the sheet are no longer the ones left to run.
            review = nil
            lastSave = await recorder?.lastSave(first: partial.applied.count)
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
        lastSave = await recorder?.lastSave(first: total)
        onSaved()
        await show(
            savedFirst: total, of: edits, on: session, alreadyDeleted: applied.alreadyDeleted,
            savedRows: await recorder?.savedRows, readAgain: readAgain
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
            changed: [row: values], removed: [], added: [], keyedBy: StagedEdits.keyPositions(pkColumns, in: buffer),
            readIn: current.timestampZones
        )
        var uncompared: [String] = []
        if case .indistinguishable(let columns) = conflict.reason { uncompared = columns }
        let rebase = { (staged: inout Staged) -> Void in
            staged.changeSet?.rebase(pk: key, on: current, uncompared: uncompared)
        }
        rebase(&staged)
        history.change(rebase, current: staged)
        return true
    }

    private func recordSaved(_ count: Int, of total: Int) {
        applyProgress = ApplyProgress(saved: count, total: total)
    }

    /// Shows the first `count` of `edits`, which were saved, as rows of the
    /// buffer and leaves the others staged. Only the rows they touched are
    /// read, unless they are in `savedRows` already, by the position of their
    /// change. Until then nothing of the grid changes, and whatever could not
    /// be read is shown as it was sent, with a note saying so.
    private func show(
        savedFirst count: Int, of edits: ChangeSet, on session: Session, alreadyDeleted: Int = 0,
        savedRows: [Int: SavedRowReader.Row]? = nil, readAgain: ReadAgain
    ) async {
        guard let buffer else { return }
        let saved = SavedEdits(edits.changes.prefix(count), of: edits, in: buffer, driver: session.config.driver)
        // The rows cannot be found by a key the server made up, so all are
        // read again where that is safe.
        let run = StatementRun()
        let everyRow = saved.hasRowWithUnknownKey ? readAgain(run) : nil
        var read = savedRows
        if everyRow != nil { read = nil } else if read == nil { read = await saved.readBack(on: session) }
        let rows = saved.rows(with: read)
        buffer.merge(
            changed: rows.changed, removed: rows.removed, added: rows.added, keyedBy: StagedEdits.keyPositions(pkColumns, in: buffer),
            readIn: rows.timestampZones
        )
        if count == edits.count { reset() } else { settle(savedFirst: count, of: edits) }
        savedRowsNote = StagedEdits.note(
            notRead: rows.notRead, notFound: rows.notFound, alreadyDeleted: alreadyDeleted
        )
        guard let everyRow else { return }
        let afterRefresh = StagedEdits.note(notRead: 0, notFound: 0, alreadyDeleted: alreadyDeleted)
        buffer.refresh(everyRow, run: run) { [weak self] in self?.savedRowsNote = afterRefresh }
        await buffer.waitUntilFinished()
    }

    /// Drops the edits that were saved, here and in every step, and marks the
    /// others where their rows are now. A new row with nothing set was not
    /// sent and stays.
    private func settle(savedFirst count: Int, of edits: ChangeSet) {
        let saved = edits.changes.prefix(count)
        let keys = Set(saved.compactMap(\.key))
        let numbers = Set(newRows.filter(StagedEdits.isFilled).prefix(saved.count { $0.key == nil }).map(\.number))
        let drop = { (staged: inout Staged) -> Void in
            staged.changeSet?.unstage(keys)
            staged.newRows.removeAll { numbers.contains($0.number) }
        }
        drop(&staged)
        history.change(drop, current: staged)
        showMarks()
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
