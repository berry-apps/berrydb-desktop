import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// Editing state for one editor query result:
/// when the statement is a plain single-table SELECT whose primary key is in
/// the result, the grid stages edits/inserts/deletes exactly like a table tab —
/// local until the SQL preview is applied.
@MainActor
@Observable
final class ResultEditState {
    private(set) var changeSet: ChangeSet?
    private(set) var pkColumns: [String] = []
    private(set) var pendingDisplay: [Int: [Int: BerryValue]] = [:]
    private(set) var deletedRowIndexes: Set<Int> = []
    private(set) var insertedRows: [[BerryValue]] = []
    private(set) var isApplying = false
    /// Same meaning as `TableTabState.applyProgress`.
    private(set) var applyProgress: ApplyProgress?
    var applyError: String?
    /// Same meaning as `TableTabState.editError`.
    private(set) var editError: String?
    /// Some edits were saved and the rows could not be read again, so the
    /// buffer still holds the values from before the save.
    private(set) var showsOldRows = false
    /// Set once the statement's table is found or the statement can have
    /// none; it then never changes. A table that is not in the object list
    /// may be in the next one, after a `USE` for example.
    private var resolved = false
    /// The latest `resolve` call. One that waited while the list changed
    /// must not decide from the old list.
    private var resolveCall = 0
    /// The database the statement has to run in to read the same table again;
    /// nil when its text names the database or the connection cannot change
    /// it.
    private(set) var requiredDatabase: String?
    private weak var buffer: ResultBuffer?

    /// The resolved base table, set for any single-table SELECT that maps to a
    /// known table — even without a PK (needed for INSERT).
    private(set) var resolvedTable: TableRef?
 /// Why the result isn't (fully) editable, for a visible hint.
    private(set) var readOnlyReason: String?

 /// Editing EXISTING rows needs a primary key to target the row (06).
    var canEdit: Bool { changeSet != nil && !pkColumns.isEmpty }
    /// Inserting needs no PK — allowed for any single-table result (like the
    /// table grid). Existing PK-less rows stay read-only.
    var canInsert: Bool { resolvedTable != nil }
    var pendingCount: Int { (changeSet?.count ?? 0) + insertedRows.count }

    /// Decide whether this result maps to editable rows: a single-table SELECT
    /// (EditableSelect) over a known relational object. Full edit needs the PK
    /// present in the result; otherwise only inserts are allowed. Sets
    /// `readOnlyReason` on every rejection so the UI can explain why.
    func resolve(sql: String, buffer: ResultBuffer, objects: [SchemaObject], catalog: SchemaCatalog?) async {
        guard !resolved else { return }
        resolveCall += 1
        let call = resolveCall
        self.buffer = buffer
        await buffer.waitUntilFinished()
        guard !resolved, call == resolveCall else { return }
        guard buffer.state == .complete else { resolved = true; return }
        guard let catalog else { resolved = true; readOnlyReason = "Not connected"; return }
        guard let tableName = EditableSelect.editableTable(for: sql) else {
            resolved = true
            readOnlyReason = "Read-only: not a simple single-table SELECT"
            return
        }

        // "database.schema.table", "database..table", "schema.table" or bare
        // name → match against the known objects.
        let parts = tableName.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let bare = parts.last ?? tableName
        let schema = parts.count > 1 && !parts[parts.count - 2].isEmpty ? parts[parts.count - 2] : nil
        guard let object = objects.first(where: { object in
            object.kind.isRelational
                && object.name.caseInsensitiveCompare(bare) == .orderedSame
                && (schema == nil
                    || object.database?.caseInsensitiveCompare(schema!) == .orderedSame)
        }) else {
            readOnlyReason = "Read-only: \"\(bare)\" isn't a known table"
            return
        }
        // The list can be older than a USE, and a name can carry a database
        // of its own. The rows are then another table's than the one found.
        // A name with four parts starts with a linked server, whose table no
        // list holds.
        let named = object.catalog == nil ? schema : (parts.count > 2 ? parts[parts.count - 3] : nil)
        let isReachable = parts.count > 3
            ? false : await catalog.isReachable(object, from: named ?? buffer.stats?.database)
        guard !resolved, call == resolveCall else { return }
        guard isReachable else {
            readOnlyReason = L("Read-only: the rows are not from the database the sidebar lists")
            return
        }

        let ref = object.ref
        let read: Result<TableDetail, any Error>
        do {
            read = .success(try await catalog.tableDetail(ref))
        } catch {
            read = .failure(error)
        }
        guard !resolved, call == resolveCall else { return }
        if case .failure(DriverError.databaseChanged) = read {
            // The connection left the table's database after the rows were
            // read. The next list may be of that database again.
            readOnlyReason = L("Read-only: the rows are not from the database the sidebar lists")
            return
        }
        if case .failure(DriverError.cancelled) = read {
            // The wait for the connection was given up. The next look at the
            // result asks again.
            readOnlyReason = "Read-only: couldn't read \(object.name)'s columns"
            return
        }
        resolved = true
        guard case .success(let detail) = read else {
            readOnlyReason = "Read-only: couldn't read \(object.name)'s columns"
            return
        }
        readOnlyReason = nil
        requiredDatabase = named == nil ? buffer.stats?.database : nil
        resolvedTable = ref

        // Empty (0-row) result: network drivers ship no columns. For a
        // `SELECT *` we know the shape from the catalog — seed it so an empty
        // table still shows headers and can be edited.
        if buffer.columns.isEmpty {
            let flat = sql.replacingOccurrences(of: "\n", with: " ")
            let isStar = flat.range(
                of: "\\bselect\\s+\\*\\s+from\\b", options: [.regularExpression, .caseInsensitive]
            ) != nil
            if isStar {
                buffer.seedColumnsIfEmpty(detail.columns.map {
                    ColumnMeta(name: $0.name, declaredType: $0.declaredType)
                })
            }
            guard !buffer.columns.isEmpty else {
                readOnlyReason = "Empty result — use SELECT * to add rows"
                return
            }
        }

        let pk = detail.columns.filter(\.isPrimaryKey).map(\.name)
        let pkPresent = pk.allSatisfy { column in
            buffer.columns.contains { $0.name.caseInsensitiveCompare(column) == .orderedSame }
        }
        // Always allow inserts into a known table; enable full editing only when
        // the PK is present in the result (needed to target UPDATE/DELETE).
        changeSet = ChangeSet(table: ref, columns: detail.columns)
        if pk.isEmpty {
            readOnlyReason = "Add-only: \(object.name) has no primary key (can't edit existing rows)"
        } else if !pkPresent {
            pkColumns = []
            readOnlyReason = "Add-only: include the primary key (\(pk.joined(separator: ", "))) to edit rows"
        } else {
            pkColumns = pk
        }
    }

