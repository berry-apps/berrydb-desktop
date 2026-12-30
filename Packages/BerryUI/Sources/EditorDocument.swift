import AppKit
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
        /// The plan of a statement, which itself was not run.
        case plan
        /// Rows stored with an artifact and shown again. Nothing ran, so the
        /// result has no measured time and its statement was never approved
        /// for this connection.
        case snapshot
    }

    public let id = UUID()
    /// The text that was sent. For a plan of SQL Server, which is switched to
    /// showing plans, that is the explained statement itself.
    public let sql: String
    public let buffer: ResultBuffer
    public let origin: Origin
    /// The session `sql` ran on; nil for rows that were loaded without
    /// running it.
    let sessionID: UUID?
    /// The automatic row limit the statement was sent with, nil when it had none.
    let rowLimit: Int?
    /// Nothing was sent: the text could not be read as statements.
    var isRefused = false
    /// The values it was sent with, by the names in `sql`.
    var parameters: [TypedParameter] = []
    /// The plan this result is, on an engine whose plans BerryDB reads. Nil
    /// for rows, and for the plan of any other engine, which is shown as the
    /// rows it came in.
    var plan: PlanResult?
    /// The round before it in a repeated batch returned rows, so the tab
    /// stays while the rows of this one are on their way.
    var followsResultSet = false
    /// In-place editing over this result when it maps to a single table
 /// (D4a); stays read-only otherwise.
    let editing = ResultEditState()

    /// Whether Save for Replay is offered for this result: only a statement
    /// that ran here and finished has a measured time to keep. One with
    /// parameters could not be run again, since its values are not stored.
    var offersSaveForReplay: Bool { origin == .run && buffer.stats != nil && parameters.isEmpty }

    /// The start of the statement on one line, for the run log and the error
    /// panel, without its passwords and the comments before it, which can be
    /// the same for many statements. A plan is always named as one, also where the text that
    /// was sent is the statement itself, which would read as if it had run.
    func label(driver: DriverID?) -> String {
        let start = SQLSecretRedactor.redact(String(sql.prefix(2_000)), driver: driver)
        let first = SQLLexer.lex(start, driver: driver).statements.first?.tokens.first?.range.lowerBound
        let line = start[(first ?? start.startIndex)...].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return origin == .plan && !line.lowercased().hasPrefix("explain") ? "EXPLAIN " + line : line
    }

    /// Same rule as `TableTabState.canLoadMore`.
    var canLoadMore: Bool { buffer.canLoadMore && !editing.holdsBackLoadingMore }

    func loadMore(on session: Session) {
        guard canLoadMore else { return }
        buffer.loadMore(on: session)
    }

    /// Finds the table behind the rows for in-place editing. The rows of a
    /// plan are never a table's, whatever `sql` names.
    func resolveEditing(objects: [SchemaObject], catalog: SchemaCatalog?) async {
        guard origin != .plan else { return }
        await editing.resolve(sql: sql, parameters: parameters, buffer: buffer, objects: objects, catalog: catalog)
    }
}

/// One SQL editor tab: document text + its result sets.
@MainActor
@Observable
public final class EditorDocument: Identifiable {
    public let id: UUID
    public var title: String
    public var text: String = "" {
        didSet {
            if let mark { self.mark = mark.moved(from: oldValue, to: text) }
            textChanged()
        }
    }
    var proposalPlace = ProposalPlace()
    public private(set) var results: [EditorResult] = []
    public private(set) var isRunning = false
    /// How many statements the last run came to, each round of a repeated
    /// batch counted. A plan is not a run.
    private(set) var startedCount = 0
    /// The rows and the time of the rounds whose results the next one has
    /// taken the place of.
    @ObservationIgnored private var earlierRounds = (rows: 0, time: Duration.zero)
    /// How many statements the last run left out, after a failure or a stop.
    private(set) var notRunCount = 0
    /// The line the last run failed on, as it was when the run began.
    private(set) var failurePlace: ErrorExcerpt?
    /// The text it was found in.
    @ObservationIgnored private(set) var failedText: String?
    /// Where the failed statement stands in `text`, until it is edited.
    private var mark: ErrorMark?
    /// What the editor marks.
    var errorMark: ErrorMark? {
        guard var mark, let failure = failedResult?.failure else { return nil }
        mark.message = String(failure.message.prefix(1_000))
        return mark
    }
    /// Whether the last run started a statement that can have changed the
    /// list of tables.
    @ObservationIgnored private(set) var mayHaveChangedSchema = false
    let parameters = EditorParameters()
    /// The statement Run takes at the caret, for the mark beside it.
    var statementAtCaret: NSRange?
    /// What is open in the results pane.
    var pane = ResultPaneState()
    /// The statements of the run in progress, each once, plans apart.
    @ObservationIgnored private var running: (statements: [String], driver: DriverID)?
    /// Whether the run in progress has a statement that changes something
    /// beside the session. Read from the text on each call.
    ///
    /// SQLite writes what ANALYZE finds into tables of the file
    /// (https://www.sqlite.org/lang_analyze.html), so there it counts as a
    /// change. Whether to ask before it runs is decided elsewhere, from its
    /// effect alone.
    var isChangingData: Bool {
        guard isRunning, let running else { return false }
        return running.statements.contains { sql in
            DangerGuard.classify(sql, driver: running.driver).contains {
                switch $0.effect {
                case .statistics: running.driver == .sqlite || running.driver == .libsql
                case .read, .lockingRead, .sessionState, .transactionControl: false
                default: true
                }
            }
        }
    }
    /// By result. Cancelled when the user stops the run or closes the tab: a
    /// large plan takes a while to read.
    @ObservationIgnored private var planReadings: [EditorResult.ID: Task<PlanResult.Reading, Never>] = [:]

