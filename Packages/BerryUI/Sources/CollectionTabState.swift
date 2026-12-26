import AppKit
import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// State of one collection/point-collection tab
/// the `DataSourceQuery` sibling of `TableTabState`. Unlike `TableTabState`,
/// writes are NOT staged locally: insert/update/delete are single-shot,
/// funneled through `WorkspaceViewModel.applyDataSourceWrite` (native-command
/// preview + confirm), then the tab just reloads.
///
/// Qdrant-only (`.vector`) since Task 8 routed `.document` collections to
/// `MongoShellTabState`/`MongoShellTabView` instead.
@MainActor
@Observable
public final class CollectionTabState: @preconcurrency Identifiable {
    public let ref: CollectionRef
    public let kind: DataSourceKind
    public let buffer = DataSourceResultBuffer()

    /// Qdrant: raw JSON vector array for `.qdrantSearch` — empty runs
    /// `.qdrantScroll` (browse all points) instead.
    public var vectorText: String = ""
    public var topK: Int = 10
    /// Qdrant: optional minimum similarity score for `.qdrantSearch` — blank
    /// text means "no threshold" (`nil`).
    public var scoreThresholdText: String = ""
    /// Qdrant: optional JSON payload filter, applies to both `.qdrantSearch`
    /// and `.qdrantScroll` — blank text means "no filter" (`nil`).
    public var payloadFilterText: String = ""
    /// Qdrant: whether the points come with their vectors, which can be most
    /// of what a point weighs.
    var loadsVectors = false
    /// The vectors that the points of the collection can have.
    private(set) var vectorFields: [VectorField] = []

    /// Whether the document sheet holds text that was not saved.
    var isEditingDocument = false
    /// Why the last delete failed or a point could not be read, until the
    /// collection is read again. It is kept here because the view goes away
    /// with the tab.
    private(set) var writeError: String?
    /// The `_id` of the MongoDB document being inserted. It is chosen before
    /// the first attempt: one that the connection was lost on may have
    /// reached the server, and with an `_id` of its own each further attempt
    /// would insert the document again.
    private var newDocumentID = BerryDocument.newObjectID()

    private let connection: any DataSourceConnection

    public var id: String { ref.id }

    public init(ref: CollectionRef, kind: DataSourceKind, connection: any DataSourceConnection) {
        self.ref = ref
        self.kind = kind
        self.connection = connection
    }

    public func run() {
        writeError = nil
        let query = currentQuery()
        let startedAt = Date()
        let clock = ContinuousClock()
        let began = clock.now
        buffer.consume(connection.query(query))
        Task { [weak self] in
            guard let self else { return }
            await self.buffer.waitUntilFinished()
            Self.recordHistory(query: query, startedAt: startedAt, duration: clock.now - began, buffer: self.buffer)
        }
    }

    public func cancel() {
        buffer.cancel()
    }

    private func currentQuery() -> DataSourceQuery {
        let filter = Self.parseOptionalFilter(payloadFilterText)
        switch kind {
        case .document:
            return .mongoFind(collection: ref.name, filter: filter ?? .object([]), projection: nil, limit: 50)
        case .vector:
            if let vector = Self.parseVector(vectorText), !vector.isEmpty {
                return .qdrantSearch(
                    collection: ref.name, vector: VectorQuery(.dense(vector), loadsVectors: loadsVectors), filter: filter,
                    topK: topK, scoreThreshold: Self.parseScoreThreshold(scoreThresholdText)
                )
            }
            return .qdrantScroll(collection: ref.name, filter: filter, pageToken: nil, withVectors: loadsVectors)
        case .search:
            // `payloadFilterText` doubles as the ES Query DSL filter — no
            // vector concept for Elasticsearch in v1, so vectorText/topK/
            // scoreThresholdText (Qdrant-only fields) stay unused here.
            return .esScroll(index: ref.name, query: filter ?? .null, pageToken: nil)
        }
    }

