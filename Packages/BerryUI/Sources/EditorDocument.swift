import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// Result of one statement inside an editor run (one result tab per
/// statement).
@MainActor
public struct EditorResult: Identifiable {
    /// Where the rows of a result came from.
    public enum Origin: Sendable {
        /// A statement run in this tab on the session's connection.
        case run
        /// Rows stored with an artifact and shown again. Nothing ran, so the
        /// result has no measured time and its statement was never approved
        /// for this connection.
        case snapshot
    }

    public let id = UUID()
    public let sql: String
    public let buffer: ResultBuffer
    public let origin: Origin
    /// The session `sql` ran on; nil for rows that were loaded without
    /// running it.
    let sessionID: UUID?
    /// The automatic row limit of the run, nil when it had none.
    let rowLimit: Int?
    /// In-place editing over this result when it maps to a single table
 /// (D4a); stays read-only otherwise.
    let editing = ResultEditState()

    /// Whether Save for Replay is offered for this result: only a statement
    /// that ran here and finished has a measured time to keep.
    var offersSaveForReplay: Bool { origin == .run && buffer.stats != nil }

    /// Short label for the result tab.
    public var label: String {
        let flat = sql.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 32 ? String(flat.prefix(32)) + "…" : flat
    }

    /// Same rule as `TableTabState.canLoadMore`.
    var canLoadMore: Bool { buffer.canLoadMore && !editing.holdsBackLoadingMore }

    func loadMore(on session: Session) {
        guard canLoadMore else { return }
        buffer.loadMore(on: session)
    }
}

/// One SQL editor tab: document text + its result sets.
@MainActor
@Observable
public final class EditorDocument: Identifiable {
    public let id: UUID
    public var title: String
    public var text: String = ""
    public private(set) var results: [EditorResult] = []
    public var selectedResultID: EditorResult.ID?
    public private(set) var isRunning = false
    /// UTF-16 cursor location, kept in sync by the editor view (⌘↩ target).
    public var cursorLocation: Int = 0
    /// Current selection, kept in sync by the editor view. Drives the execution
    /// rule: a non-empty selection runs only the highlighted SQL, an empty
    /// one runs the whole editor.
    public var selectedRange = NSRange(location: 0, length: 0)
 /// One-shot format trigger. Bumping it asks the editor view to
    /// pretty-print in place — the view owns the caret/selection, so formatting
    /// there keeps the cursor where it was instead of resetting it.
    public var formatRequestID: Int = 0
 /// One-shot ⌘/ trigger: the editor view toggles line comments on
    /// the current selection when this changes.
    public var commentToggleRequestID: Int = 0
 /// One-shot request for this editor to take keyboard focus
    /// set when a new tab/split opens so the caret lands in the right pane.
    public var pendingFocus = false
 /// One-shot: when set alongside `pendingFocus`, the editor selects
    /// this range instead of just placing the caret — used to pre-select a
    /// saved-query snippet's placeholder so typing replaces it immediately.
    public var pendingSelection: NSRange?
 /// The saved query this editor is a view of: opening a saved
    /// query links the tab, ⌘S then updates that same record, and re-opening
    /// focuses this tab instead of spawning a copy.
    public var savedQueryID: UUID?
 /// The artifact this editor is a view of
    /// mirrors `savedQueryID`: opening an artifact links the tab and
    /// re-opening focuses it instead of spawning a copy.
    public var artifactID: UUID?
    /// The local file on disk this editor is a view of, if opened from Finder or File -> Open.
    public var fileURL: URL?
    /// Whether this editor is detached (not associated with an active database connection session).
    public var isDetached: Bool = false
 /// Automatic row cap for SELECTs. `nil` = no cap; the user can
    /// change or disable it per editor from the run bar.
    public var autoLimit: Int? = QueryService.defaultAutoLimit
 /// Column cache for completion, warmed from SchemaCatalog for the
    /// tables referenced in the document.
    public var columnsByTable: [String: [String]] = [:]
    /// Table details cache for completion, warmed from SchemaCatalog for the
    /// tables referenced in the document. Keyed by TableRef to prevent cross-schema collisions.
    public var tableDetails: [TableRef: TableDetail] = [:]

    public var initialText: String
    public var isDirty: Bool { text != initialText }

    /// Saves modifications atomically directly back to `fileURL` on disk.
    public func saveToFile() throws {
        guard let url = fileURL else { return }
        try Data(text.utf8).write(to: url, options: .atomic)
        initialText = text
    }

    /// `id` is stable across restarts — it doubles as the persistence key
 /// for editor session restore.
    public init(id: UUID = UUID(), title: String, text: String = "") {
        self.id = id
        self.title = title
        self.text = text
        self.initialText = text
    }

    public enum RunMode {
        /// Statement under the cursor, or the selection when one exists.
        case current(selection: NSRange?)
        case all
    }

    /// Executes through the single SQL path — auto-LIMIT, DangerGuard,
    /// and history come for free. Statements run sequentially; the run stops
    /// at the first failure (matching every serious SQL tool).
    /// `presenter` asks for the run's approval; tests pass their own instead
    /// of swapping the process-wide one.
    public func run(
        _ mode: RunMode, on session: Session,
        presenter: (any WritePrompter)? = QueryService.writePrompter, onCompleted: (() -> Void)? = nil
    ) {
        runStatements(statements(for: mode), on: session, autoLimit: autoLimit, presenter: presenter, onCompleted: onCompleted)
    }