    /// A statement to measure that the user is told about before it runs.
    var measurementToReview: MeasurementReview?
    /// The statement that was measured last.
    @ObservationIgnored private var measured: MeasurementReview?
    /// A test gives it a scripted driver.
    @ObservationIgnored var measurementDriver: @Sendable (DriverID) -> (any DatabaseDriver.Type)? = { DriverRegistry.driverType(for: $0) }
    /// Ends the measurement in progress, which is then rolled back.
    @ObservationIgnored private var measuring: MeasurementStop?

    struct MeasurementReview: Identifiable {
        let id = UUID()
        let measurement: StatementMeasurement
        fileprivate let source: StatementSplitter.Statement
        fileprivate let script: Script
    }

    /// Whether a statement is running that was sent without the row limit
    /// that is set.
    var isSentWithoutLimit: Bool {
        isRunning && autoLimit != nil && results.last.map { $0.origin == .run && $0.rowLimit == nil } ?? false
    }

    /// Whether there is nothing but plans, so no run to report on.
    var hasOnlyPlans: Bool {
        !results.isEmpty && results.allSatisfy { $0.plan != nil && $0.origin == .plan }
    }
    /// The results whose Save for Replay has not ended. Kept here because
    /// the view's own state is lost when its tab is left and shown again.
    private(set) var savingForReplay: Set<EditorResult.ID> = []
    /// How often `stop` or `cancel` was called. A run compares it with the
    /// count at its own start before each thing it sends: between two
    /// statements there is no result left that they could end.
    @ObservationIgnored private var stops = 0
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
    /// Why the last Format left the text as it was. Shown above the editor
    /// until the text changes, another Format works or it is closed.
    var formatNotice: FormatNotice?
    /// The text holds a password and was not stored, because there is no key
    /// to encrypt it with. Shown above the editor until it is stored again.
    var lacksTextKey = false
 /// One-shot ⌘/ trigger: the editor view toggles line comments on
    /// the current selection when this changes.
    public var commentToggleRequestID: Int = 0
    /// Opens the Go to Line box of the editor view when it changes.
    public var goToLineRequestID: Int = 0
 /// One-shot request for this editor to take keyboard focus
    /// set when a new tab/split opens so the caret lands in the right pane.
    public var pendingFocus = false
 /// One-shot: when set alongside `pendingFocus`, the editor selects
    /// this range instead of just placing the caret — used to pre-select a
    /// saved-query snippet's placeholder so typing replaces it immediately.
    public var pendingSelection: NSRange?
    /// One-shot, as `pendingFocus`.
    var pendingEdit: PendingEdit?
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
    public var autoLimit: Int? = DefaultRowLimit.current()
 /// Column cache for completion, warmed from SchemaCatalog for the
    /// tables referenced in the document.
    public var columnsByTable: [String: [String]] = [:]
    /// Table details cache for completion, warmed from SchemaCatalog for the
    /// tables referenced in the document. Keyed by TableRef to prevent cross-schema collisions.
    public var tableDetails: [TableRef: TableDetail] = [:]

