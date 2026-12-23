import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// State of one table tab: streamed rows + staged edits
/// Edits stay local (ChangeSet + display overlay)
/// until the user reviews the SQL preview and applies.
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
    public var pendingCount: Int { (staging.changeSet?.count ?? 0) + staging.filledRowCount }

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
    /// `finishApply` reads the rows again itself.
    public func reload(session: Session) {
        guard !isApplying else { return }
        discard()
        loadedFilter = filterClause.isEmpty ? nil : filterClause
        loadedSort = sortColumn.map { ($0, sortAscending) }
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

    public func discard() { staging.discard() }

 // MARK: - Apply (06)

    /// Edits applied here joined a transaction that was still open then.
    private var awaitsCommit = false

    /// Reads the table again when a rollback undid edits applied here. Staged
    /// edits are kept instead, since a reload discards them.
    func transactionRolledBack(session: Session) {
        guard awaitsCommit else { return }
        awaitsCommit = false
        if pendingCount == 0, !isApplying { reload(session: session) }
    }

    /// Must be called directly from the tap handler, before any `Task` is
    /// created — this is what makes `isApplying` (and the spinner/disabled
    /// state it drives, `BufferStatusBar`) flip instantly on tap instead of
    /// waiting for a `Task`'s turn on a possibly-busy MainActor, which
    /// otherwise reads as "the Apply button needs multiple clicks." Returns
    /// false (caller should not proceed) if there's nothing staged or a
    /// previous apply is still in flight.
    public func beginApply() -> Bool { staging.beginApply() }

    /// The async continuation of `beginApply()` — call only after it
    /// returns true, from inside a `Task`.
    public func finishApply(session: Session) async {
        let result = await staging.save(on: session)
        if case .savedInPart(let partial) = result { await keepUnapplied(partial, session: session) }
        staging.endApply()
        guard case .saved = result else { return }
        awaitsCommit = SessionStateTracker.shared.state(for: session.id).hasOpenTransaction
        reload(session: session)
    }

    /// Reads at least as many rows as were shown.
    private func keepUnapplied(_ partial: PartialApplyError, session: Session) async {
        await staging.keepUnapplied(partial, reading: QueryService.selectAll(
            table: object.ref, on: session,
            whereClause: loadedFilter, orderBy: loadedSort,
            limit: max(QueryService.defaultAutoLimit, buffer.rowCount)
        ))
    }
}