 // MARK: - Staging (mirrors the table grid)

    private func pkValues(forRow row: Int) -> ChangeSet.RowKey? {
        guard let buffer, row < buffer.rowCount else { return nil }
        var key: ChangeSet.RowKey = [:]
        for pkColumn in pkColumns {
            guard let index = buffer.columns.firstIndex(where: {
                $0.name.caseInsensitiveCompare(pkColumn) == .orderedSame
            }) else { return nil }
            key[pkColumn] = buffer.rows[row][index]
        }
        return key
    }

    private func isInsertedRow(_ row: Int) -> Bool {
        row >= (buffer?.rowCount ?? 0)
    }

    func displayValue(row: Int, column: Int) -> BerryValue? {
        if isInsertedRow(row) {
            let insertIndex = row - (buffer?.rowCount ?? 0)
            guard insertIndex < insertedRows.count, column < insertedRows[insertIndex].count else {
                return .null
            }
            return insertedRows[insertIndex][column]
        }
        return pendingDisplay[row]?[column]
    }

    func isRowDeleted(_ row: Int) -> Bool { deletedRowIndexes.contains(row) }

    func addInsertRow() {
        // Rows being loaded would land above a new one, see
        // `TableTabState.canLoadMore`.
        guard canInsert, !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(Array(repeating: .null, count: buffer.columns.count))
    }

    /// Paste-into-grid — the rows `TableTabState.pastedRows` builds, so both
    /// grids follow the same empty→null/truncate/pad rules; only guards on
    /// having columns (not `canInsert`) since the view layer already gates
    /// whether the Paste menu item is offered at all (isEditable).
    func pasteRows(_ text: String, removingFormulaProtection: Bool = false) {
        guard !isApplying, let buffer, !buffer.columns.isEmpty, !buffer.isAppending else { return }
        insertedRows.append(contentsOf: TableTabState.pastedRows(
            text, columnCount: buffer.columns.count, removingFormulaProtection: removingFormulaProtection
        ))
    }

