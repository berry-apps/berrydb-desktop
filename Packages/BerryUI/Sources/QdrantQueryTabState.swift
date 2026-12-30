import AppKit
import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// One Qdrant query tab — the vector-store sibling of
/// `MongoShellTabState`/`EditorDocument`. Hybrid surface: a structured **Form**
/// and a **JSON** editor, kept in sync, with the JSON (`rawJSON`) as the
/// canonical, runnable form used for run/history/save. Reads stream into the
/// result grid; writes (upsert/delete points) go through the caller's
/// danger-gated `applyWrites`, never bypassing the confirm flow.
@MainActor
@Observable
public final class QdrantQueryTabState: Identifiable {
    public enum Mode: Sendable { case form, json }

    public let id: UUID
    public var title: String
    public let buffer = DataSourceResultBuffer()

    /// Canonical query text (the Qdrant JSON DSL). Source of truth for `run()`.
    public var rawJSON: String {
        didSet { textChanged() }
    }
    var proposalPlace = ProposalPlace()
    public var mode: Mode = .form

    // Form fields (read queries only — writes live in JSON mode).
    public var collection: String = ""
    /// The name of the vector to compare; nil for the one without.
    public var vectorName: String?
    public var vectorText: String = ""
    /// Whether the points are compared with the vector of a point instead of
    /// with `vectorText`.
    public var comparesWithPoint = false
    public var pointText: String = ""
    public var loadsVectors = false
    public var topK: Int = 10
    public var scoreThresholdText: String = ""
    public var payloadFilterText: String = ""

    /// The vectors of `collection`, empty until they are read and when they
    /// cannot be.
    private(set) var vectorFields: [VectorField] = []
    var vectorField: VectorField? { vectorFields.first { $0.name == vectorName } }
    /// The collection that `vectorFields` belongs to.
    private var fieldsCollection = ""

    /// The collection of the points on screen; empty when there are none.
    private(set) var resultCollection = ""
    private(set) var resultFields: [VectorField] = []
    /// Why a vector of the result could not be copied.
    private(set) var copyError: String?

    public private(set) var isRunning = false
    /// Parse/apply error to surface without running (e.g. malformed JSON).
    public private(set) var lastError: String?
    /// The text the last run read, which an error is about.
    private(set) var ranText = ""
    /// Whether the run in progress writes, as in `EditorDocument`.
    var isChangingData: Bool { isRunning && (try? QdrantQueryScript.parse(ranText))?.isWrite == true }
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

    /// Cancelled by Stop. The writes ask for that before each document.
    private var writeTask: Task<Void, Never>?

    public init(id: UUID = UUID(), title: String, rawJSON: String = "", collection: String = "") {
        self.id = id
        self.title = title
        self.collection = collection
        // Seed the JSON from the collection so a blank tab is already runnable
        // (a bare scroll), matching how a new SQL/Mongo tab is immediately usable.
        if rawJSON.isEmpty {
            self.rawJSON = collection.isEmpty
                ? Self.blankText
                : QdrantQueryScript.json(for: .scroll(collection: collection, filter: nil))
        } else {
            self.rawJSON = rawJSON
        }
        syncJSONToForm()
        markSaved()
        proposalPlace = ProposalPlace()
    }

    // MARK: - Unsaved text

    /// The query as a saved query or an artifact holds it, or as the tab was
    /// opened with, and the same query as the form writes it: a run from the
    /// form rewrites `rawJSON`, which is no change of the user's.
    private var saved = (text: "", form: "")

    func markSaved() { saved = (rawJSON, formJSON) }

    /// Whether closing the tab loses text: nothing else keeps it.
    var isDirty: Bool {
        if mode == .form, formJSON != saved.form { return true }
        return rawJSON != saved.text && rawJSON != saved.form && !rawJSON.allSatisfy(\.isWhitespace)
    }

    // MARK: - Form ⇄ JSON sync

    /// What a new tab of no collection starts with.
    static let blankText = "{\n  \"collection\": \"\"\n}"

    /// The user's choice of a surface, which takes over what the other has.
    func switchMode(to new: Mode) {
        guard new != mode else { return }
        if new == .json { syncFormToJSON() } else { syncJSONToForm() }
        mode = new
    }

    /// Rebuild `rawJSON` from the form fields (Form → JSON). Called as the user
    /// edits the form so switching to JSON shows the equivalent query.
    public func syncFormToJSON() { rawJSON = formJSON }

    var formJSON: String {
        var script: [String: Any] = ["collection": collection]
        if let filter = QdrantQueryScript.fieldValue(payloadFilterText) { script["filter"] = filter }
        if loadsVectors { script["with_vector"] = true }
        if comparesWithPoint {
            script["similar_to"] = pointText
            if let id = PointID(pointText) { script["similar_to"] = id.jsonObject }
        } else if let vector = QdrantQueryScript.fieldValue(vectorText) {
            script["vector"] = vector
        } else {
            return QdrantQueryScript.json(of: script)
        }
        if let vectorName { script["using"] = vectorName }
        script["top"] = topK
        if let threshold = QdrantQueryScript.fieldValue(scoreThresholdText) { script["score_threshold"] = threshold }
        return QdrantQueryScript.json(of: script)
    }