    /// The text as a file, a saved query or an artifact holds it, or as the
    /// tab was opened with.
    public var initialText: String
    /// Whether the tab was opened with a text the server gave. That can hold
    /// data values, so it is not stored until the user makes it their own by
    /// changing it.
    var holdsServerText = false
    /// Whether that text is still there as the server gave it.
    var showsServerText: Bool { holdsServerText && text == initialText }
    /// Whether closing the tab loses text. An empty text is nothing to lose,
    /// except in place of what a file holds.
    public var isDirty: Bool {
        guard text != initialText else { return false }
        return fileURL != nil || !text.allSatisfy(\.isWhitespace)
    }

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
        proposalPlace = ProposalPlace()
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
    /// of swapping the process-wide one. `objects` are the tables and views of
    /// the session, with which the plan of a typed EXPLAIN is read.
    public func run(
        _ mode: RunMode, on session: Session, objects: [SchemaObject] = [],
        presenter: (any WritePrompter)? = QueryService.writePrompter, onCompleted: (() -> Void)? = nil
    ) {
        do {
            let script = try runnable(mode, driver: session.config.driver)
            runStatements(
                script, on: session, objects: objects, autoLimit: autoLimit, presenter: presenter,
                onCompleted: onCompleted
            )
        } catch {
            show(error, on: session, origin: .run)
        }
    }

    /// `run(_:on:objects:presenter:onCompleted:)` inside `transaction`, which opens
    /// one first when it is in manual mode. A text that sends nothing opens
    /// none, and neither does a run that is not approved: its locks and its
    /// snapshot would stay until a Commit or Rollback for a run that did not
    /// happen.
    func run(
        _ mode: RunMode, on session: Session, objects: [SchemaObject] = [], within transaction: TransactionController,
        presenter: (any WritePrompter)? = QueryService.writePrompter, onCompleted: (() -> Void)? = nil
    ) async {
        guard !isRunning else { return }
        do {
            let script = try runnable(mode, driver: session.config.driver)
            guard !script.statements.isEmpty else { return }
            let stops = self.stops
            // The run ends here. Looked at again later, the connection could be
            // back, and the statements would be saved without their BEGIN.
            guard session.canSend else { throw DriverError.notSent(.connectionDown) }
            let connection = session.tieRun()
            // Asked here, so that a declined run has sent nothing yet.
            guard let authorization = await script.authorize(on: session, presenter: presenter) else { return connection.end() }
            guard stops == self.stops, await connection.run({ await transaction.beginIfNeeded(session: session) }),
                  stops == self.stops, !Task.isCancelled, !isRunning else {
                connection.end()
                return authorization.finish()
            }
            runStatements(
                script, on: session, objects: objects, autoLimit: autoLimit, presenter: presenter,
                authorization: authorization, tiedTo: connection, onCompleted: onCompleted
            )
        } catch {
            show(error, on: session, origin: .run)
        }
    }

    /// The plan the server estimates for the statement at the cursor; its
    /// rows land in a normal result tab, and so does the reason when none is
    /// asked for. Does nothing on a session whose driver has no EXPLAIN. An
    /// open transaction is left as it was; `QueryService.capturePlan` says how.
    /// `router` chooses the connection the plan is made on; without one it is
    /// the session's own.
    /// `presenter` is asked when the text at the cursor makes the server run
    /// more than a plan, as in `run(_:on:objects:presenter:onCompleted:)`.
    /// `objects` are the tables and views of the session, by which the names
    /// in the plan are told apart. Where the server plans no write, the plan
    /// is that of `ReadOfWrite`, and says so.
    public func explain(
        on session: Session, through router: PlanRouter? = nil, objects: [SchemaObject] = [],
        presenter: (any WritePrompter)? = QueryService.writePrompter
    ) {
        guard !isRunning, session.capabilities.explain, let (script, atCaret) = statementToPlan(on: session) else { return }
        let query = Result { try QueryService.readToPlan(insteadOf: atCaret.sql, on: session) }
        let read = try? query.get()
        let statement = read?.sql ?? atCaret.sql
        startRun()
        let given = script.values.ofStatements.first ?? []
        let values = read?.binding(from: given) ?? given
        let plan = planResult(of: statement, on: session, with: values, standsForWrite: read != nil)

        let stops = self.stops
        Task { [weak self] in
            guard let self else { return }
            defer { self.isRunning = false }
            var steps: PlanSteps
            do {
                _ = try query.get()
                steps = try QueryService.planSteps(for: statement, detail: .structured, on: session)
                steps.binding = values
                steps.needsReadOnlyConnection = read != nil
            } catch {
                await self.showPlan(plan, of: statement, on: session, objects: objects, from: Task { throw error })
                return
            }
            var authorization: WriteAuthorization?
            if !steps.switchesSession {
                authorization = await QueryService.authorize(
                    [steps.plan], on: session, presenter: script.presenter(presenter)
                )
                guard authorization != nil else { return }
            }
            guard stops == self.stops else {
                authorization?.finish()
                return
            }
            await self.showPlan(
                plan, of: steps.plan, on: session, objects: objects,
                from: Self.capture(steps, on: session, through: router, authorization: authorization), through: router,
                parameters: values
            )
            self.findPlace(of: atCaret, sent: steps.plan, in: script, on: session)
        }
    }