    private static func recordHistory(
        query: DataSourceQuery, startedAt: Date, duration: Duration, buffer: DataSourceResultBuffer
    ) {
        let status: ExecutedStatement.Status
        var errorMessage: String?
        switch buffer.state {
        case .complete: status = .success
        case .cancelled: status = .cancelled
        case .failed(let message): status = .failed; errorMessage = message
        case .running: return
        }
        QueryService.historySink?.record(ExecutedStatement(
            profileID: nil, sql: Self.describe(query), startedAt: startedAt,
            duration: duration, status: status, rowCount: buffer.itemCount, errorMessage: errorMessage
        ))
    }

 /// The canonical Qdrant query JSON so the history entry is
    /// runnable — replaying it opens a Qdrant query tab with the exact query,
    /// unlike the old readable-description form which could not re-run.
    private static func describe(_ query: DataSourceQuery) -> String {
        switch query {
        case let .qdrantSearch(collection, vector, filter, topK, threshold):
            return QdrantQueryScript.json(for: .search(
                collection: collection, vector: vector, filter: filter, topK: topK, scoreThreshold: threshold
            ))
        case let .qdrantScroll(collection, filter, _, withVectors):
            return QdrantQueryScript.json(for: .scroll(collection: collection, filter: filter, withVectors: withVectors))
        case let .esScroll(index, query, _, _):
            return ElasticsearchQueryScript.json(for: .scroll(index: index, query: query))
        default:
            return "qdrant query"
        }
    }

    // MARK: - Points

    /// Tried again after the next read when it failed.
    func readVectorFields() async {
        guard kind == .vector, vectorFields.isEmpty, let store = connection as? any VectorSearching else { return }
        vectorFields = (try? await store.vectorFields(of: ref.name)) ?? []
    }

    /// The document to open, which for a point has its vectors: without them
    /// a save would merge its payload into the stored one, and a field that
    /// was removed would stay. Nil when it cannot be read.
    func whole(_ document: BerryDocument) async -> BerryDocument? {
        guard kind == .vector, let store = connection as? any VectorSearching else { return document }
        writeError = nil
        do {
            return try await store.whole(document, in: ref.name)
        } catch {
            writeError = error.localizedDescription
            return nil
        }
    }

    func copyVector(_ field: VectorField, of document: BerryDocument, to pasteboard: NSPasteboard = .general) async {
        writeError = await PointGrid.copy(field, of: document, in: ref.name, on: connection, to: pasteboard)
    }

    // MARK: - Text → query params

