import AppKit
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
    /// Qdrant: whether the points come with their vectors, which can be most
    /// of what a point weighs.
    var loadsVectors = false
    /// The vectors that the points of the collection can have.
    private(set) var vectorFields: [VectorField] = []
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
    /// Whether the collection compares texts in a way of its own; nil until
    /// the server has told.
    private(set) var hasOwnCollation: Bool?
    @ObservationIgnored private var asksForCollation = false
    /// The fields of the documents on screen, as a filter names them.
    private(set) var fieldNames: [String] = []

    /// The documents MongoDB is asked for at once.
    static let pageSize = 500

    /// Whether the document sheet holds text that was not saved.
    var isEditingDocument = false
    /// Why the last delete failed or a document was not opened, until the
    /// collection is read again. It is kept here because the view goes away
    /// with the tab.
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
    /// What the documents on screen were last asked for with, and how many.
    @ObservationIgnored private var asked = Criteria()
    @ObservationIgnored private var askedCount = 0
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
        read(Criteria(filter: filter, sort: sort), count: onePage)
    }

    /// MongoDB is asked for so many documents. The other stores have pages of
    /// their own, and one of them holds at least a document.
    private var onePage: Int { kind == .document ? Self.pageSize : 1 }

    /// Reads what is on screen again.
    private func readAgain() {
        read(shown, count: max(onePage, buffer.itemCount))
    }

    /// The documents of an earlier read stay until the new ones are there, so
    /// that a filter the server refuses loses nothing.
    private func read(_ criteria: Criteria, count: Int) {
        stopOnServer()
        asked = criteria
        askedCount = count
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
        readCollation()
        guard shown.filter == nil, hasMore, let paging = connection as? any DocumentPaging else { return }
        let name = ref.name
        Task { [weak self] in
            let count = await paging.estimatedCount(of: name)
            self?.estimate = count
        }
    }

    /// Once for the tab: the collation of a collection cannot be changed.
    private func readCollation() {
        guard !asksForCollation, let paging = connection as? any DocumentPaging else { return }
        asksForCollation = true
        let name = ref.name
        Task { [weak self] in
            let answer = await paging.hasOwnCollation(name)
            self?.hasOwnCollation = answer
        }
    }

    var hasMore: Bool { buffer.stats?.nextPageToken != nil }

    func loadMore() {
        guard let token = buffer.stats?.nextPageToken, !buffer.isReading else { return }
        buffer.readPage(stream(shown, after: token, count: onePage), isNext: true) { [weak self] in
            guard let self, self.buffer.page == .none else { return }
            self.fieldNames = DocumentFieldNames.names(in: self.buffer.items, kind: self.kind)
        }
    }

    /// Asks again for the page that failed or was stopped.
    func retryPage() {
        switch buffer.page {
        // The place where the next page starts can be forgotten by now, and
        // would be each time.
        case .failed(_, isNext: true) where kind == .search: read(shown, count: buffer.itemCount + 1)
        case .failed(_, isNext: true), .stopped(isNext: true): loadMore()
        case .failed(_, isNext: false), .stopped(isNext: false): read(asked, count: askedCount)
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
                    collection: ref.name, vector: VectorQuery(.dense(vector), loadsVectors: loadsVectors), filter: criteria.filter,
                    topK: topK, scoreThreshold: Self.parseScoreThreshold(scoreThresholdText)
                ))
            }
            return pages(holding: count, after: token) { [name = ref.name, withVectors = loadsVectors] in
                .qdrantScroll(collection: name, filter: criteria.filter, pageToken: $0, withVectors: withVectors)
            }
        case .search:
            return pages(holding: count, after: token) { [name = ref.name] in
                .esScroll(index: name, query: criteria.filter ?? .null, pageToken: $0)
            }
        }
    }

    /// Reads one page after the other until they hold `count` documents, as
    /// one answer. A page only starts where the one before it ended.
    private func pages(
        holding count: Int, after first: String?, _ query: @escaping @Sendable (String?) -> DataSourceQuery
    ) -> AsyncThrowingStream<DataSourceEvent, Error> {
        let connection = self.connection
        return AsyncThrowingStream { continuation in
            let task = Task {
                var token = first, read = 0
                var missing: MissingResults?
                do {
                    while true {
                        var end: DataSourceStats?
                        for try await event in connection.query(query(token)) {
                            switch event {
                            case .items(let documents):
                                read += documents.count
                                continuation.yield(event)
                            case .complete(let stats): end = stats
                            }
                        }
                        guard let end else { break }
                        missing = missing ?? end.missing
                        if read < count, let next = end.nextPageToken, next != token {
                            token = next
                            continue
                        }
                        continuation.yield(.complete(DataSourceStats(
                            itemsReturned: read, duration: end.duration, nextPageToken: end.nextPageToken,
                            isCutShort: end.isCutShort, missing: missing
                        )))
                        break
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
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

    // MARK: - Points

    /// Tried again after the next read when it failed.
    func readVectorFields() async {
        guard kind == .vector, vectorFields.isEmpty, let store = connection as? any VectorSearching else { return }
        vectorFields = (try? await store.vectorFields(of: ref.name)) ?? []
    }

    func copyVector(_ field: VectorField, of document: BerryDocument, to pasteboard: NSPasteboard = .general) async {
        writeError = await PointGrid.copy(field, of: document, in: ref.name, on: connection, to: pasteboard)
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
        case .vector: QdrantQueryScript.json(for: .scroll(collection: ref.name, filter: shown.filter, withVectors: loadsVectors))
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
    /// (`QdrantWire.document(fromPointJSON:)`). A document of Elasticsearch
    /// can need its routing and its index as well.
    static func id(of document: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        switch kind {
        case .document: return document["_id"] ?? .null
        case .search:
            guard var target = ElasticsearchDocumentID(document) else { return .null }
            target.condition = .none
            return target.document
        case .vector: return document["id"] ?? .null
        }
    }

    /// Deletes `documents`. The write model carries one id per `.delete`, so
    /// they become one change each, approved together: one confirmation for
    /// the selection, not one per row.
    ///
    /// Elasticsearch deletes a document only in the version that is on screen,
    /// as it updates one. MongoDB deletes one with exactly this `_id`, also
    /// where the collection takes "ann" and "ANN" for the same.
    func delete(_ documents: [BerryDocument], write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome) async {
        guard !documents.isEmpty else { return }
        var ids = documents.map { Self.id(of: $0, kind: kind) }
        if kind == .search, let store = connection as? any DocumentLookup {
            do {
                guard let versions = Self.versions(try await store.documents(ids, in: ref.name), of: documents) else {
                    readAgain()
                    writeError = L("At least one of these documents was changed or deleted on the server after it was read here, so nothing was deleted. The collection was read again. Look at the documents and delete them once more.")
                    return
                }
                ids = versions
            } catch {
                writeError = error.localizedDescription
                return
            }
        }
        let isOwn = hasOwnCollation ?? true
        let changes = ids.map { id -> DataSourceChangeSet in
            DocumentEdit.deletion(of: id, in: ref.name, kind: kind, hasOwnCollation: isOwn)
        }
        let batch = await write(changes)
        writeError = nil
        readAgain()
        switch batch.outcome {
        case .failed(let message): writeError = message
        // Qdrant does not tell how many points there were.
        case .succeeded where kind != .vector && batch.affected < ids.count:
            writeError = L("Not all documents were deleted: at least one was changed or deleted on the server in the meantime. The collection was read again.")
        case .succeeded, .cancelled: break
        }
    }

    /// The ids with the versions of `stored`; nil when one of them is no
    /// longer as in `shown`.
    private static func versions(_ stored: [BerryDocument?], of shown: [BerryDocument]) -> [BerryDocument]? {
        var ids: [BerryDocument] = []
        for (current, document) in zip(stored, shown) {
            guard let current, let id = ElasticsearchDocumentID(current) else { return nil }
            let before = DocumentEdit.fields(of: document, kind: .search), now = DocumentEdit.fields(of: current, kind: .search)
            guard DocumentDifference(from: before, to: now, kind: .search).isEmpty else { return nil }
            ids.append(id.document)
        }
        return ids.count == shown.count ? ids : nil
    }

    /// The document to open, with all that a save would write back. The pages
    /// of Elasticsearch come without vectors, and it takes a list only as a
    /// whole: one that was edited as the page has it would lose the vectors in
    /// it. A point can come without its vectors too, which its text shows. Nil
    /// when the document cannot be read, with the reason in `writeError`.
    func whole(_ document: BerryDocument) async -> BerryDocument? {
        if kind == .vector, let store = connection as? any VectorSearching { return await wholePoint(document, in: store) }
        guard kind == .search, connection is any DocumentLookup else { return document }
        writeError = nil
        var reason = L("The server did not find this document, so it was not opened. Reload the collection.")
        do {
            if let stored = try await readStored(document) { return ElasticsearchDocumentID.withoutVersion(stored) }
        } catch {
            reason = error.localizedDescription
        }
        // Another document was opened in the meantime.
        if !Task.isCancelled { writeError = reason }
        return nil
    }

    private func wholePoint(_ point: BerryDocument, in store: any VectorSearching) async -> BerryDocument? {
        writeError = nil
        do {
            return try await store.whole(point, in: ref.name)
        } catch {
            // Another document was opened in the meantime.
            if !Task.isCancelled { writeError = error.localizedDescription }
            return nil
        }
    }

    func documentSheetClosed() {
        isEditingDocument = false
        newDocumentID = .newObjectID()
    }

    enum SaveResult: Equatable {
        case saved
        /// Nothing was saved, and why.
        case refused(String)
        /// Someone else changed the document after it was opened, to this.
        case changedMeanwhile(BerryDocument)
        case deletedMeanwhile
    }

    /// The write that makes a new document of `edited`, or `edited` of
    /// `opened`. Nil when nothing changed.
    func edit(_ edited: BerryDocument, of opened: BerryDocument?) throws -> DocumentEdit? {
        if let opened {
            return try DocumentEdit(
                of: opened, to: edited, in: ref.name, kind: kind, hasOwnCollation: hasOwnCollation ?? true
            )
        }
        guard kind == .document, case .object(let fields) = edited, edited["_id"] == nil else {
            return try DocumentEdit(inserting: edited, into: ref.name, kind: kind)
        }
        return try DocumentEdit(inserting: .object([("_id", newDocumentID)] + fields), into: ref.name, kind: kind)
    }

    /// Sends a reviewed edit. `opened` is the document it was made on, nil
    /// for a new one.
    func save(
        _ edit: DocumentEdit, of opened: BerryDocument?,
        write: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    ) async -> SaveResult {
        var command = edit.command
        // Qdrant has no write for a point that has to be new in all versions
        // that are supported, so the point is looked for right before it.
        if kind == .vector, opened == nil, let held = await findHeld(edit) {
            readAgain()
            return held
        }
        if kind != .document, let opened {
            switch await find(opened, edit) {
            case .asOpened(let stored): command = edit.command(on: stored)
            case .ended(let meanwhile):
                readAgain()
                return meanwhile
            }
        }
        let batch = await write([command])
        switch batch.outcome {
        case .cancelled:
            return .refused(WriteNotApprovedError().localizedDescription)
        case .failed(let message):
            // For Qdrant a change of a point that is gone is an error.
            if kind == .vector, let opened, !batch.isConnectionLost, case .ended(.deletedMeanwhile) = await find(opened, edit) {
                readAgain()
                return .deletedMeanwhile
            }
            // The server can have made the change and still answer with an
            // error, as when a replica did not confirm it in time.
            readAgain()
            guard insertsSecondTime(edit.command, refusal: message) else {
                guard kind == .vector, !edit.vectors.isEmpty, !edit.changes.isEmpty else { return .refused(message) }
                // Qdrant carries out the steps of the request in turn, the
                // vector first, and keeps the ones before a refused one.
                return .refused(message + "\n" + L("The vector may already be saved. Before you try again, close this window, reload the collection and open the document again."))
            }
            return .refused(L("An earlier attempt has already saved this document, so nothing was inserted. Close this window and reload the collection to see it."))
        case .succeeded:
            var result = SaveResult.saved
            if kind != .vector, let opened, batch.affected == 0 {
                switch await find(opened, edit) {
                case .asOpened:
                    result = .refused(L("The server did not find the document as it was opened, so nothing was saved. Close this window, reload the collection and open the document again."))
                case .ended(let meanwhile): result = meanwhile
                }
            } else if kind == .search, opened == nil, batch.affected == 0 {
                result = await findHeld(edit) ?? .refused(isTaken(edit.whole?["_id"]))
            }
            readAgain()
            return result
        }
    }

    /// What became of an opened document on the server.
    private enum Found {
        /// Nobody changed it. This is how it was read now.
        case asOpened(BerryDocument)
        case ended(SaveResult)
    }

    /// MongoDB and Elasticsearch check as part of the update that the document
    /// is as it was opened, and it is read again when it was not. The update of
    /// MongoDB asks for the old values, that of Elasticsearch for the version
    /// that was read right before it. Qdrant is only read before the write, so
    /// a change in the moment between the two goes unseen: its writes do not
    /// tell whether a condition was met.
    private func find(_ opened: BerryDocument, _ edit: DocumentEdit) async -> Found {
        let current: BerryDocument?
        do {
            current = try await readStored(opened)
        } catch {
            return .ended(.refused(error.localizedDescription))
        }
        guard let stored = current else {
            guard await hasUnknownRouting(opened) else { return .ended(.deletedMeanwhile) }
            return .ended(.refused(L("This document was saved with a routing value that was not read with it, so the server did not find it by its _id. Nothing was saved. Close this window, reload the collection and open the document again.")))
        }
        // An earlier attempt whose answer was lost.
        if edit.isApplied(to: stored, kind: kind) { return .ended(.saved) }
        let before = DocumentEdit.fields(of: opened, kind: kind), now = DocumentEdit.fields(of: stored, kind: kind)
        let isSame = DocumentDifference(from: before, to: now, kind: kind).isEmpty
        // The vectors count only for an edit of one of them.
        let haveSameVectors = edit.vectors.isEmpty || DocumentEdit.vectorChanges(from: opened, to: stored).isEmpty
        if isSame && haveSameVectors { return .asOpened(stored) }
        return .ended(.changedMeanwhile(kind == .search ? ElasticsearchDocumentID.withoutVersion(stored) : stored))
    }

    /// What a new document finds under its id: itself, after an attempt whose
    /// answer was lost, or another one, which stays as it is. Nil when there
    /// is nothing.
    private func findHeld(_ edit: DocumentEdit) async -> SaveResult? {
        guard let whole = edit.whole, let id = whole[kind == .vector ? "id" : "_id"] else { return nil }
        do {
            guard let stored = try await readStored(whole) else { return nil }
            return edit.isApplied(to: stored, kind: kind) ? .saved : .refused(isTaken(id))
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    private func isTaken(_ id: BerryDocument?) -> String {
        let pointID = kind == .vector ? id.flatMap { PointID($0) } : nil
        let text = pointID?.text ?? id.map { $0.gridCellString } ?? ""
        return L("There is already a document with the id “\(text)”, so nothing was saved. Go back and give the new one another id, or open the other document to change it.")
    }

    /// Whether a document that was not found by its id is still there under a
    /// routing that `opened` does not tell. A search asks every shard.
    private func hasUnknownRouting(_ opened: BerryDocument) async -> Bool {
        guard kind == .search, opened["_routing"] == nil, let id = opened["_id"],
              let filter = DocumentFilter.matching(["_id"], id, kind: kind)
        else { return false }
        let found = try? await documents(.esScroll(index: ref.name, query: filter, pageToken: nil))
        return found?.contains { $0["_routing"] != nil } ?? false
    }

    private func documents(_ query: DataSourceQuery) async throws -> [BerryDocument] {
        var found: [BerryDocument] = []
        for try await event in connection.query(query) {
            if case .items(let documents) = event { found += documents }
        }
        return found
    }

    /// The document with the id of `opened` as the server has it now.
    private func readStored(_ opened: BerryDocument) async throws -> BerryDocument? {
        let id = Self.id(of: opened, kind: kind)
        if let store = connection as? any DocumentLookup { return try await store.document(id, in: ref.name) }
        // A filter cannot hold an id from the upper half of the numbers.
        if kind == .vector, let store = connection as? any VectorSearching, let point = PointID(id) {
            return try await store.point(point, in: ref.name)
        }
        let query: DataSourceQuery
        if kind == .document {
            let exact = DocumentEdit.exactID(id, hasOwnCollation: hasOwnCollation ?? true)
            query = .mongoFind(collection: ref.name, filter: .object([("_id", exact)]), projection: nil, limit: 1)
        } else {
            let name = kind == .vector ? "id" : "_id"
            guard let filter = DocumentFilter.matching([name], opened[name], kind: kind) else { return nil }
            query = kind == .vector
                ? .qdrantScroll(collection: ref.name, filter: filter, pageToken: nil)
                : .esScroll(index: ref.name, query: filter, pageToken: nil)
        }
        return try await documents(query).first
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
}
