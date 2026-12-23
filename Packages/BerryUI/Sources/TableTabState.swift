import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// State of one table tab: streamed rows + staged edits
/// Edits stay local (ChangeSet + display overlay)
/// until the user reviews the SQL preview and applies.
@MainActor
@Observable
public final class TableTabState: @preconcurrency Identifiable {
    public let object: SchemaObject
    public let buffer = ResultBuffer()

    public private(set) var pkColumns: [String] = []
 /// Foreign keys of this table — drives the grid's "jump to
    /// referenced row" action.
    public private(set) var foreignKeys: [ForeignKeyInfo] = []
 /// Full introspected detail, kept for the SQL-export DDL header.
    public private(set) var detail: TableDetail?
    public private(set) var detailLoaded = false
    public private(set) var changeSet: ChangeSet
    /// Display overlay for staged edits: row → column index → new value.
    public private(set) var pendingDisplay: [Int: [Int: BerryValue]] = [:]
    public private(set) var deletedRowIndexes: Set<Int> = []
 /// Locally staged NEW rows, appended below the buffer rows in the
    /// grid; values are keyed by column index, NULL until edited.
    public private(set) var insertedRows: [[BerryValue]] = []
    public private(set) var isApplying = false
    /// Counts the saved edits while they are applied without a transaction.
    private(set) var applyProgress: ApplyProgress?
    public var applyError: String?
    /// Set when typed text does not fit the cell's type and was not staged;
    /// cleared by the next accepted edit or by a discard.
    public private(set) var editError: String?

 /// Server-side sort & filter.
    public private(set) var sortColumn: String?
    public private(set) var sortAscending = true
    public var filterClause: String = ""
    /// The filter and the sort `buffer` was loaded with. `filterClause`
    /// follows the text field, which can hold text not submitted yet, and an
    /// export must cover the rows the grid shows.
    private(set) var loadedFilter: String?
    private(set) var loadedSort: (column: String, ascending: Bool)?

    public var id: String { object.id }
 /// Editing EXISTING rows requires a discovered primary key (06 safety).
    public var canEdit: Bool { detailLoaded && changeSet.canEdit }
    /// Inserting needs no primary key — an INSERT has no row identity to match —
    /// so an empty table is always insertable, enabling quick data entry on
 /// fresh tables (D4b).
    public var canInsert: Bool {
        detailLoaded && !buffer.columns.isEmpty && (canEdit || buffer.rowCount == 0)
    }
    /// Count of inserted rows that have actual edited (non-null) values.
    public var realInsertedRowCount: Int {
        insertedRows.filter { row in
            row.contains(where: { !$0.isNull })
        }.count
    }
    public var pendingCount: Int { changeSet.count + realInsertedRowCount }

    public init(object: SchemaObject) {
        self.object = object
        self.changeSet = ChangeSet(
            table: object.ref,
            pkColumns: []
        )
    }

    // MARK: - Loading

    /// Where the table's columns are read, once `load` was called.
    private var catalog: SchemaCatalog?

    public func load(session: Session, catalog: SchemaCatalog?) {
        self.catalog = catalog
        reload(session: session)
    }

    private func readDetail(from catalog: SchemaCatalog) {
        Task { [weak self] in
            guard let self else { return }
            // Wait for the actual row data before introspecting: driver
            // connections have no pool, so tableDetail's pg_catalog/information_
            // schema round trips would otherwise contend with the SELECT for the
            // same connection and delay rows appearing, even for a tiny table.
            await self.buffer.waitUntilFinished()
            let ref = object.ref
            let read: Result<TableDetail, any Error>
            do {
                read = .success(try await catalog.tableDetail(ref))
            } catch DriverError.databaseChanged {
                // The next reload may find the connection back in the
                // table's database, and then reads the columns too.
                return
            } catch DriverError.cancelled {
                // The wait for the connection was given up, which says
                // nothing about the table. The next reload reads them.
                return
            } catch {
                read = .failure(error)
            }
            // Another reload can have read them first, and edits be staged.
            guard !self.detailLoaded else { return }
            if case .success(let detail) = read {
                self.pkColumns = detail.columns.filter(\.isPrimaryKey).map(\.name)
                self.foreignKeys = detail.foreignKeys
                self.detail = detail
                self.changeSet = ChangeSet(table: ref, columns: detail.columns)
                self.detailLoaded = true
            } else {
                self.detailLoaded = true   // stays read-only (pkColumns empty)
            }
 // an empty editable table opens with one blank
            // row so you can start typing data immediately.
            // Network drivers ship no columns for a 0-row result — seed them from
            // the introspected detail so an empty table still shows its headers
            // and the blank row has cells to type into.
            if self.buffer.columns.isEmpty, let detail = self.detail {
                self.buffer.seedColumnsIfEmpty(detail.columns.map {
                    ColumnMeta(name: $0.name, declaredType: $0.declaredType)
                })
            }
            // A read that found nothing before it stopped says nothing about
            // the table being empty, and the blank row would hold back
            // loading more.
            if self.canInsert, self.buffer.rowCount == 0, self.insertedRows.isEmpty, self.buffer.stats?.resume == nil {
                self.addInsertRow()
            }
        }
    }

