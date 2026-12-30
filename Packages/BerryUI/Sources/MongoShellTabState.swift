import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Observation

/// Result of one statement inside a Mongo shell run (mirrors `EditorResult`,
/// one result tab per statement — every statement gets a tab here, unlike
/// SQL's Message/Result split, since every Mongo action either streams
/// documents or gets a synthetic one-row acknowledgement,
/// item 2).
@MainActor
public struct MongoShellResult: Identifiable {
    public let id = UUID()
    public let script: String
    public let buffer = DataSourceResultBuffer()
    /// How the server runs the statement, in place of what it finds.
    var plan: Plan?

    @MainActor
    struct Plan {
        var result: PlanResult
        let buffer = ResultBuffer()
        var showsOriginal = false
    }

    public var label: String {
        let flat = script.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 32 ? String(flat.prefix(32)) + "…" : flat
    }
}

/// One Mongo shell query tab (item 2): script text + its
/// per-statement results. Sibling of `EditorDocument` for the SQL side.
@MainActor
@Observable
public final class MongoShellTabState: Identifiable {
    public let id: UUID
    public var title: String
    public var text: String {
        didSet { textChanged() }
    }
    var proposalPlace = ProposalPlace()
    public private(set) var results: [MongoShellResult] = []
    public var selectedResultID: MongoShellResult.ID?
    public private(set) var isRunning = false
    public var cursorLocation: Int = 0
    public var pendingFocus = false
    /// See `EditorDocument.pendingEdit`.
    var pendingEdit: PendingEdit?
 /// Linked saved query, mirrors `EditorDocument.savedQueryID`.
    public var savedQueryID: UUID?
 /// Linked artifact, mirrors `EditorDocument.artifactID`.
    public var artifactID: UUID?
    /// Cancelled by Stop. The writes ask for that before each document.
    private var runTask: Task<Void, Never>?
    /// The statements of the run in progress. A plan is not a run.
    @ObservationIgnored private var running: [MongoShellStatement] = []
    /// Whether the run in progress has a statement that writes, as in
    /// `EditorDocument`. Read from the statements on each call.
    var isChangingData: Bool {
        running.contains { statement in
            guard let action = try? MongoShellResolver.resolve(statement) else { return false }
            return switch action {
            case .query(let query): !DataSourceWriteGate.operations(for: query).isEmpty
            case .write, .writeMany: true
            }
        }
    }

    public init(id: UUID = UUID(), title: String, text: String = "") {
        self.id = id
        self.title = title
        self.text = text
        initialText = text
        proposalPlace = ProposalPlace()
    }

    /// The text as a saved query or an artifact holds it, or as the tab was
    /// opened with.
    var initialText: String
    /// Whether closing the tab loses text: nothing else keeps it.
    var isDirty: Bool { text != initialText && !text.allSatisfy(\.isWhitespace) }