    /// Populate the form from `rawJSON` (JSON → Form) when it is a read query.
    /// A write query leaves the form untouched (writes are JSON-only).
    public func syncJSONToForm() {
        guard let query = try? QdrantQueryScript.parse(rawJSON) else { return }
        switch query {
        case let .search(collection, vector, filter, topK, threshold):
            choose(collection: collection)
            self.vectorName = vector.using
            self.vectorText = QdrantQueryScript.text(of: vector.target)
            self.loadsVectors = vector.loadsVectors
            if case .point(let id) = vector.target {
                self.comparesWithPoint = true
                self.pointText = id.text
            } else {
                self.comparesWithPoint = false
            }
            self.topK = topK
            self.scoreThresholdText = threshold.map { String($0) } ?? ""
            self.payloadFilterText = filter.map(QdrantQueryScript.jsonText(for:)) ?? ""
        case let .scroll(collection, filter, withVectors):
            choose(collection: collection)
            self.comparesWithPoint = false
            self.vectorText = ""
            self.loadsVectors = withVectors
            self.payloadFilterText = filter.map(QdrantQueryScript.jsonText(for:)) ?? ""
        case .upsert, .delete:
            break // write query — keep form as-is; JSON mode owns it
        }
        chooseFirstVector()
    }

    /// Another collection has other vectors.
    func choose(collection name: String) {
        guard name != collection else { return }
        collection = name
        vectorName = nil
        // The JSON editor may have read those of this collection already.
        guard fieldsCollection != name else { return }
        vectorFields = []
        fieldsCollection = ""
    }

    /// The collection that the form or the text of the JSON editor names.
    var editedCollection: String {
        guard mode == .json else { return collection }
        let pattern = "\"collection\"\\s*:\\s*\"([^\"]+)\""
        guard let match = rawJSON.range(of: pattern, options: .regularExpression) else { return "" }
        return String(rawJSON[match].dropLast().split(separator: "\"").last ?? "")
    }

    /// Reads the vectors of the collection for the form and for the
    /// completion. Without them the query still runs, and the driver says
    /// what is wrong with it.
    func readVectorFields(on session: DataSourceSession?) async {
        let asked = editedCollection
        guard !asked.isEmpty, let store = session?.connection as? any VectorSearching else {
            vectorFields = []
            fieldsCollection = ""
            return
        }
        let fields = try? await store.vectorFields(of: asked)
        guard asked == editedCollection, !Task.isCancelled else { return }
        vectorFields = fields ?? []
        fieldsCollection = asked
        if asked == resultCollection { resultFields = vectorFields }
        chooseFirstVector()
    }

    /// The form needs a name where the vectors have one. That is no change
    /// of the user's.
    private func chooseFirstVector() {
        guard mode == .form, fieldsCollection == collection, vectorName == nil, vectorField == nil else { return }
        guard let first = vectorFields.first else { return }
        let wasDirty = isDirty
        let isWrittenByForm = rawJSON == saved.form && rawJSON != saved.text
        vectorName = first.name
        guard !wasDirty else { return }
        saved.form = formJSON
        if isWrittenByForm { rawJSON = saved.form }
    }

    // MARK: - Run

    public func run(
        session: DataSourceSession,
        applyWrites: @escaping ([DataSourceChangeSet]) async -> DataSourceBatchOutcome,
        onComplete: (() -> Void)? = nil
    ) {
        guard !isRunning else { return }
        if mode == .form { syncFormToJSON() }
        lastError = nil
        copyError = nil
        ranText = rawJSON
        runID = UUID()

        let query: QdrantQuery
        do {
            query = try QdrantQueryScript.parse(rawJSON)
        } catch {
            lastError = Self.message(of: error)
            return
        }

        resultCollection = query.isWrite ? "" : query.collection
        resultFields = fieldsCollection == resultCollection ? vectorFields : []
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

    private static func message(of error: any Error) -> String {
        if case .queryFailed(let message)? = error as? DataSourceError { return message }
        return error.localizedDescription
    }

    func copyVector(
        _ field: VectorField, of document: BerryDocument, on session: DataSourceSession, to pasteboard: NSPasteboard = .general
    ) async {
        copyError = await PointGrid.copy(
            field, of: document, in: resultCollection, on: session.connection, to: pasteboard
        )
    }

    public func cancel() {
        writeTask?.cancel()
        // Ends the stream of this tab, and with it the request. The connection
        // is not asked to stop: other tabs read on it too.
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
        // The text that ran, so that history/replay runs the exact query: the
        // editor can hold another one by now.
        QueryService.historySink?.record(ExecutedStatement(
            profileID: session.profileID, sql: ranText, startedAt: startedAt, duration: duration,
            status: status, rowCount: buffer.itemCount, errorMessage: errorMessage
        ))
    }
}