    /// Ignored while edits are applied: it would drop those not saved yet, and
    /// `finishApply` reads the rows again itself.
    public func reload(session: Session) {
        guard !isApplying else { return }
        loadedFilter = filterClause.isEmpty ? nil : filterClause
        loadedSort = sortColumn.map { ($0, sortAscending) }
        readAgain(session: session)
    }

    /// Reads with the filter and the sort of the rows shown.
    private func readAgain(session: Session) {
        discard()
        buffer.consume(QueryService.selectAll(
            table: object.ref,
            on: session,
            whereClause: loadedFilter,
            orderBy: loadedSort
        ))
        if !detailLoaded, let catalog { readDetail(from: catalog) }
    }

    /// True when the read stopped at its row limit and nothing is staged.
    /// New rows sit below the loaded ones and are addressed by row number,
    /// so rows arriving in between would shift them under an open edit.
    public var canLoadMore: Bool {
        buffer.canLoadMore && pendingCount == 0 && insertedRows.isEmpty
    }

    /// Adds the next rows below the loaded ones, for the filter and sort
    /// that produced those.
    public func loadMore(session: Session) {
        guard canLoadMore else { return }
        buffer.loadMore(on: session)
    }

 /// Column-header sort. Ignored while edits are pending — a reload
    /// would silently drop them.
    public func sort(by column: String, ascending: Bool, session: Session) {
        guard pendingCount == 0 else { return }
        sortColumn = column
        sortAscending = ascending
        reload(session: session)
    }

 /// Applies the user's WHERE fragment; same guard as sorting.
    public func applyFilter(session: Session) {
        guard pendingCount == 0 else { return }
        reload(session: session)
    }

 /// Retargets the WHERE filter and reloads (FK jump). Skips when edits
    /// are pending so they are never silently dropped.
    public func setFilterAndReload(_ clause: String, session: Session) {
        guard pendingCount == 0 else { return }
        filterClause = clause
        sortColumn = nil
        reload(session: session)
    }

 /// The foreign key defined on the column at `index`, if any.
    public func foreignKey(forColumnIndex index: Int) -> ForeignKeyInfo? {
        guard index < buffer.columns.count else { return nil }
        let columnName = buffer.columns[index].name
        return foreignKeys.first {
            $0.column.caseInsensitiveCompare(columnName) == .orderedSame
        }
    }

 // MARK: - Staging

    /// Primary-key values of a row, read from the ORIGINAL buffer content —
    /// never from the overlay, so a staged edit cannot corrupt its own WHERE.
    private func pkValues(forRow row: Int) -> ChangeSet.RowKey? {
        guard !pkColumns.isEmpty, row < buffer.rowCount else { return nil }
        var key: ChangeSet.RowKey = [:]
        for pkColumn in pkColumns {
            guard let index = buffer.columns.firstIndex(where: {
                $0.name.caseInsensitiveCompare(pkColumn) == .orderedSame
            }) else { return nil }
            key[pkColumn] = buffer.rows[row][index]
        }
        return key
    }

 /// Rows shown by the grid = streamed rows + locally inserted rows.
    public var totalRowCount: Int { buffer.rowCount + insertedRows.count }

    private func isInsertedRow(_ row: Int) -> Bool {
        row >= buffer.rowCount
    }

