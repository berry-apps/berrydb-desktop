import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// Editing state for one editor query result:
/// when the statement is a plain single-table SELECT whose primary key is in
/// the result, the grid stages edits/inserts/deletes exactly like a table tab —
/// local until they are committed in the sheet that shows their SQL.
@MainActor
@Observable
final class ResultEditState: EditableGrid {
    /// The edits staged on the rows and how they are saved.
    let staging = GridEditStaging()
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
    /// The statement whose rows are edited, and the values it ran with.
    private var sql: String?
    private var parameters: [TypedParameter] = []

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

    /// Decide whether this result maps to editable rows: a single-table SELECT
    /// (EditableSelect) over a known relational object. Full edit needs the PK
    /// present in the result; otherwise only inserts are allowed. Sets
    /// `readOnlyReason` on every rejection so the UI can explain why.
    func resolve(
        sql: String, parameters: [TypedParameter] = [], buffer: ResultBuffer, objects: [SchemaObject], catalog: SchemaCatalog?
    ) async {
        guard !resolved else { return }
        if catalog?.isReadOnly == true {
            resolved = true
            readOnlyReason = ReadOnlyText.reason
            return
        }
        self.sql = sql
        self.parameters = parameters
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
        var inputs: (byName: [String: ColumnInput], isComplete: Bool) = ([:], true)
        do {
            let detail = try await catalog.tableDetail(ref)
            inputs = try await catalog.columnInputs(of: detail)
            read = .success(detail)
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
            ChangeSet(table: ref, columns: detail.columns), pkColumns: pkPresent ? pk : [], inputs: inputs.byName, buffer: buffer
        )
        if !inputs.isComplete { staging.editError = GridEditStaging.unreadTypes }
        if pk.isEmpty {
            readOnlyReason = "Add-only: \(object.name) has no primary key (can't edit existing rows)"
        } else if !pkPresent {
            readOnlyReason = "Add-only: include the primary key (\(pk.joined(separator: ", "))) to edit rows"
        }
    }

    func discard() { staging.discard() }

    /// Opens the SQL of the staged edits for review. Nothing runs before the
    /// sheet's Commit. `rowLimit` is the automatic limit the statement ran
    /// with.
    func openReview(session: Session, rowLimit: Int?) {
        // A bare name in the statement means another table in another
        // database. The edits are bound as well: saving them and then
        // refusing to read the rows would look like a failed save.
        let session = session.requiring(database: requiredDatabase)
        staging.openReview(on: session, readAgain: { [weak self] in self?.everyRow(session: session, rowLimit: rowLimit, run: $0) })
    }

    /// The statement run again, only when it is proven to read and nothing
    /// else. Not recorded in the history, since the user did not run it.
    private func everyRow(
        session: Session, rowLimit: Int?, run: StatementRun
    ) -> AsyncThrowingStream<ResultEvent, Error>? {
        guard let sql, SQLReadProof.isPortablyReadOnly(sql, driver: session.config.driver) else { return nil }
        let shown = staging.buffer?.rowCount ?? 0
        return QueryService.execute(
            sql, on: session, autoLimit: rowLimit.map { max($0, shown) }, recordHistory: false, run: run,
            parameters: parameters
        )
    }
}