    /// The statement at the cursor with its values. Shows the reason when the
    /// text cannot be cut into statements or a parameter has no value.
    private func statementToPlan(on session: Session) -> (Script, StatementSplitter.Statement)? {
        do {
            let script = try runnable(.current(selection: nil), driver: session.config.driver)
            return script.statements.first.map { (script, $0) }
        } catch {
            show(error, on: session, origin: .plan)
            return nil
        }
    }

    /// Runs the statement at the cursor to measure its steps, and rolls it
    /// back. A write, and a statement that will not see everything the session
    /// has, is shown to the user first (`measurementToReview`).
    func measure(
        on session: Session, through router: PlanRouter? = nil, objects: [SchemaObject] = [], presenter: (any WritePrompter)? = QueryService.writePrompter
    ) {
        guard !isRunning, let (script, atCaret) = statementToPlan(on: session) else { return }
        // The results stay until there is something to replace them.
        isRunning = true
        let stops = self.stops
        Task { [weak self] in
            let values = script.values.ofStatements.first ?? []
            let prepared = Task { try await StatementMeasurement.prepare(atCaret.sql, binding: values, on: session) }
            let outcome = await prepared.result
            guard let self else { return }
            self.isRunning = false
            guard stops == self.stops else { return }
            switch outcome {
            case .success(let measurement):
                let review = MeasurementReview(measurement: measurement, source: atCaret, script: script)
                if measurement.isWrite || !measurement.unseen.isEmpty {
                    self.measurementToReview = review
                } else {
                    self.measure(
                        review, within: StatementMeasurement.defaultLimit, on: session, through: router, objects: objects,
                        presenter: presenter
                    )
                }
            case .failure(let error):
                self.startRun()
                let plan = self.planResult(of: atCaret.sql, on: session)
                await self.showPlan(plan, of: atCaret.sql, on: session, objects: objects, from: Task { throw error })
                self.isRunning = false
            }
        }
    }

    /// Runs what the user was told about, for at most `limit`.
    func measure(
        _ review: MeasurementReview, within limit: Duration, on session: Session, through router: PlanRouter? = nil,
        objects: [SchemaObject] = [], presenter: (any WritePrompter)? = QueryService.writePrompter
    ) {
        guard !isRunning else { return }
        isRunning = true
        measured = review
        let measurement = review.measurement, stops = self.stops
        Task { [weak self] in
            let approved = await measurement.authorize(on: session, presenter: review.script.presenter(presenter))
            guard let self else {
                approved?.finish()
                return
            }
            defer { self.isRunning = false }
            guard let authorization = approved else { return }
            guard stops == self.stops else { return authorization.finish() }
            self.startRun()
            let values = review.script.values.ofStatements.first ?? []
            var plan = self.planResult(of: measurement.statement, on: session, with: values)
            plan?.work = .measuring
            let stop = MeasurementStop()
            self.measuring = stop
            defer { self.measuring = nil }
            let undoing: @Sendable () -> Void = { [weak self] in Task { await self?.showUndoing(of: stop) } }
            await self.showPlan(
                plan, of: measurement.statement, on: session, objects: objects,
                from: Task { [measurementDriver] in
                    try await measurement.run(
                        on: session, limit: limit, authorization: authorization, stop: stop, undoing: undoing,
                        driverType: measurementDriver
                    )
                },
                through: router, measurement: measurement, parameters: values
            )
            self.findPlace(of: review.source, sent: measurement.statement, in: review.script, on: session)
        }
    }

    private func showUndoing(of stop: MeasurementStop) {
        guard measuring === stop, !stop.isLeft, let last = results.indices.last else { return }
        results[last].plan?.work = .undoing(isWrite: measured?.measurement.isWrite == true)
    }

    /// Asks once more about the statement that was measured last.
    func reviewMeasurementAgain() {
        guard !isRunning else { return }
        measurementToReview = measured
    }

    /// Stores a run for replay, given its statement, the time it took in
    /// milliseconds, where its rows came from, its automatic row limit, the
    /// database it ran in and the user's note.
    typealias ReplaySave = @MainActor (
        _ sql: String, _ durationMS: Double, _ origin: EditorResult.Origin, _ rowLimit: Int?,
        _ database: StatementDatabase, _ note: String?
    ) async -> ReplaySaveOutcome