    public func displayValue(row: Int, column: Int) -> BerryValue? {
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count, column < insertedRows[insertIndex].count else {
                return .null
            }
            return insertedRows[insertIndex][column]
        }
        return pendingDisplay[row]?[column]
    }

    public func isRowDeleted(_ row: Int) -> Bool {
        deletedRowIndexes.contains(row)
    }

 /// Appends a staged new row — all NULL until edited, so column
 /// DEFAULTs apply for anything the user leaves untouched.
    public func addInsertRow() {
        guard canInsert, !isApplying, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(Array(repeating: .null, count: buffer.columns.count))
    }

    /// Paste-into-grid: parse clipboard text as TSV (Excel/Numbers/Sheets copy
    /// a cell range as tab-separated) or CSV (matches BerryDB's own "Copy as
    /// CSV", ClipboardFormatter.csv) and stage each line as an inserted row,
 /// same mechanism as `addInsertRow`. Reuses CSVParser (already the
    /// import parser) rather than a new one. Only guards on having columns to
    /// pad/truncate against — the "is this table insertable right now" check
    /// (canInsert) is the view layer's job (DataGridView only wires the Paste
    /// menu item when isEditable), same trust boundary ChangeSet itself uses.
    ///
    /// `removingFormulaProtection` is true when this app wrote the text with
    /// `CSVFormulaProtection` (`GridCopy.pasteText`): each field loses the
    /// apostrophe the protection added, so a copied value pastes as stored.
    public func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        guard !isApplying, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(contentsOf: Self.pastedRows(
            text, columnCount: buffer.columns.count, removingFormulaProtection: removingFormulaProtection
        ))
    }

    /// The rows `pasteRows` stages, shared with `ResultEditState.pasteRows`.
    static func pastedRows(_ text: String, columnCount: Int, removingFormulaProtection: Bool) -> [[BerryValue]] {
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
    public func stageEdit(row: Int, column: Int, text: String) {
        guard canInsert, !isApplying, column < buffer.columns.count else { return }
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
        changeSet.stageUpdate(pk: pk, column: buffer.columns[column].name, value: newValue)
        pendingDisplay[row, default: [:]][column] = newValue
    }

 /// Explicit NULL — distinct from an empty string.
    public func stageNull(row: Int, column: Int) {
        guard canInsert, !isApplying, column < buffer.columns.count else { return }
        editError = nil
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            insertedRows[insertIndex][column] = .null
            return
        }
        guard let pk = pkValues(forRow: row) else { return }
        changeSet.stageUpdate(pk: pk, column: buffer.columns[column].name, value: .null)
        pendingDisplay[row, default: [:]][column] = .null
    }

    public func stageDeleteRows(_ rows: [Int]) {
        guard canInsert, !isApplying else { return }
        // Inserted rows are removed locally (descending order keeps indexes
        // stable); real rows stage a DELETE.
        for row in rows.filter(isInsertedRow).sorted(by: >) {
            let insertIndex = row - buffer.rowCount
            if insertIndex < insertedRows.count {
                insertedRows.remove(at: insertIndex)
            }
        }
        for row in rows where !isInsertedRow(row) {
            guard let pk = pkValues(forRow: row) else { continue }
            changeSet.stageDelete(pk: pk)
            deletedRowIndexes.insert(row)
            pendingDisplay[row] = nil
        }
    }

    public func discard() {
        changeSet.clear()
        pendingDisplay = [:]
        deletedRowIndexes = []
        insertedRows = []
        applyError = nil
        editError = nil
    }

    /// ChangeSet + staged inserts combined — the exact statements previewed
 /// and applied (06). NULL cells are omitted from INSERTs so column
    /// DEFAULTs take effect.
    private func combinedChangeSet() -> ChangeSet {
        var combined = changeSet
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

 /// SQL preview content (06 — always shown before writing).
    public func previewStatements(session: Session) -> [String] {
        combinedChangeSet().statements(dialect: session.dialect)
    }

 // MARK: - Apply (06)

    /// Edits applied here joined a transaction that was still open then.
    private var awaitsCommit = false

    /// Reads the table again when a rollback undid edits applied here. Staged
    /// edits are kept instead, since a reload discards them. Going back to a
    /// savepoint leaves the transaction open, and with it the edits before
    /// the savepoint, which the rollback that ends it undoes as well.
    func transactionRolledBack(session: Session) {
        guard awaitsCommit else { return }
        awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
        guard session.dialect.transactions.failedStatementBlocksTransaction else {
            if canReadAgain { readAgain(session: session) }
            return
        }
        rollbacksSeen += 1
        guard rollbacksSeen == 1 else { return }
        Task { [weak self] in await self?.readAgainWithoutFailing(session: session) }
    }

    /// The rollbacks since `readAgainWithoutFailing(session:)` was started,
    /// zero when it does not run.
    private var rollbacksSeen = 0

    private var isReading: Bool { buffer.state == .running || buffer.isAppending }

    private var canReadAgain: Bool { pendingCount == 0 && !isApplying }

    /// Reads the table again in a way that does not fail because of what was
    /// rolled back. The user did not ask for this read, and where a failure
    /// blocks the transaction it would cost the work that a ROLLBACK TO
    /// SAVEPOINT kept. So it waits for the read in progress, which it would
    /// otherwise cancel, and asks the catalog first, whose queries do not
    /// fail for a table that is not there. A savepoint around the read would
    /// not do: a ROLLBACK TO an older one, sent by the editor meanwhile,
    /// removes it (https://www.postgresql.org/docs/current/sql-rollback-to.html),
    /// and releasing it then fails.
    private func readAgainWithoutFailing(session: Session) async {
        let table = TableRef(database: object.database, name: object.name)
        var found: TableDetail?
        var isAnswered = false
        var seen = 0
        // Also once more when the user started a read during the question.
        while seen != rollbacksSeen || isReading {
            seen = rollbacksSeen
            while isReading { await buffer.waitUntilFinished() }
            let details = try? await session.connection.introspector.tableDetails([table])
            isAnswered = details != nil
            found = details?.first
        }
        rollbacksSeen = 0
        guard canReadAgain else { return }
        // Without an answer the connection or the transaction is of no use
        // anyway, and the read says why.
        if !isAnswered || canRead(found) { return readAgain(session: session) }
        discard()
        let message = L("The rollback removed this table or columns that were shown here.")
        buffer.consume(AsyncThrowingStream { $0.finish(throwing: DriverError.queryFailed(message: message, code: nil)) })
    }

    /// Whether reading the rows shown again finds what it names. The filter
    /// is free text, so with one every column shown has to be there still.
    private func canRead(_ table: TableDetail?) -> Bool {
        guard let table else { return false }
        guard loadedFilter != nil || loadedSort != nil else { return true }
        let names = Set(table.columns.map(\.name))
        // A read that found no rows brought no columns, so the ones the table
        // had when it was opened count too.
        let shown = buffer.columns.map(\.name) + (detail?.columns.map(\.name) ?? [])
        return names.isSuperset(of: shown)
    }

    /// Must be called directly from the tap handler, before any `Task` is
    /// created — this is what makes `isApplying` (and the spinner/disabled
    /// state it drives, `BufferStatusBar`) flip instantly on tap instead of
    /// waiting for a `Task`'s turn on a possibly-busy MainActor, which
    /// otherwise reads as "the Apply button needs multiple clicks." Returns
    /// false (caller should not proceed) if there's nothing staged or a
    /// previous apply is still in flight.
    public func beginApply() -> Bool {
        guard !combinedChangeSet().isEmpty, !isApplying else { return false }
        isApplying = true
        applyError = nil
        editError = nil
        return true
    }

    /// The async continuation of `beginApply()` — call only after it
    /// returns true, from inside a `Task`.
    public func finishApply(session: Session) async {
        let edits = combinedChangeSet()
        if !session.supportsTransactions { applyProgress = ApplyProgress(saved: 0, total: edits.count) }
        do {
            try await edits.apply(on: session, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: edits.count)
            })
            awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
            isApplying = false
            reload(session: session)
        } catch DriverError.cancelled {
            // Declined in the confirmation dialog: the staged edits stay, and
            // there is no error to show.
        } catch let partial as PartialApplyError {
            applyError = gridWriteFailureMessage(partial, on: session)
            await keepUnapplied(partial, session: session)
        } catch {
            applyError = gridWriteFailureMessage(error, on: session)
        }
        applyProgress = nil
        isApplying = false
    }

    private func recordSaved(_ count: Int, of total: Int) {
        applyProgress = ApplyProgress(saved: count, total: total)
    }

    /// Leaves only the edits that were not saved staged, so the next Apply
    /// does not send the saved ones again, and reads the rows, at least as
    /// many as were shown, so the grid shows what the table holds now. When
    /// that read fails the old rows stay with the saved values drawn over
    /// them, and the status bar shows why.
    private func keepUnapplied(_ partial: PartialApplyError, session: Session) async {
        StagedEdits.remove(applied: partial.applied.count, changeSet: &changeSet, insertedRows: &insertedRows)
        let shown = buffer.columns
        let rows = QueryService.selectAll(
            table: object.ref, on: session,
            whereClause: loadedFilter, orderBy: loadedSort,
            limit: max(QueryService.defaultAutoLimit, buffer.rowCount)
        )
        buffer.refresh(
            rows, keeping: StagedEdits.columns(of: changeSet, insertedRows: insertedRows, in: shown)
        ) { [self] in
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
