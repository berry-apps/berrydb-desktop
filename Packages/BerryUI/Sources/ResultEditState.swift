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
final class ResultEditState: EditableGrid {
    /// The edits staged on the rows and how they are saved.
    let staging = GridEditStaging()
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
    /// The resolved base table, set for any single-table SELECT that maps to a
    /// known table — even without a PK (needed for INSERT).
    private(set) var resolvedTable: TableRef?
 /// Why the result isn't (fully) editable, for a visible hint.
    private(set) var readOnlyReason: String?

 /// Editing EXISTING rows needs a primary key to target the row (06).
    var canEdit: Bool { staging.changeSet != nil && !staging.pkColumns.isEmpty }
    /// Inserting needs no PK — allowed for any single-table result (like the
    /// table grid). Existing PK-less rows stay read-only.
    var canInsert: Bool { resolvedTable != nil }
    var pendingCount: Int { (staging.changeSet?.count ?? 0) + insertedRows.count }

    /// Decide whether this result maps to editable rows: a single-table SELECT
    /// (EditableSelect) over a known relational object. Full edit needs the PK
    /// present in the result; otherwise only inserts are allowed. Sets
    /// `readOnlyReason` on every rejection so the UI can explain why.
    func resolve(sql: String, buffer: ResultBuffer, objects: [SchemaObject], catalog: SchemaCatalog?) async {
        guard !resolved else { return }
        resolveCall += 1
        let call = resolveCall
        await buffer.waitUntilFinished()
        guard !resolved, call == resolveCall else { return }
        guard buffer.state == .complete else { resolved = true; return }
        guard let catalog else { resolved = true; readOnlyReason = "Not connected"; return }
        guard let tableName = EditableSelect.editableTable(for: sql, driver: catalog.driver) else {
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
        staging.open(
            ChangeSet(table: ref, columns: detail.columns), pkColumns: pkPresent ? pk : [], buffer: buffer
        )
        if pk.isEmpty {
            readOnlyReason = "Add-only: \(object.name) has no primary key (can't edit existing rows)"
        } else if !pkPresent {
            readOnlyReason = "Add-only: include the primary key (\(pk.joined(separator: ", "))) to edit rows"
        }
    }

    func discard() {
        staging.discard()
        showsOldRows = false
    }

    /// Discards the edits. The saved ones are drawn over old rows when the
    /// read after a partial save failed; without them the grid would look as
    /// if they had been undone, so `reread` then runs the SELECT again.
    func discard(reread: () -> AsyncThrowingStream<ResultEvent, Error>) {
        let isStale = showsOldRows
        discard()
        if isStale { staging.buffer?.consume(reread()) }
    }

    /// Applies the edits, in a transaction where the engine has them; on
    /// success clears the staging so the caller can re-run the SELECT for
    /// fresh rows. Returns whether it succeeded. When some edits were saved
    /// before one failed, only the others stay staged, and `reread` runs the
    /// SELECT again for at least the given number of rows.
    func apply(
        session: Session, reread: (Int) -> AsyncThrowingStream<ResultEvent, Error>
    ) async -> Bool {
        guard staging.beginApply() else { return false }
        defer { staging.endApply() }
        switch await staging.save(on: session) {
        case .saved:
            discard()
            return true
        case .refused:
            return false
        case .savedInPart(let partial):
            showsOldRows = true
            await staging.keepUnapplied(partial, reading: reread(staging.buffer?.rowCount ?? 0)) { [self] in
                showsOldRows = false
            }
            return false
        }
    }
}
