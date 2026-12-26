import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// State of one collection tab, the `DataSourceQuery` sibling of
/// `TableTabState`: the filter and the order, the documents read so far and
/// how to get the next ones. Unlike `TableTabState`, writes are not staged:
/// each is reviewed and sent on its own, and then the documents on screen are
/// read again.
///
/// A filter can hold the data of a customer, so none is recorded in the
/// history or a log.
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
    /// The filter as it is being typed, in the format of the store.
    public var filterText: String = "" {
        didSet { if filterText != oldValue { filterProblem = nil } }
    }
    private(set) var filterProblem: FilterProblem?

    struct FilterProblem: Equatable {
        let message: String
        /// The text from where it cannot be read; empty at its end.
        var rest: String?
    }

    /// What a read is made with.
    struct Criteria: Equatable {
        var filter: BerryDocument?
        var sort: DocumentSort?
    }

    /// What the documents on screen were read with, which is not what is
    /// being typed. The next page and a read after a write go by it.
    private(set) var shown = Criteria()
    /// How many documents the whole collection has, as the server believes.
    private var estimate: Int64?
    var estimatedCount: Int64? { shown.filter == nil ? estimate : nil }
    /// The fields of the documents on screen, as a filter names them.
    private(set) var fieldNames: [String] = []

    /// The documents MongoDB is asked for at once.
    static let pageSize = 500

    /// Whether the document sheet holds text that was not saved.
    var isEditingDocument = false
    /// Why the last delete failed, until the collection is read again. It is
    /// kept here because the view goes away with the tab.
    private(set) var writeError: String?
    /// The `_id` of the MongoDB document being inserted. It is chosen before
    /// the first attempt: one that the connection was lost on may have
    /// reached the server, and with an `_id` of its own each further attempt
    /// would insert the document again.
    private var newDocumentID = BerryDocument.newObjectID()

    /// Ends on the server the read that was sent with a tag.
    typealias StopRead = @Sendable (String) async -> Void

    private let connection: any DataSourceConnection
    @ObservationIgnored private let stopRead: StopRead?
    /// What the documents on screen were last asked for with.
    @ObservationIgnored private var asked = Criteria()
    /// The tag of the last page that was asked for.
    @ObservationIgnored private var pageTag: String?

    public var id: String { ref.id }

    public convenience init(ref: CollectionRef, kind: DataSourceKind, connection: any DataSourceConnection) {
        self.init(ref: ref, kind: kind, connection: connection, stopRead: nil)
    }

    init(ref: CollectionRef, kind: DataSourceKind, connection: any DataSourceConnection, stopRead: StopRead?) {
        self.ref = ref
        self.kind = kind
        self.connection = connection
        self.stopRead = stopRead
    }

    // MARK: - Reading

    /// Reads the first documents that match the filter as it is typed now.
    public func run() { read(sortedBy: shown.sort) }

    func sort(by sort: DocumentSort?) { read(sortedBy: sort) }

    func clearFilter() {
        filterText = ""
        run()
    }

    /// Adds a condition to the filter of the documents on screen: only those
    /// whose field at `path` holds the same value of the same type, or, for
    /// nil, those without the field.
    func filter(by path: [String], _ value: BerryDocument?) {
        guard let condition = DocumentFilter.matching(path, value, kind: kind) else { return }
        filterText = ExtendedJSON.text(DocumentFilter.combining(shown.filter, condition, kind: kind))
        run()
    }

    /// A filter that cannot be read is not sent, and the documents on screen
    /// stay.
    private func read(sortedBy sort: DocumentSort?) {
        let filter: BerryDocument?
        do {
            filter = try DocumentFilter.parse(filterText, kind: kind)
        } catch {
            let offset = DocumentFilter.offset(of: error, in: filterText, kind: kind)
            let rest = offset.map { String(decoding: filterText.utf16.dropFirst($0), as: UTF16.self) }
            filterProblem = FilterProblem(message: error.localizedDescription, rest: rest)
            return
        }
        filterProblem = nil
        writeError = nil
        read(Criteria(filter: filter, sort: sort), count: Self.pageSize)
    }

    /// Reads what is on screen again, as much of it as fits in one answer.
    private func readAgain() {
        read(shown, count: max(Self.pageSize, buffer.itemCount))
    }

    /// The documents of an earlier read stay until the new ones are there, so
    /// that a filter the server refuses loses nothing.
    private func read(_ criteria: Criteria, count: Int) {
        stopOnServer()
        asked = criteria
        let events = stream(criteria, after: nil, count: count)
        guard buffer.stats != nil else {
            shown = criteria
            buffer.consume(events) { [weak self] in self?.readFinished() }
            return
        }
        buffer.readPage(events, isNext: false) { [weak self] in self?.pageFinished(criteria) }
    }

    private func pageFinished(_ criteria: Criteria) {
        if buffer.page == .none {
            shown = criteria
            readFinished()
        } else if case .failed(let failure, _) = buffer.page, !failure.isConnectionLost, criteria.filter != shown.filter {
            // Shown at the filter, which is what has to be changed.
            filterProblem = FilterProblem(message: failure.message)
            buffer.dismissPage()
        }
    }

    private func readFinished() {
        fieldNames = DocumentFieldNames.names(in: buffer.items, kind: kind)
        estimate = nil
        guard shown.filter == nil, hasMore, let paging = connection as? any DocumentPaging else { return }
        let name = ref.name
        Task { [weak self] in
            let count = await paging.estimatedCount(of: name)
            self?.estimate = count
        }
    }

    var hasMore: Bool { buffer.stats?.nextPageToken != nil }

    func loadMore() {
        guard let token = buffer.stats?.nextPageToken, !buffer.isReading else { return }
        buffer.readPage(stream(shown, after: token, count: Self.pageSize), isNext: true) { [weak self] in
            guard let self, self.buffer.page == .none else { return }
            self.fieldNames = DocumentFieldNames.names(in: self.buffer.items, kind: self.kind)
        }
    }

    /// Asks again for the page that failed or was stopped.
    func retryPage() {
        switch buffer.page {
        case .failed(_, isNext: true), .stopped(isNext: true): loadMore()
        case .failed(_, isNext: false), .stopped(isNext: false): read(asked, count: Self.pageSize)
        case .none, .loading: break
        }
    }

    /// What was read stays. The answer that is still on its way is not waited
    /// for, and the server is told to stop working on it.
    public func cancel() {
        stopOnServer()
        buffer.cancel()
    }

    private func stopOnServer() {
        guard buffer.isReading, let pageTag, let stopRead else { return }
        self.pageTag = nil
        Task { await stopRead(pageTag) }
    }

    private func stream(
        _ criteria: Criteria, after token: String?, count: Int
    ) -> AsyncThrowingStream<DataSourceEvent, Error> {
        switch kind {
        case .document:
            let filter = criteria.filter ?? .object([])
            guard let paging = connection as? any DocumentPaging else {
                return connection.query(.mongoFind(collection: ref.name, filter: filter, projection: nil, limit: count))
            }
            // Not the token: documents deleted here are gone from the server
            // too, and those behind them have moved up.
            let request = DocumentPageRequest(
                collection: ref.name, filter: filter, sort: criteria.sort, skip: token == nil ? 0 : buffer.itemCount, size: count
            )
            pageTag = request.tag
            return paging.page(request)
        case .vector:
            if let vector = Self.parseVector(vectorText), !vector.isEmpty {
                return connection.query(.qdrantSearch(
                    collection: ref.name, vector: vector, filter: criteria.filter,
                    topK: topK, scoreThreshold: Self.parseScoreThreshold(scoreThresholdText)
                ))
            }
            return connection.query(.qdrantScroll(collection: ref.name, filter: criteria.filter, pageToken: token))
        case .search:
            return connection.query(.esScroll(index: ref.name, query: criteria.filter ?? .null, pageToken: token))
        }
    }

    // MARK: - Order

    /// Why the documents cannot be put in the order of `field`; nil when they
    /// can.
    func sortProblem(_ field: String) -> String? {
        if let fixedOrderReason { return fixedOrderReason }
        return DocumentFilter.isPathName(field)
            ? nil : L("MongoDB cannot sort by a field whose name holds a dot or starts with $.")
    }

    /// The same for every field.
    var fixedOrderReason: String? {
        switch kind {
        case .document: nil
        case .search: L("Elasticsearch documents are read in the order the server stores them. Sort in a query tab.")
        case .vector: L("Qdrant points are read in the order of their ids.")
        }
    }

    // MARK: - Query tab

    /// The filter and the order of what is on screen as a query. Nil, with
    /// the reason at the filter, when the query tab could not read it.
    func asQuery() -> String? {
        let text: String? = switch kind {
        case .document:
            MongoShellText.find(
                collection: ref.name, filter: shown.filter ?? .object([]), sort: shown.sort, limit: Self.pageSize
            )
        case .vector: QdrantQueryScript.json(for: .scroll(collection: ref.name, filter: shown.filter))
        case .search: ElasticsearchQueryScript.json(for: .scroll(index: ref.name, query: shown.filter ?? .null))
        }
        if text == nil {
            filterProblem = FilterProblem(message: L("This filter holds a value that cannot be written in a query tab."))
        }
        return text
    }

    // MARK: - Text → query params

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
        writeError = nil
        readAgain()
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
            readAgain()
            guard kind == .document, opened != nil, batch.affected == 0 else { return nil }
            return L("This document was changed or deleted on the server after you opened it, so nothing was saved. Copy the part you edited, close this window and open the document again. Pasting the whole text back would undo the other change.")
        }
    }

    /// Nil when a MongoDB document was not changed.
    private func change(to edited: BerryDocument, from opened: BerryDocument?) throws -> DataSourceChangeSet? {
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
