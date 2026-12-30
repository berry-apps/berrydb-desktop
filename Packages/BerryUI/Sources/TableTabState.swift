import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// State of one table tab: streamed rows + staged edits.
/// Edits stay local (`GridEditStaging`) until the user commits them in the
/// sheet that shows their SQL.
@MainActor
@Observable
public final class TableTabState: @preconcurrency Identifiable, EditableGrid {
    public let object: SchemaObject
    public let buffer = ResultBuffer()
    var isRowInspectorOpen = false

    public var pkColumns: [String] { staging.pkColumns }
 /// Foreign keys of this table — drives the grid's "jump to
    /// referenced row" action.
    public private(set) var foreignKeys: [ForeignKeyInfo] = []
 /// Full introspected detail, kept for the SQL-export DDL header.
    public private(set) var detail: TableDetail?
    public private(set) var detailLoaded = false
    /// The edits staged on the rows and how they are saved.
    let staging = GridEditStaging()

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
    public var canEdit: Bool { detailLoaded && !pkColumns.isEmpty && !isReadOnlyConnection }
    /// Inserting needs no primary key — an INSERT has no row identity to match —
    /// so an empty table is always insertable, enabling quick data entry on
 /// fresh tables (D4b).
    public var canInsert: Bool {
        detailLoaded && !buffer.columns.isEmpty && !isReadOnlyConnection && (canEdit || buffer.rowCount == 0)
    }

    private var session: Session?
    var isReadOnlyConnection: Bool { session?.protection.isReadOnly == true }

    public init(object: SchemaObject) {
        self.object = object
        staging.open(ChangeSet(table: object.ref, pkColumns: []), pkColumns: [], buffer: buffer)
    }

    /// The tab of `state` for a table that has another name now, with the same
    /// filter and order. `sortColumn` is what the column it is ordered by is
    /// called now, nil when that is gone.
    convenience init(following state: TableTabState, as object: SchemaObject, sortColumn: String?) {
        self.init(object: object)
        filterClause = state.filterClause
        self.sortColumn = sortColumn
        sortAscending = state.sortAscending
    }

    // MARK: - Loading

    /// Where the table's columns are read, once `load` was called.
    private var catalog: SchemaCatalog?