    /// Like `parseFilter` (Mongo, removed with the rest of the Mongo-only
    /// query path), but blank/invalid text is `nil` ("no filter")
    /// rather than `.object([])` — the shape `.qdrantSearch`/`.qdrantScroll`'s
    /// optional `filter` param needs.
    static func parseOptionalFilter(_ text: String) -> BerryDocument? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        return BerryDocument(jsonObject: json)
    }

    static func parseVector(_ text: String) -> [Float]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [NSNumber]
        else { return nil }
        return array.map(\.floatValue)
    }

    static func parseScoreThreshold(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Double(trimmed)
    }

 // MARK: - Edit-in-place support

    /// The write-model id for a returned document — Mongo carries it in
    /// `_id`; Qdrant's driver folds it into a top-level `id` field
    /// (`QdrantWire.document(fromPointJSON:)`); Elasticsearch's also nests
    /// under `_id`, same as Mongo (`ElasticsearchWire.document(fromHitJSON:)`).
    static func id(of document: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        switch kind {
        case .document, .search: return document["_id"] ?? .null
        case .vector: return document["id"] ?? .null
        }
    }

    /// Deletes `documents`. The write model carries one id per `.delete`, so
    /// they become one change each, approved together: one confirmation for
    /// the selection, not one per row.
    func delete(_ documents: [BerryDocument], write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome) async {
        guard !documents.isEmpty else { return }
        let batch = await write(documents.map { .delete(collection: ref.name, id: Self.id(of: $0, kind: kind)) })
        run()
        if case .failed(let message) = batch.outcome { writeError = message }
    }

    func documentSheetClosed() {
        isEditingDocument = false
        newDocumentID = .newObjectID()
    }

    /// Writes what a person typed in the document sheet: `edited` as a new
    /// document, or as the new state of `opened`. Nil when there is nothing
    /// more to do; otherwise why the document was not saved.
    func save(
        _ edited: BerryDocument, opened: BerryDocument?,
        write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    ) async -> String? {
        let change: DataSourceChangeSet
        do {
            guard let changed = try self.change(to: edited, from: opened) else { return nil }
            change = changed
        } catch {
            return error.localizedDescription
        }
        let batch = await write([change])
        switch batch.outcome {
        case .cancelled:
            return WriteNotApprovedError().localizedDescription
        case .failed(let message):
            return insertsSecondTime(change, refusal: message)
                ? L("An earlier attempt has already saved this document, so nothing was inserted. Close this window and reload the collection to see it.")
                : message
        case .succeeded:
            run()
            guard kind == .document, opened != nil, batch.affected == 0 else { return nil }
            return L("This document was changed or deleted on the server after you opened it, so nothing was saved. Copy the part you edited, close this window and open the document again. Pasting the whole text back would undo the other change.")
        }
    }

    /// Nil when a MongoDB document was not changed.
    private func change(to edited: BerryDocument, from opened: BerryDocument?) throws -> DataSourceChangeSet? {
        if kind == .vector, let problem = PointProblem(saving: edited, over: opened) { throw problem }
        guard let opened else {
            guard kind == .document, case .object(let fields) = edited, edited["_id"] == nil else {
                return .insert(collection: ref.name, document: edited)
            }
            return .insert(collection: ref.name, document: .object([("_id", newDocumentID)] + fields))
        }
        if kind == .document {
            return try MongoDocumentEdit.change(collection: ref.name, opened: opened, edited: edited)
        }
        return .update(
            collection: ref.name, id: Self.id(of: opened, kind: kind), patch: Self.patch(from: edited, kind: kind)
        )
    }

    /// Whether the server refused an insert because it holds a document with
    /// the `_id` made for this one. 11000 is the server's code for a
    /// duplicate key
    /// (https://www.mongodb.com/docs/manual/reference/error-codes/), and its
    /// message names the key.
    private func insertsSecondTime(_ change: DataSourceChangeSet, refusal: String) -> Bool {
        guard case .insert(_, let document) = change, document["_id"] == newDocumentID,
              case .objectID(let id) = newDocumentID
        else { return false }
        return refusal.contains("E11000") && refusal.contains(id)
    }

    /// Builds an `.update` patch from a fully-edited document, stripping
    /// fields the write model doesn't accept as part of a patch, such as
    /// Qdrant's server-computed `score` (present on search results, never
    /// settable — `QdrantConnection.update` only reads `vector`/`payload`).
    /// A MongoDB edit is a `MongoDocumentEdit` instead.
    static func patch(from edited: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        guard case .object(let fields) = edited else { return edited }
        switch kind {
        case .document:
            return edited
        case .vector:
            return .object(fields.filter { $0.0 != "id" && $0.0 != "score" })
        case .search:
            // The read shape nests real fields under "_source"
            // (`ElasticsearchWire.document(fromHitJSON:)`) alongside
            // top-level "_id"/"_score" metadata — unwrap it so the patch
            // sent to `ElasticsearchConnection.update` is the flat field
            // set ES's `_update` API expects, not a document containing a
            // literal "_source" field.
            if case .object(let sourceFields)? = edited["_source"] {
                return .object(sourceFields)
            }
            return .object(fields.filter { $0.0 != "_id" && $0.0 != "_score" && $0.0 != "_source" })
        }
    }
}
