import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// One Elasticsearch query tab — the search-engine
/// sibling of `QdrantQueryTabState`, simpler: a single JSON editor (no
/// Form/JSON hybrid — Elasticsearch's Query DSL has no vector-shaped field
/// awkward to represent as JSON the way Qdrant's raw vector array is, so a
/// form surface adds no value here). `rawJSON` is the canonical, runnable
/// form used for run/history/save.
@MainActor
@Observable
public final class ElasticsearchQueryTabState: Identifiable {
    public let id: UUID
    public var title: String
    public let buffer = DataSourceResultBuffer()

    /// Canonical query text (the Elasticsearch query script format). Source
    /// of truth for `run()`.
    public var rawJSON: String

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
    /// Another one for each run, also of the same text.
    private(set) var runID = UUID()
    /// Why the last run failed, whether or not it was sent.
    var failure: QueryFailure? { lastError.map { QueryFailure(message: $0) } ?? buffer.failure }
    public var pendingFocus = false
    /// See `EditorDocument.pendingEdit`.
    var pendingEdit: PendingEdit?
    /// Linked saved query (mirrors `EditorDocument.savedQueryID`).
    public var savedQueryID: UUID?
 /// Linked artifact, mirrors `EditorDocument.artifactID`.
    public var artifactID: UUID?

    private var lastSession: DataSourceSession?
    /// Cancelled by Stop. The writes ask for that before each document.
    private var writeTask: Task<Void, Never>?

    public init(id: UUID = UUID(), title: String, rawJSON: String = "", index: String = "") {
        self.id = id
        self.title = title
        // Seed the JSON from the index so a blank tab is already runnable (a
        // bare scroll), matching how a new SQL/Mongo/Qdrant tab is immediately usable.
        if rawJSON.isEmpty {
            self.rawJSON = index.isEmpty
                ? "{\n  \"index\": \"\"\n}"
                : ElasticsearchQueryScript.json(for: .scroll(index: index, query: .null))
        } else {
            self.rawJSON = rawJSON
        }
        initialText = self.rawJSON
    }

    /// The text as a saved query or an artifact holds it, or as the tab was
    /// opened with.
    var initialText = ""
    /// Whether closing the tab loses text: nothing else keeps it.
    var isDirty: Bool { rawJSON != initialText && !rawJSON.allSatisfy(\.isWhitespace) }

    // MARK: - Run

    public func run(
        session: DataSourceSession,
        applyWrites: @escaping ([DataSourceChangeSet]) async -> DataSourceBatchOutcome,
        onComplete: (() -> Void)? = nil
    ) {
        guard !isRunning else { return }
        lastError = nil
        ranText = rawJSON
        runID = UUID()
        lastSession = session
        // The next answer can have no documents.
        if chosenPart == .documents { chosenPart = nil }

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
            buffer.consume(session.connection.query(readQuery))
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

    public func cancel() {
        writeTask?.cancel()
        lastSession?.connection.cancelCurrentQuery()
        buffer.cancel()
    }

    private func record(startedAt: Date, duration: Duration, session: DataSourceSession) {
        let status: ExecutedStatement.Status
        var errorMessage: String?
        switch buffer.state {
        case .complete: status = .success
        case .cancelled: status = .cancelled
        case .failed(let message): status = .failed; errorMessage = message
        case .running: return
        }
        // Record the canonical JSON verbatim so history/replay runs the exact query.
        QueryService.historySink?.record(ExecutedStatement(
            profileID: session.profileID, sql: rawJSON, startedAt: startedAt, duration: duration,
            status: status, rowCount: buffer.itemCount, errorMessage: errorMessage
        ))
    }
}