    public func load(session: Session, catalog: SchemaCatalog?) {
        self.catalog = catalog
        self.session = session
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
            var inputs: (byName: [String: ColumnInput], isComplete: Bool) = ([:], true)
            do {
                let detail = try await catalog.tableDetail(ref)
                // As `canEdit` and `canInsert` will have it.
                let hasKey = !ChangeSet(table: ref, columns: detail.columns).pkColumns.isEmpty
                let takesEdits = !isReadOnlyConnection && (hasKey || buffer.rowCount == 0)
                inputs = try await catalog.columnInputs(of: detail, offersValues: takesEdits)
                read = .success(detail)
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
                self.foreignKeys = detail.foreignKeys
                self.detail = detail
                let changeSet = ChangeSet(table: ref, columns: detail.columns)
                self.staging.open(changeSet, pkColumns: changeSet.pkColumns, inputs: inputs.byName, buffer: self.buffer)
                if !inputs.isComplete { self.staging.editError = GridEditStaging.unreadTypes }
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
                self.staging.openWithBlankRow()
            }
        }
    }

    /// Ignored while edits are applied: it would drop those not saved yet, and
    /// the save reads the rows it touched itself.
    public func reload(session: Session) {
        guard !isApplying else { return }
        loadedFilter = filterClause.isEmpty ? nil : filterClause
        loadedSort = sortColumn.map { ($0, sortAscending) }
        readAgain(session: session)
    }

    /// Reads with the filter and the sort of the rows shown, once `check`
    /// allows it.
    private func readAgain(session: Session, check: (@Sendable () async throws -> Void)? = nil) {
        readOwedOn = nil
        staging.reset()
        let run = StatementRun()
        buffer.consume(QueryService.selectAll(
            table: object.ref,
            on: session,
            whereClause: loadedFilter,
            orderBy: loadedSort,
            run: run,
            check: check
        ), run: run)
        if !detailLoaded, let catalog { readDetail(from: catalog) }
    }

    /// True when the read stopped at its row limit and nothing is staged.
    public var canLoadMore: Bool {
        buffer.canLoadMore && !holdsBackLoadingMore
    }

    /// Adds the next rows below the loaded ones, for the filter and sort
    /// that produced those.
    public func loadMore(session: Session) {
        guard canLoadMore else { return }
        buffer.loadMore(on: session)
    }

    /// Column-header sort. Like every read, it drops the staged edits, so a
    /// person is asked first (`WorkspaceViewModel.confirmingReread`).
    public func sort(by column: String, ascending: Bool, session: Session) {
        sortColumn = column
        sortAscending = ascending
        reload(session: session)
    }

    /// Retargets the WHERE filter and reloads (FK jump).
    public func setFilterAndReload(_ clause: String, session: Session) {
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

    /// Reads nothing unless a read was waiting for it, so that the discarded
    /// edits can be brought back.
    public func discard() {
        staging.discard()
        payOwedRead()
    }

    // MARK: - Review and save

    /// Edits applied here joined a transaction that was still open then.
    private var awaitsCommit = false

    /// Reads the table again when a rollback undid edits applied here. Going
    /// back to a savepoint leaves the transaction open, and with it the edits
    /// before the savepoint, which the rollback that ends it undoes as well.
    ///
    /// During a save it cannot be told yet whether the save was undone too,
    /// and an extra read does no harm.
    func transactionRolledBack(session: Session) {
        guard awaitsCommit || isApplying else { return }
        staging.forgetLastSave()
        awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
        readOnceNothingIsStaged(session: session)
    }

    /// The session whose rollback or import the rows do not show yet: a read
    /// discards staged edits, so it waits until they are saved or discarded.
    private var readOwedOn: Session?

    private func payOwedRead() {
        if let readOwedOn { readOnceNothingIsStaged(session: readOwedOn) }
    }

    /// Reads the rows again for a change that was not made in this tab.
    func readOnceNothingIsStaged(session: Session) {
        guard pendingCount == 0, !isApplying else {
            readOwedOn = session
            return
        }
        guard session.dialect.transactions.failedStatementBlocksTransaction || stopCostsTransaction(on: session) else {
            return readAgain(session: session)
        }
        guard !isWaitingToRead else { return }
        isWaitingToRead = true
        Task { [weak self] in await self?.readAgainWithoutFailing(session: session) }
    }

    private var isWaitingToRead = false

    /// Whether a read runs here whose stop can end the open transaction.
    private func stopCostsTransaction(on session: Session) -> Bool {
        (buffer.state == .running || buffer.isAppending) && session.mayLoseTransactionWithRead
            && SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
    }

    /// Reads the table again in a way that does not fail because of what was
    /// rolled back. The user did not ask for this read, and where a failure
    /// blocks the transaction it would cost the work that a ROLLBACK TO
    /// SAVEPOINT kept. So it waits for the read in progress, which it would
    /// otherwise cancel. Only where a failure blocks the transaction it then
    /// asks the catalog first, whose queries do not fail for a table that is
    /// not there. Nothing else runs on the connection between the question and
    /// the read. A savepoint around the read would not do: a ROLLBACK TO an
    /// older one, sent by the editor meanwhile, removes it
    /// (https://www.postgresql.org/docs/current/sql-rollback-to.html),
    /// and releasing it then fails.
    private func readAgainWithoutFailing(session: Session) async {
        while buffer.state == .running || buffer.isAppending { await buffer.waitUntilFinished() }
        isWaitingToRead = false
        guard pendingCount == 0, !isApplying else {
            readOwedOn = session
            return
        }
        guard session.dialect.transactions.failedStatementBlocksTransaction else { return readAgain(session: session) }
        let table = TableRef(database: object.database, name: object.name)
        let needed = columnsNeeded
        readAgain(session: session) {
            // Without an answer the connection or the transaction is of no
            // use anyway, and the read says why.
            guard let found = try? await session.connection.introspector.tableDetails([table]) else { return }
            if let table = found.first, needed.isSubset(of: table.columns.map(\.name)) { return }
            let message = L("The rollback removed this table or columns that were shown here.")
            throw DriverError.queryFailed(message: message, code: nil)
        }
    }

    /// The columns that reading the rows shown again can name. The filter is
    /// free text, so with one it is every column shown.
    private var columnsNeeded: Set<String> {
        guard loadedFilter != nil || loadedSort != nil else { return [] }
        // A read that found no rows brought no columns, so the ones the table
        // had when it was opened count too.
        return Set(buffer.columns.map(\.name) + (detail?.columns.map(\.name) ?? []))
    }

    /// Whether there is anything to review and no review or save going on.
    var canReview: Bool { pendingCount > 0 && !isApplying && staging.review == nil }

    /// Opens the SQL of the staged edits for review. Nothing runs before the
    /// sheet's Commit.
    func openReview(session: Session) {
        guard canReview else { return }
        staging.openReview(
            on: session, facts: undoFacts(),
            readAgain: { [weak self] in self?.everyRow(session: session, run: $0) },
            onSaved: { [weak self] in self?.noteOpenTransaction(session) }, onEnded: { [weak self] in self?.payOwedRead() }
        )
    }

    /// Opens the statements that take the last save back.
    @discardableResult
    func openUndo(session: Session) -> Task<Void, Never>? {
        guard staging.canUndoSave else { return nil }
        return staging.openUndo(
            on: session, facts: undoFacts, readAgain: { [weak self] in self?.everyRow(session: session, run: $0) },
            onSaved: { [weak self] in self?.noteOpenTransaction(session) }, onEnded: { [weak self] in self?.payOwedRead() }
        )
    }

    /// Reads them each time it is called.
    private var undoFacts: @MainActor () -> Task<UndoFacts?, Never> {
        return { [catalog, table = object.ref] in Task { await catalog?.undoFacts(of: table) } }
    }

    private func noteOpenTransaction(_ session: Session) {
        awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
    }

    /// The table read again as it was loaded, at least as many rows as are
    /// shown; nil when the user's filter is not proven to do nothing but read.
    /// Not recorded in the history, since the user did not ask for it.
    private func everyRow(session: Session, run: StatementRun) -> AsyncThrowingStream<ResultEvent, Error>? {
        if let loadedFilter {
            let sql = session.dialect.select(from: object.ref, whereClause: loadedFilter, orderBy: nil, limit: nil)
            guard EditableSelect.editableTable(for: sql, driver: session.config.driver) != nil else { return nil }
        }
        return QueryService.selectAll(
            table: object.ref, on: session, whereClause: loadedFilter, orderBy: loadedSort,
            limit: max(QueryService.defaultAutoLimit, buffer.rowCount), recordHistory: false, run: run
        )
    }
}