    /// EXPLAIN for the statement at the cursor; plan rows land in a normal
    /// result tab. Does nothing on a session whose driver has no EXPLAIN,
    /// whatever the caller checked: the dialect's prefix there is not a plan
    /// request the server understands. Inside an open transaction it runs
    /// behind a savepoint, so a statement that cannot be explained does not
    /// cost a PostgreSQL user the work before it.
    /// `presenter` is asked when the text at the cursor makes the server run
    /// more than a plan, as in `run(_:on:presenter:onCompleted:)`.
    public func explain(
        on session: Session, analyze: Bool = false, presenter: (any WritePrompter)? = QueryService.writePrompter
    ) {
        guard session.capabilities.explain,
              let statement = statements(for: .current(selection: nil)).first else { return }
        let prefix = session.dialect.explainPrefix(analyze: analyze)
        runStatements(["\(prefix) \(statement)"], on: session, autoLimit: nil, keepsOpenTransaction: true, presenter: presenter)
    }

    private func runStatements(
        _ statements: [String], on session: Session, autoLimit: Int? = QueryService.defaultAutoLimit,
        keepsOpenTransaction: Bool = false,
        presenter: (any WritePrompter)? = QueryService.writePrompter, onCompleted: (() -> Void)? = nil
    ) {
        guard !isRunning, !statements.isEmpty else { return }

        isRunning = true
        // An earlier result may still be loading more rows.
        for result in results { result.buffer.cancel() }
        results = []
        selectedResultID = nil

        Task { [weak self] in
            guard let self else { return }

            // One approval for the whole run, on every connection: a hundred
            // DELETEs ask once, and on production a batch asks once for the
            // database name. A statement the approval did not name, such as
            // one the run never listed, still asks on its own.
            guard let authorization = await QueryService.authorize(statements, on: session, presenter: presenter) else {
                self.isRunning = false
                return
            }
            defer { authorization.finish() }

            for statement in statements {
                let buffer = ResultBuffer()
                let result = EditorResult(
                    sql: statement, buffer: buffer, origin: .run,
                    sessionID: session.id, rowLimit: autoLimit
                )
                self.results.append(result)
                if self.selectedResultID == nil {
                    self.selectedResultID = result.id
                }
                if keepsOpenTransaction {
                    let (events, run) = TransactionScope.stream(statement, on: session, authorization: authorization)
                    buffer.consume(events)
                    await buffer.waitUntilFinished()
                    // A cancelled result ends before the savepoint is undone.
                    await run.value
                } else {
                    buffer.consume(QueryService.execute(
                        statement, on: session, autoLimit: autoLimit,
                        authorization: authorization
                    ))
                    await buffer.waitUntilFinished()
                }
                self.selectedResultID = result.id
                if case .failed = buffer.state { break }
                if buffer.state == .cancelled { break }
            }
            self.isRunning = false
            onCompleted?()
        }
    }

    public func cancel(session: Session?) {
        // An idle tab has nothing on the connection to stop. While a scope
        // has it, what runs is another tab's import or edits, for which this
        // tab's statement waits, or this tab's own EXPLAIN, which ends with
        // its result.
        if isRunning, let session, session.gate.running == nil { session.connection.cancelCurrentQuery() }
        for result in results { result.buffer.cancel() }
    }

 /// Populates this tab with previously-captured result snapshots
 /// — reopening an artifact whose latest version has a
    /// `resultSnapshotJSON` shows "what did the agent actually get back"
 /// through the same result grid a live run would (one tab per
    /// statement), instead of nothing. Values are display strings only (the
    /// original typed `BerryValue`s aren't preserved past the AI tool's own
    /// bounded sample), so every value renders as `.text`/`.null`.
    public func loadSnapshotResults(_ snapshots: [(sql: String, columns: [String], rows: [[String?]])]) {
        guard !snapshots.isEmpty else { return }
        let newResults = snapshots.map { snapshot -> EditorResult in
            let buffer = ResultBuffer()
            let metas = snapshot.columns.map { ColumnMeta(name: $0, declaredType: "") }
            let values: [[BerryValue]] = snapshot.rows.map { row in row.map { $0.map(BerryValue.text) ?? .null } }
            buffer.consume(AsyncThrowingStream { continuation in
                continuation.yield(.columns(metas))
                continuation.yield(.rows(values))
                continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                continuation.finish()
            })
            return EditorResult(
                sql: snapshot.sql, buffer: buffer, origin: .snapshot, sessionID: nil, rowLimit: nil
            )
        }
        results = newResults
        selectedResultID = newResults.last?.id
    }

    /// Internal (not private) so WorkspaceViewModel can reuse this exact
 /// selection/cursor logic for the AI run_tab_statements tool.
    func statements(for mode: RunMode) -> [String] {
        switch mode {
        case .all:
            return StatementSplitter.split(text).map(\.sql)
        case .current(let selection):
            if let selection, selection.length > 0 {
                let selected = (text as NSString).substring(with: selection)
                return StatementSplitter.split(selected).map(\.sql)
            }
            if let statement = StatementSplitter.statement(at: cursorLocation, in: text) {
                return [statement.sql]
            }
            return []
        }
    }
}
