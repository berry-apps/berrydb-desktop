import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import Observation

/// One Elasticsearch query tab — the search-engine
/// sibling of `QdrantQueryTabState`, simpler: a single JSON editor (no
/// Form/JSON hybrid — Elasticsearch's Query DSL has no vector-shaped field
/// awkward to represent as JSON the way Qdrant's raw vector array is, so a
/// form surface adds no value here). `rawJSON` is the canonical, runnable
/// form used for run/history/save. The editor also takes ES|QL, whose answer
/// has columns and is kept in `rows`.
@MainActor
@Observable
public final class ElasticsearchQueryTabState: Identifiable {
    public let id: UUID
    public var title: String
    public let buffer = DataSourceResultBuffer()
    let rows = ResultBuffer()
    /// Whether the last run was ES|QL, so that `rows` has its result.
    private(set) var ranESQL = false

    /// Canonical query text (the Elasticsearch query script format or ES|QL).
    /// Source of truth for `run()`.
    public var rawJSON: String {
        didSet { textChanged() }
    }
    var proposalPlace = ProposalPlace()

    enum ResultPart: Hashable { case documents, aggregations }
    /// Nil until the user chooses one.
    var chosenPart: ResultPart?
    /// A search with `size: 0` has nothing but aggregations to show.
    var shownPart: ResultPart {
        guard buffer.stats?.aggregations != nil else { return .documents }
        return chosenPart ?? (buffer.items.isEmpty ? .aggregations : .documents)
    }

    public private(set) var isRunning = false
    /// Parse/apply error to surface without running (e.g. malformed JSON).
    public private(set) var lastError: String?
    /// The text the last run read, which an error is about.
    private(set) var ranText = ""
    /// Whether the run in progress writes, or is ES|QL that is not known to
    /// only read, as in `EditorDocument`.
    var isChangingData: Bool {
        guard isRunning else { return false }
        if ranESQL { return ESQL.classify(ranText).effect != .read }
        return (try? ElasticsearchQueryScript.parse(ranText))?.isWrite == true
    }
    /// Another one for each run, also of the same text.
    private(set) var runID = UUID()
    /// Why the last run failed, whether or not it was sent.
    var failure: QueryFailure? { lastError.map { QueryFailure(message: $0) } ?? (ranESQL ? rows.failure : buffer.failure) }
    public var pendingFocus = false
    /// See `EditorDocument.pendingEdit`.
    var pendingEdit: PendingEdit?
    /// Linked saved query (mirrors `EditorDocument.savedQueryID`).
    public var savedQueryID: UUID?
 /// Linked artifact, mirrors `EditorDocument.artifactID`.
    public var artifactID: UUID?

    /// Cancelled by Stop. The writes ask for that before each document.
    private var writeTask: Task<Void, Never>?
    private var rowsTask: Task<Void, Never>?

    public init(id: UUID = UUID(), title: String, rawJSON: String = "", index: String = "") {
        self.id = id
        self.title = title
        // Seed the JSON from the index so a blank tab is already runnable (a
        // bare scroll), matching how a new SQL/Mongo/Qdrant tab is immediately usable.
        if rawJSON.isEmpty {
            self.rawJSON = index.isEmpty
                ? Self.blankText
                : ElasticsearchQueryScript.json(for: .scroll(index: index, query: .null))
        } else {
            self.rawJSON = rawJSON
        }
        initialText = self.rawJSON
        proposalPlace = ProposalPlace()
    }

    /// What a new tab of no index starts with.
    static let blankText = "{\n  \"index\": \"\"\n}"

    /// The text as a saved query or an artifact holds it, or as the tab was
    /// opened with.
    var initialText = ""
    /// Whether closing the tab loses text: nothing else keeps it.
    var isDirty: Bool { rawJSON != initialText && !rawJSON.allSatisfy(\.isWhitespace) }

    /// Whether the text is still the one a new tab starts with.
    var canStartESQL: Bool {
        savedQueryID == nil && artifactID == nil && !isRunning && rawJSON == initialText && !ESQL.isQuery(rawJSON)
    }