    /// Saves the finished run of `result` through `save`. Nil, and nothing is
    /// saved, while an earlier save of it is running, which a second one
    /// would duplicate, and for a result without a measured time.
    func saveForReplay(_ result: EditorResult, note: String? = nil, through save: ReplaySave) async -> ReplaySaveOutcome? {
        guard let duration = result.buffer.stats?.duration.components,
              savingForReplay.insert(result.id).inserted
        else { return nil }
        defer { savingForReplay.remove(result.id) }
        let milliseconds = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
        return await save(result.sql, milliseconds, result.origin, result.rowLimit, result.buffer.database, note)
    }

    private func showPlan(
        _ plan: PlanResult?, of sql: String, on session: Session, objects: [SchemaObject],
        from capture: Task<MeasuredStatement, any Error>, through router: PlanRouter? = nil, measurement: StatementMeasurement? = nil,
        parameters: [TypedParameter] = []
    ) async {
        let buffer = ResultBuffer()
        let result = EditorResult(
            sql: sql, buffer: buffer, origin: .plan, sessionID: session.id, rowLimit: nil, parameters: parameters, plan: plan
        )
        results.append(result)
        if plan != nil {
            // Explain was pressed to see the plan, whatever was open before.
            pane.open(nil)
            pane.showsPlanGrid = false
        }
        // A measurement is not cancelled but told to stop, and then says how
        // it ended.
        buffer.consume(Self.events(of: capture, cancels: measurement == nil))
        await buffer.waitUntilFinished()
        if measurement != nil, let index = results.firstIndex(where: { $0.id == result.id }) {
            results[index].plan?.work = .planning
            if case .failed = buffer.state {
                results[index].plan?.isRolledBack = measurement?.isWrite == true && measuring?.wasSent == true
            }
            // From here on, Stop ends the reading of the plan. A second click
            // on Stop Waiting does not.
            if measuring?.isLeft != true { measuring = nil }
        }
        if buffer.state == .complete, let index = results.firstIndex(where: { $0.id == result.id }) {
            switch await capture.result {
            case .success(let measured):
                results[index].plan?.isForAnyValue = measured.plan.leavesOutValues
                guard let warning = measured.unconfirmed.map({ MeasurementNotice($0) }) else { break }
                results[index].plan?.warning = warning
                NSAccessibility.announce("\(title): \(warning.title)")
            case .failure(let error):
                guard let notice = MeasurementNotice(error, of: measurement, engine: session.driverDisplayName) else { break }
                results[index].plan?.reading = .notMeasured(notice)
                NSAccessibility.announce("\(title): \(notice.title)")
                return
            }
        }
        openFailure(of: result, on: session)
        await readPlan(of: result.id, on: session, objects: objects)
        guard let router, let plan, let index = results.firstIndex(where: { $0.id == result.id }),
              results[index].plan?.kept != nil
        else { return }
        let (statement, standsForWrite) = (plan.statement, plan.standsForWrite)
        // The plan is on screen already, and does not wait for this.
        Task { [weak self] in
            guard let version = await router.serverVersion(of: session), let self,
                  let index = self.results.firstIndex(where: { $0.id == result.id })
            else { return }
            self.results[index].plan?.kept?.setServer(version: version)
            let mayMeasure = StatementMeasurement.mayMeasure(statement, driver: session.config.driver, version: version)
            self.results[index].plan?.canBeMeasured = !standsForWrite && mayMeasure
        }
    }

    /// The plan of `statement` before it has arrived; nil on an engine whose
    /// plans are shown as rows.
    private func planResult(
        of statement: String, on session: Session, with values: [TypedParameter] = [], standsForWrite: Bool = false
    ) -> PlanResult? {
        guard PlanReader.format(of: session.config.driver) != nil else { return nil }
        let limited = QueryService.limited(
            statement, dialect: session.dialect, driver: session.config.driver, limit: autoLimit
        )
        var plan = PlanResult(
            statement: statement, session: session, missingRowLimit: standsForWrite ? nil : limited.addedLimit
        )
        plan.standsForWrite = standsForWrite
        plan.isGivenValues = !values.isEmpty
        return plan
    }

    /// Reads the rows of the result `id` as a plan. The result is looked up
    /// again afterwards, since a new run can have replaced it meanwhile.
    private func readPlan(of id: EditorResult.ID, on session: Session, objects: [SchemaObject]) async {
        guard let result = results.first(where: { $0.id == id }), let plan = result.plan,
              result.buffer.state == .complete, let format = PlanReader.format(of: session.config.driver)
        else { return }
        let raw = RawPlan(format: format, columns: result.buffer.columns, rows: result.buffer.rows)
        let task = Task {
            let schema = await PlanReader.schema(for: plan.statement, objects: objects, on: session)
            return await PlanResult.read(
                raw, statement: plan.statement, objects: objects, schema: schema, driver: session.config.driver,
                tables: { await PlanReader.tablesReadWhole(in: $0, schema: schema, on: session) }
            )
        }
        planReadings[id] = task
        let reading = await task.value
        planReadings[id] = nil
        guard let index = results.firstIndex(where: { $0.id == id }) else { return }
        results[index].plan?.reading = reading
        guard case .plan = reading else { return }
        results[index].plan?.canBeMeasured = !plan.standsForWrite && StatementMeasurement.mayMeasure(
            plan.statement, driver: session.config.driver, version: session.serverVersion.known
        )
        results[index].plan?.kept = KeptPlan(
            raw, of: plan.statement, on: session, version: session.serverVersion.known, takenAt: plan.requestedAt
        )
        if plan.standsForWrite { results[index].plan?.kept?.standsForWrite = true }
    }

