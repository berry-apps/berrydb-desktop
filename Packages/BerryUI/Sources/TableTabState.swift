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
    public var canEdit: Bool { detailLoaded && !pkColumns.isEmpty }
    /// Inserting needs no primary key — an INSERT has no row identity to match —
    /// so an empty table is always insertable, enabling quick data entry on
 /// fresh tables (D4b).
    public var canInsert: Bool {
        detailLoaded && !buffer.columns.isEmpty && (canEdit || buffer.rowCount == 0)
    }

    public init(object: SchemaObject) {
        self.object = object
        staging.open(ChangeSet(table: object.ref, pkColumns: []), pkColumns: [], buffer: buffer)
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
                self.foreignKeys = detail.foreignKeys
                self.detail = detail
                let changeSet = ChangeSet(table: ref, columns: detail.columns)
                self.staging.open(changeSet, pkColumns: changeSet.pkColumns, buffer: self.buffer)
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
    /// the save reads the rows it touched itself.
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
    public var canLoadMore: Bool {
        buffer.canLoadMore && !holdsBackLoadingMore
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

    public func discard() { staging.discard() }

    // MARK: - Review and save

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

    /// Whether there is anything to review and no review or save going on.
    var canReview: Bool { pendingCount > 0 && !isApplying && staging.review == nil }

    /// Opens the SQL of the staged edits for review. Nothing runs before the
    /// sheet's Commit.
    func openReview(session: Session) {
        staging.openReview(on: session, readAgain: { [weak self] in self?.everyRow(session: session) }, onSaved: { [weak self] in
            self?.awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
        })
    }

    /// The table read again as it was loaded, at least as many rows as are
    /// shown; nil when the user's filter is not proven to do nothing but read.
    /// Not recorded in the history, since the user did not ask for it.
    private func everyRow(session: Session) -> AsyncThrowingStream<ResultEvent, Error>? {
        if let loadedFilter {
            let sql = session.dialect.select(from: object.ref, whereClause: loadedFilter, orderBy: nil, limit: nil)
            guard EditableSelect.editableTable(for: sql, driver: session.config.driver) != nil else { return nil }
        }
        return QueryService.selectAll(
            table: object.ref, on: session, whereClause: loadedFilter, orderBy: loadedSort,
            limit: max(QueryService.defaultAutoLimit, buffer.rowCount), recordHistory: false
        )
    }
}