    /// Replaces the text with ES|QL that reads the same index.
    func startESQL() {
        let index = (try? ElasticsearchQueryScript.parse(rawJSON))?.index ?? ""
        rawJSON = ESQL.query(reading: index)
        initialText = rawJSON
        pendingFocus = true
    }

    // MARK: - Run

    public func run(
        session: DataSourceSession,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        applyWrites: @escaping ([DataSourceChangeSet]) async -> DataSourceBatchOutcome,
        onComplete: (() -> Void)? = nil
    ) {
        guard !isRunning else { return }
        lastError = nil
        ranText = rawJSON
        runID = UUID()
        // The next answer can have no documents.
        if chosenPart == .documents { chosenPart = nil }
        ranESQL = ESQL.isQuery(rawJSON)
        if ranESQL { return readRows(on: session, presenter: presenter, onComplete: onComplete) }

        let query: ElasticsearchQuery
        do {
            query = try ElasticsearchQueryScript.parse(rawJSON)
        } catch {
            lastError = (error as? ElasticsearchQueryError)?.errorDescription ?? error.localizedDescription
            return
        }

        isRunning = true
        let startedAt = Date()
        let clock = ContinuousClock()
        let began = clock.now

        if let readQuery = query.readQuery {
            buffer.consume(session.query(readQuery))
            Task { [weak self] in
                guard let self else { return }
                await self.buffer.waitUntilFinished()
                self.record(startedAt: startedAt, duration: clock.now - began, session: session)
                self.isRunning = false
                onComplete?()
            }
        } else if let changes = query.changeSets {
            writeTask = Task { [weak self] in
                guard let self else { return }
                // One approval for every change of the script.
                self.buffer.show(await applyWrites(changes), of: changes.count)
                self.record(startedAt: startedAt, duration: clock.now - began, session: session)
                self.isRunning = false
                onComplete?()
            }
        } else {
            isRunning = false
        }
    }

    private func readRows(on session: DataSourceSession, presenter: (any WritePrompter)?, onComplete: (() -> Void)?) {
        isRunning = true
        let query = ranText
        let startedAt = Date()
        let began = ContinuousClock.now
        rowsTask = Task { [weak self] in
            var stream = await DataSourceWriteGate.rows(of: query, on: session, presenter: presenter)
            guard let self else { return }
            // Stop before there was a stream to end.
            if Task.isCancelled { stream = nil }
            self.rows.consume(stream ?? AsyncThrowingStream { $0.finish(throwing: DriverError.cancelled) })
            await self.rows.waitUntilFinished()
            self.record(startedAt: startedAt, duration: ContinuousClock.now - began, session: session)
            self.isRunning = false
            onComplete?()
        }
    }

    public func cancel() {
        if isRunning, ranESQL {
            rowsTask?.cancel()
            // Ends the stream, and with it the query on the server.
            rows.cancel()
            return
        }
        writeTask?.cancel()
        // Ends the stream of this tab, and with it the request. The connection
        // is not asked to stop: other tabs read on it too.
        buffer.cancel()
    }

    private func record(startedAt: Date, duration: Duration, session: DataSourceSession) {
        let status: ExecutedStatement.Status
        var errorMessage: String?
        if ranESQL {
            switch rows.state {
            case .complete: status = .success
            case .cancelled: status = rows.cancellation
            case .failed(let message): status = .failed; errorMessage = message
            case .running: return
            }
        } else {
            switch buffer.state {
            case .complete: status = .success
            case .cancelled: status = .cancelled
            case .failed(let message): status = .failed; errorMessage = message
            case .running: return
            }
        }
        // The text that ran, verbatim, so that history runs the same query.
        QueryService.historySink?.record(ExecutedStatement(
            profileID: session.profileID, sql: ranText, startedAt: startedAt, duration: duration,
            status: status, rowCount: ranESQL ? rows.rowCount : buffer.itemCount, errorMessage: errorMessage
        ))
    }
}