    /// Shows why nothing was sent, where the result would be. The result
    /// names the line the reason is about.
    private func show(_ refusal: any Error, on session: Session, origin: EditorResult.Origin) {
        guard !isRunning else { return }
        if refusal is ValuesMissing {
            NSAccessibility.announce("\(title): \(L("Nothing was run. Fill in the marked parameters."))")
            return
        }
        startRun()
        let buffer = ResultBuffer()
        let result = EditorResult(
            sql: refusedLine(of: refusal), buffer: buffer, origin: origin, sessionID: session.id, rowLimit: nil, isRefused: true
        )
        results.append(result)
        buffer.consume(AsyncThrowingStream { $0.finish(throwing: refusal) })
        Task {
            await buffer.waitUntilFinished()
            openFailure(of: result, on: session)
            // Only now, or a run that starts first would have its pane opened
            // for this reason.
            isRunning = false
        }
    }

    /// Opens the reason when `result` failed, whatever was open before. The
    /// keyboard stays in the editor, so VoiceOver is told.
    private func openFailure(of result: EditorResult, on session: Session) {
        guard let failure = result.failure?.masked(in: result.sql, driver: session.config.driver) else { return }
        result.buffer.failure = failure
        pane.open(.error(result.id))
        NSAccessibility.announce(announcement(of: failure))
    }

    /// Names the tab, which need not be the one in front.
    func announcement(of failure: QueryFailure) -> String {
        let place = failurePlace.map { ". " + $0.place } ?? ""
        return "\(failure.name), \(title): \(failure.message.prefix(200))\(place)"
    }