    /// Parses `text` and runs every statement in order against `session`,
    /// stopping at the first failure (mirrors `EditorDocument.runStatements`).
    /// Reads go to `session.query(_:)`. Writes go through the
    /// caller-supplied `applyWrites`
    /// (`WorkspaceViewModel.applyDataSourceWrites`), which approves the
    /// changes of one statement together, so `insertMany` asks once and no
    /// write bypasses the protection gate. An aggregation that writes, one
    /// with a `$out` or `$merge` stage, is approved through `presenter`
    /// before it runs.
    public func run(
        session: DataSourceSession,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        applyWrites: @escaping ([DataSourceChangeSet]) async -> DataSourceBatchOutcome,
        onComplete: (() -> Void)? = nil
    ) {
        guard !isRunning else { return }
        isRunning = true
        results = []
        selectedResultID = nil

        runTask = Task { [weak self] in
            guard let self else { return }
            let statements: [MongoShellStatement]
            do {
                statements = try MongoShellParser.parse(self.text)
            } catch {
                await self.appendAndRun(script: self.text, session: session) { _ in
                    throw error
                }
                self.isRunning = false
                onComplete?()
                return
            }
            guard !statements.isEmpty else {
                self.isRunning = false
                onComplete?()
                return
            }
            self.running = statements
            for statement in statements {
                if Task.isCancelled { break }
                let state = await self.appendAndRun(script: statement.rawText, session: session) { buffer in
                    let action = try MongoShellResolver.resolve(statement)
                    switch action {
                    case .query(let query):
                        if let stream = await DataSourceWriteGate.stream(query, on: session, presenter: presenter) {
                            buffer.consume(stream)
                            // Stop before there was a stream to end.
                            if Task.isCancelled { buffer.cancel() }
                            await buffer.waitUntilFinished()
                        } else {
                            buffer.show(DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled), of: 1)
                        }
                    case .write(let change):
                        buffer.show(await applyWrites([change]), of: 1)
                    case .writeMany(let changes):
                        buffer.show(await applyWrites(changes), of: changes.count)
                    }
                }
                if case .failed = state { break }
                if state == .cancelled { break }
            }
            self.running = []
            self.isRunning = false
            onComplete?()
        }
    }

    /// Appends one result, runs `body` against its buffer, records history,
    /// and returns the buffer's final state. `body` throwing (a parse/resolve
    /// error) fails the buffer directly — errors never propagate past here.
    @discardableResult
    private func appendAndRun(
        script: String, session: DataSourceSession,
        _ body: @escaping (DataSourceResultBuffer) async throws -> Void
    ) async -> DataSourceResultBuffer.State {
        let result = MongoShellResult(script: script)
        results.append(result)
        if selectedResultID == nil { selectedResultID = result.id }

        let startedAt = Date()
        let clock = ContinuousClock()
        let began = clock.now
        do {
            try await body(result.buffer)
        } catch {
            result.buffer.fail("\(error)", isConnectionLost: DataSourceError.isConnectionLost(error))
        }
        selectedResultID = result.id
        if let executed = Self.executed(
            script, on: session, startedAt: startedAt, duration: clock.now - began, buffer: result.buffer
        ) {
            QueryService.historySink?.record(executed)
        }
        return result.buffer.state
    }

    /// Ends the stream of this tab, and with it the query in the driver. Other
    /// tabs send theirs on the same connection, so that is not asked to stop.
    public func cancel() {
        runTask?.cancel()
        results.last?.plan?.buffer.cancel()
        results.last?.buffer.cancel()
    }

    // MARK: Plans

    /// How long the server measures a query before it gives up, as for a
    /// SQL statement that only reads.
    static let measureLimit = StatementMeasurement.defaultLimit

    private struct NoPlan: LocalizedError {
        var errorDescription: String? { L("BerryDB shows plans only of statements that read, such as find and aggregate.") }
    }

    /// Why an aggregation is not run to be measured.
    enum MeasureRefusal: LocalizedError {
        case writes
        /// The connection is read-only, and a stage is not known to only read.
        case mayWrite

        var errorDescription: String? {
            switch self {
            case .writes: L("This aggregation writes with $out or $merge, so it is not run to be measured.")
            case .mayWrite: L("This connection is read-only and BerryDB does not know every stage of this aggregation, so it is not run to be measured.")
            }
        }
    }

    private static func queryToExplain(_ statement: MongoShellStatement) throws -> DataSourceQuery {
        guard case .query(let query) = try MongoShellResolver.resolve(statement) else { throw NoPlan() }
        switch query {
        case .mongoFind, .mongoAggregate: return query
        case .mongoListIndexes, .qdrantSearch, .qdrantScroll, .esSearch, .esScroll: throw NoPlan()
        }
    }

    private static func refusal(of query: DataSourceQuery, on session: DataSourceSession) -> MeasureRefusal? {
        if !DataSourceWriteGate.operations(for: query).isEmpty { return .writes }
        return DataSourceWriteGate.operations(for: query, on: session).isEmpty ? nil : .mayWrite
    }

    var hasText: Bool { text.contains { !$0.isWhitespace } }

    /// Why the statement at the cursor is not offered to be measured. This is
    /// asked at every key press, so a long text and one without an aggregation
    /// are not looked into. `explain` asks again.
    func measureRefusal(on session: DataSourceSession) -> MeasureRefusal? {
        guard text.utf8.count <= 64 * 1024, text.contains("aggregate") else { return nil }
        guard let statement = try? MongoShellParser.statement(in: text, at: cursorLocation),
              let query = try? Self.queryToExplain(statement) else { return nil }
        return Self.refusal(of: query, on: session)
    }

    /// Shows how the server runs the statement at the cursor. It only chooses
    /// a plan unless `limit` is there, for which it runs the statement.
    /// No document comes back, and the history gets no entry.
    func explain(on session: DataSourceSession, measuring limit: Duration? = nil) {
        guard !isRunning, session.connection is any QueryExplaining else { return }
        var part = text
        let asked: Result<DataSourceQuery, any Error>
        var canBeMeasured = false
        do {
            guard let statement = try MongoShellParser.statement(in: text, at: cursorLocation) else { throw NoPlan() }
            part = statement.rawText
            let query = try Self.queryToExplain(statement)
            let refusal = Self.refusal(of: query, on: session)
            if limit != nil, let refusal { throw refusal }
            canBeMeasured = limit == nil && refusal == nil
            asked = .success(query)
        } catch MongoShellParseError.expectedDbPrefix {
            asked = .failure(NoPlan())
        } catch {
            asked = .failure(error)
        }
        let script = part
        var shown = PlanResult(statement: script, session: session)
        shown.work = limit == nil ? .planning : .measuring
        shown.canBeMeasured = canBeMeasured
        let plan = MongoShellResult.Plan(result: shown), buffer = plan.buffer, engine = shown.engineName
        var result = MongoShellResult(script: script)
        result.plan = plan
        let id = result.id
        results = [result]
        selectedResultID = id
        isRunning = true
        runTask = Task { [weak self] in
            var reading: PlanResult.Reading?
            var events: [ResultEvent] = []
            var failure: (any Error)?
            do {
                let query = try asked.get()
                let document = try await session.live.sending(isWrite: false) { current -> String in
                    guard let connection = current as? any QueryExplaining else { throw DriverError.notConnected }
                    return try await connection.explain(query, measuring: limit)
                }
                let raw = RawPlan(
                    format: .mongoJSON, columns: [ColumnMeta(name: "explain", declaredType: "JSON")], rows: [[.json(document)]]
                )
                events = [.columns(raw.columns), .rows(raw.rows)]
                reading = await PlanResult.read(raw, statement: script, objects: [], driver: .mongodb)
            } catch ExplainEnded.timeLimit(let limit) {
                if var notice = MeasurementNotice(MeasurementEnded.timeLimit(limit), of: nil, engine: engine) {
                    notice.detail = L("Explain shows the plan without running the statement. With a narrower filter the statement may finish in time.")
                    reading = .notMeasured(notice)
                }
            } catch {
                failure = error
                // The errors of the shell's parser have no text of their own.
                if !(error is any LocalizedError) { failure = DataSourceError.queryFailed("\(error)") }
            }
            // Stop has already said what became of it.
            if !Task.isCancelled {
                buffer.consume(Self.stream(events, failure))
                await buffer.waitUntilFinished()
                self?.setReading(reading, of: id)
            }
            self?.isRunning = false
        }
    }

    private nonisolated static func stream(
        _ events: [ResultEvent], _ failure: (any Error)?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish(throwing: failure)
        }
    }

    private func setReading(_ reading: PlanResult.Reading?, of id: MongoShellResult.ID) {
        guard let index = results.firstIndex(where: { $0.id == id }) else { return }
        results[index].plan?.result.reading = reading
    }

    var showsOriginalPlan: Bool {
        get { results.first?.plan?.showsOriginal ?? false }
        set { if !results.isEmpty { results[0].plan?.showsOriginal = newValue } }
    }

    func waitUntilFinished() async { await runTask?.value }

    /// What the history keeps of a statement; nil while it still runs.
    static func executed(
        _ sql: String, on session: DataSourceSession, startedAt: Date, duration: Duration, buffer: DataSourceResultBuffer
    ) -> ExecutedStatement? {
        let status: ExecutedStatement.Status
        var errorMessage: String?
        switch buffer.state {
        case .complete: status = .success
        case .cancelled: status = .cancelled
        case .failed(let message): status = .failed; errorMessage = message
        case .running: return nil // never reached — callers always await waitUntilFinished first
        }
        return ExecutedStatement(
            profileID: session.profileID, sql: sql, startedAt: startedAt, duration: duration,
            status: status, rowCount: buffer.itemCount, errorMessage: errorMessage, database: session.workingDatabase
        )
    }
}