    /// Ignored while edits are applied, see `TableTabState.stageEdit`.
    func stageEdit(row: Int, column: Int, text: String) {
        guard canInsert, !isApplying, let buffer, column < buffer.columns.count else { return }
        if isInsertedRow(row) {
            let insertIndex = row - buffer.rowCount
            guard insertIndex < insertedRows.count else { return }
            guard let value = TableTabState.parse(text: text, like: .null) else {
                editError = TableTabState.rejectedEditMessage(text)
                return
            }
            editError = nil
            insertedRows[insertIndex][column] = value
            return
        }
        guard let pk = pkValues(forRow: row), row < buffer.rowCount else { return }
        let original = buffer.rows[row][column]
        guard let newValue = TableTabState.parse(text: text, like: original) else {
            // Leaving a cell without typing re-submits the text it shows,
            // which can be a stored value parse refuses, such as a NaN float
            // shown as `nan`, or a staged NULL, which the grid draws as
            // `NULL`; that is not an edit and gets no message.
            let shown = (displayValue(row: row, column: column) ?? original).displayString ?? "NULL"
            if text != shown { editError = TableTabState.rejectedEditMessage(text) }
            return
        }
        editError = nil
        guard newValue != original else { return }
        changeSet?.stageUpdate(pk: pk, column: buffer.columns[column].name, value: newValue)
        pendingDisplay[row, default: [:]][column] = newValue
    }

    func stageNull(row: Int, column: Int) {
        guard canInsert, !isApplying, let buffer, column < buffer.columns.count else { return }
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
        guard canInsert, !isApplying else { return }
        for row in rows.filter(isInsertedRow).sorted(by: >) {
            let insertIndex = row - (buffer?.rowCount ?? 0)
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
        showsOldRows = false
        applyError = nil
        editError = nil
    }

    /// Discards the edits. The saved ones are drawn over old rows when the
    /// read after a partial save failed; without them the grid would look as
    /// if they had been undone, so `reread` then runs the SELECT again.
    func discard(reread: () -> AsyncThrowingStream<ResultEvent, Error>) {
        let isStale = showsOldRows
        discard()
        if isStale { buffer?.consume(reread()) }
    }

    /// ChangeSet + staged inserts — exactly what the preview shows and apply
 /// runs (06). NULL insert cells are omitted so DEFAULTs apply.
    private func combinedChangeSet() -> ChangeSet? {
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

    func previewStatements(session: Session) -> [String] {
        combinedChangeSet()?.statements(dialect: session.dialect) ?? []
    }

    /// Applies the edits, in a transaction where the engine has them; on
    /// success clears the staging so the caller can re-run the SELECT for
    /// fresh rows. Returns whether it succeeded. When some edits were saved
    /// before one failed, only the others stay staged, and `reread` runs the
    /// SELECT again for at least the given number of rows.
    func apply(
        session: Session, reread: (Int) -> AsyncThrowingStream<ResultEvent, Error>
    ) async -> Bool {
        guard let combined = combinedChangeSet(), !combined.isEmpty, !isApplying else { return false }
        isApplying = true
        applyError = nil
        editError = nil
        if !session.supportsTransactions { applyProgress = ApplyProgress(saved: 0, total: combined.count) }
        var succeeded = false
        do {
            try await combined.apply(on: session, onSaved: { [weak self] count in
                await self?.recordSaved(count, of: combined.count)
            })
            discard()
            succeeded = true
        } catch DriverError.cancelled {
            // Declined in the confirmation dialog: the staged edits stay, and
            // there is no error to show.
        } catch let partial as PartialApplyError {
            applyError = gridWriteFailureMessage(partial, on: session)
            await keepUnapplied(partial, reread: reread)
        } catch {
            applyError = gridWriteFailureMessage(error, on: session)
        }
        applyProgress = nil
        isApplying = false
        return succeeded
    }

    private func recordSaved(_ count: Int, of total: Int) {
        applyProgress = ApplyProgress(saved: count, total: total)
    }

    /// Same as `TableTabState.keepUnapplied`, for the rows of a SELECT.
    private func keepUnapplied(
        _ partial: PartialApplyError, reread: (Int) -> AsyncThrowingStream<ResultEvent, Error>
    ) async {
        guard var remaining = changeSet, let buffer else { return }
        StagedEdits.remove(applied: partial.applied.count, changeSet: &remaining, insertedRows: &insertedRows)
        changeSet = remaining
        showsOldRows = true
        let shown = buffer.columns
        buffer.refresh(
            reread(buffer.rowCount), keeping: StagedEdits.columns(of: remaining, insertedRows: insertedRows, in: shown)
        ) { [self] in
            showsOldRows = false
            guard let changeSet else { return }
            insertedRows = StagedEdits.align(insertedRows, from: shown, to: buffer.columns)
            (pendingDisplay, deletedRowIndexes) = StagedEdits.overlay(of: changeSet, in: buffer)
        }
        await buffer.waitUntilFinished()
    }
}