    private func refusedLine(of refusal: any Error) -> String {
        let lines = text.components(separatedBy: "\n")
        let line = (refusal as? ScriptRefusal)?.lineNumber ?? (refusal as? ParameterRefusal)?.lineNumber
        guard let number = line, lines.indices.contains(number - 1) else {
            return String(text.prefix(200))
        }
        return lines[number - 1].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A plan as the events of a result, so that a tab shows it running and
    /// can cancel it. Cancelled, the tab is free at once; the connection is
    /// when the server has answered.
    private static func events(of capture: Task<MeasuredStatement, any Error>, cancels: Bool) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    let plan = try await capture.value.plan
                    continuation.yield(.columns(plan.columns))
                    continuation.yield(.rows(plan.rows))
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: plan.duration)))
                    continuation.finish()
                } catch where error is MeasurementEnded || error is MeasurementRefused {
                    // The reason takes the place of the plan.
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { termination in
                if cancels, case .cancelled = termination { capture.cancel() }
            }
        }
    }

    private static func capture(
        _ steps: PlanSteps, on session: Session, through router: PlanRouter?, authorization: WriteAuthorization?
    ) -> Task<MeasuredStatement, any Error> {
        Task {
            defer { authorization?.finish() }
            guard let router else {
                return MeasuredStatement(plan: try await QueryService.capturePlan(steps, on: session, authorization: authorization))
            }
            return MeasuredStatement(plan: try await router.capture(steps, on: session, authorization: authorization))
        }
    }

    private func startRun() {
        isRunning = true
        // An earlier result may still be loading more rows.
        for result in results { result.buffer.cancel() }
        results = []
        (startedCount, notRunCount) = (0, 0)
        earlierRounds = (rows: 0, time: .zero)
        mayHaveChangedSchema = false
        failurePlace = nil
        failedText = nil
        mark = nil
    }

    /// Finds and marks the place of the failure, if `statement` failed. Once,
    /// since it reads the whole text.
    private func findPlace(of statement: StatementSplitter.Statement, sent: String, in script: Script, on session: Session) {
        failurePlace = failedResult?.failure.flatMap {
            ErrorExcerpt($0, of: statement, sent: sent, in: script.text, driver: session.config.driver)
        }
        failedText = failurePlace.map { _ in script.text }
        guard failedResult?.failure?.isAboutStatement == true else { return }
        // The text can have been edited while the statement ran.
        mark = ErrorMark(
            statement, place: failurePlace?.range, among: script.surroundings(session.config.driver), in: script.text,
            driver: session.config.driver
        )?.moved(from: script.text, to: text)
    }

    private func runStatements(
        _ script: Script, on session: Session, objects: [SchemaObject],
        autoLimit: Int? = QueryService.defaultAutoLimit,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        authorization given: WriteAuthorization? = nil, tiedTo tied: RunConnection? = nil, onCompleted: (() -> Void)? = nil
    ) {
        guard !isRunning, !script.statements.isEmpty else {
            tied?.end()
            return
        }

        startRun()
        running = (script.sql.uniqued(), session.config.driver)

        let stops = self.stops
        // The question can stay open, and a plan can take long to read, while
        // the connection is lost and replaced.
        let connection = tied ?? session.tieRun()
        Task { [weak self] in
            defer { connection.end() }
            guard let self else { return }
            defer { self.running = nil }

            // One approval for the whole run, on every connection: a hundred
            // DELETEs ask once, and on production a batch asks once for the
            // database name. A statement the approval did not name, such as
            // one the run never listed, still asks on its own.
            var approved = given
            // Without a connection the first statement ends with that, and
            // nothing is asked.
            if given == nil, session.canSend, !connection.isLost {
                approved = await script.authorize(on: session, presenter: presenter)
                guard approved != nil else {
                    self.isRunning = false
                    return
                }
            }
            let authorization = approved
            defer { authorization?.finish() }

            // The result and the history of a repeated statement, by where
            // it stands.
            var rounds: [Int: (index: Int, history: RepeatedRounds?)] = [:]
            let repeated = QueryService.historySink.map { RepeatedRun(into: $0) }
            for (source, values) in zip(script.statements, script.values.ofStatements) {
                let statement = source.sql
                guard stops == self.stops else { break }
                let buffer = ResultBuffer()
                let limited = QueryService.limited(
                    statement, dialect: session.dialect, driver: session.config.driver, limit: autoLimit
                )
                let result = EditorResult(
                    sql: statement, buffer: buffer, origin: .run,
                    sessionID: session.id, rowLimit: limited.addedLimit, parameters: values
                )
                // The next round takes the place of the last one.
                if let round = rounds[source.range.location] {
                    self.showNextRound(result, at: round.index)
                } else {
                    if source.repeats > 1 {
                        rounds[source.range.location] = (index: self.results.count, history: repeated?.rounds(source.repeats))
                    }
                    self.results.append(result)
                    if Self.changesSchema(statement) { self.mayHaveChangedSchema = true }
                }
                self.startedCount += 1
                let run = StatementRun()
                let history = rounds[source.range.location]?.history
                let events = connection.start {
                    QueryService.execute(
                        statement, on: session, autoLimit: autoLimit,
                        authorization: authorization, run: run, parameters: values, history: history
                    )
                }
                buffer.consume(events, rowLimit: limited.rowsToKeep, run: run)
                await buffer.waitUntilFinished()
                if result.failure != nil {
                    self.findPlace(of: source, sent: limited.sql, in: script, on: session)
                    break
                }
                if PlanReader.isPlan(buffer.columns, buffer.rows, of: statement, driver: session.config.driver),
                   let index = self.results.firstIndex(where: { $0.id == result.id }) {
                    var plan = PlanResult(statement: statement, session: session)
                    plan.isGivenValues = !values.isEmpty
                    self.results[index].plan = plan
                    await self.readPlan(of: result.id, on: session, objects: objects)
                }
                if buffer.state == .cancelled { break }
            }
            repeated?.finish()
            self.notRunCount = script.statements.count - self.startedCount
            if let failed = self.failedResult { self.openFailure(of: failed, on: session) }
            self.isRunning = false
            onCompleted?()
        }
    }

    /// Puts `next` in the place of the last round of its statement, and keeps
    /// it open when that one was.
    func showNextRound(_ next: EditorResult, at index: Int) {
        let last = results[index]
        earlierRounds.rows += last.buffer.rowCount
        earlierRounds.time += last.buffer.stats?.duration ?? .zero
        var shown = next
        shown.followsResultSet = last.isResultSet
        results[index] = shown
        if pane.selected == ResultTabKey.result(last.id) { pane.selected = .result(next.id) }
    }

    /// The rows that the last run returned, those of every round included.
    var returnedRowCount: Int { results.reduce(earlierRounds.rows) { $0 + $1.buffer.rowCount } }

    /// The time its statements took, that of every round included.
    var totalTime: Duration {
        let times = results.compactMap { $0.buffer.stats?.duration }
        return times.reduce(earlierRounds.time, +)
    }

    private static func changesSchema(_ sql: String) -> Bool {
        let upper = sql.uppercased()
        return ["CREATE ", "DROP ", "ALTER ", "TRUNCATE ", "RENAME "].contains { upper.contains($0) }
    }

    /// Stops the run for the user, who then sees how its statement ended.
    /// Called again, it leaves without waiting for that.
    public func stop() {
        guard let measuring else { return end { $0.stop() } }
        guard !measuring.isLeft else { return }
        if case .undoing? = results.last?.plan?.work { return measuring.leave() }
        stops += 1
        if measuring.stop() { showUndoing(of: measuring) }
    }

    /// Stops the run for a tab that closes, and leaves at once.
    public func cancel() {
        measuring?.stop()
        measuring?.leave()
        end { $0.cancel() }
    }

    private func end(_ stop: (ResultBuffer) -> Void) {
        stops += 1
        for result in results { stop(result.buffer) }
        for reading in planReadings.values { reading.cancel() }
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
    }

    /// Internal (not private) so WorkspaceViewModel can reuse this exact
 /// selection/cursor logic for the AI run_tab_statements tool.
    /// The text is read by the rules of `driver`. Throws a `ScriptRefusal`
    /// when these cannot tell where a statement ends.
    /// Throws `ParametersForUser` for one with parameters, whose values are
    /// the user's, and `RepeatedBatchForUser` for a batch that writes and
    /// runs several times.
    func statements(for mode: RunMode, driver: DriverID?) throws -> [String] {
        let script = try self.script(for: mode, driver: driver), statements = script.sql
        let repeated = script.statements.filter { $0.repeats > 1 }.map(\.sql).uniqued()
        guard repeated.allSatisfy({ ReadOnlyMode.refusal(of: $0, driver: driver) == nil }) else {
            throw RepeatedBatchForUser(counts: script.batchRepeats)
        }
        let names = statements.flatMap { StatementParameters.uses(in: $0, driver: driver).map(\.name) }
        guard names.isEmpty else { throw ParametersForUser(names: names.uniqued()) }
        return statements
    }

    /// The statements of `mode` with the values they run with.
    private func runnable(_ mode: RunMode, driver: DriverID) throws -> Script {
        var script = try self.script(for: mode, driver: driver)
        script.values = try parameters.values(for: script.statements, in: text, driver: driver)
        return script
    }

    /// Statements with the text they were cut from, which can change while
    /// they run.
    fileprivate struct Script {
        let text: String
        let statements: [StatementSplitter.Statement]
        /// Whether `statements` are all there are in `text`.
        let isWhole: Bool
        var values = EditorParameters.Values()
        var sql: [String] { statements.map(\.sql) }

        /// The counts after `GO`, each once.
        var batchRepeats: [Int] { statements.map(\.repeats).filter { $0 > 1 }.uniqued() }

        /// `presenter`, told the values.
        func presenter(_ base: (any WritePrompter)?) -> (any WritePrompter)? {
            guard let base, !values.shown.isEmpty else { return base }
            return RunPrompter(base: base, values: values.shown)
        }

        /// One approval for the whole run.
        @MainActor
        func authorize(on session: Session, presenter base: (any WritePrompter)?) async -> WriteAuthorization? {
            await QueryService.authorize(sql, batchRepeats: batchRepeats, on: session, presenter: self.presenter(base))
        }

        /// All statements of `text`, also those that were not to run. None
        /// when it cannot be cut.
        func surroundings(_ driver: DriverID?) -> [StatementSplitter.Statement] {
            isWhole && !statements.contains { $0.repeats > 1 } ? statements : (try? StatementSplitter.split(text, driver: driver, listsRounds: false)) ?? []
        }
    }

    /// The selected text, or the statement at the caret.
    func currentStatement(driver: DriverID?) throws -> String {
        try script(for: .current(selection: selectedRange), driver: driver).sql.joined(separator: ";\n")
    }

    private func script(for mode: RunMode, driver: DriverID?) throws -> Script {
        do {
            let statements = switch mode {
            case .current(let selection?) where selection.length > 0:
                try StatementSplitter.split(selection: selection, of: text, driver: driver)
            case .current:
                try StatementSplitter.statement(at: cursorLocation, in: text, driver: driver).map { [$0] } ?? []
            case .all:
                try StatementSplitter.split(text, driver: driver)
            }
            let isWhole = if case .all = mode { true } else { false }
            return Script(text: text, statements: statements, isWhole: isWhole)
        } catch let reason as SQLStreamError {
            throw ScriptRefusal(reason: reason, driver: driver)
        }
    }
}
