import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// Cancellation state reachable from outside the actor (same reasoning as
/// `PostgresCancelBox` in BerryDriverPostgres):
/// `cancelCurrentQuery()` must work while the actor is busy awaiting the
/// in-flight HTTP request.
private final class QdrantCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var current: Task<Void, Never>? {
        get { lock.lock(); defer { lock.unlock() }; return task }
        set { lock.lock(); defer { lock.unlock() }; task = newValue }
    }
}

public actor QdrantConnection: DataSourceConnection {
    public nonisolated let id = UUID()

    let client: QdrantHTTPClient
    private nonisolated let cancelBox = QdrantCancelBox()
    private(set) var isClosed = false
    /// Read when the first search needs it.
    var knownVersion: String?

    /// Batch/page size for scroll and for chunking search results. Search
    /// top-K is usually small, but scroll must batch/paginate so a large
    /// collection is never buffered whole.
    static let batchSize = 1000

    /// `session` is a test's stub; without one the client makes its own.
    init(config: ConnectionConfig, session: URLSession? = nil) throws {
        self.client = try QdrantHTTPClient(config: config, session: session.map(HTTPDriverSession.init(session:)))
    }

    public func listCollections() async throws -> [CollectionRef] {
        guard !isClosed else { throw DataSourceError.notConnected }
        return try await client.listCollections()
    }

    /// See `DataSourceConnection.createCollection` for the `options` shape
    /// this driver expects — validated here so a malformed/missing
    /// `vectorSize` never reaches `QdrantHTTPClient` as a broken request.
    public func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {
        guard !isClosed else { throw DataSourceError.notConnected }
        guard case .int(let size)? = options["vectorSize"], size > 0 else {
            throw DataSourceError.queryFailed("createCollection requires a positive integer \"vectorSize\" field")
        }
        var distance = "Cosine"
        if case .string(let d)? = options["distance"] { distance = d }
        try await client.createCollection(name: ref.name, vectorSize: Int(size), distance: distance)
    }

    public func definition(of collection: String) async throws -> BerryDocument? {
        guard !isClosed else { throw DataSourceError.notConnected }
        return try await client.definition(name: collection)
    }

    /// The payload indexes come before the points: only then does the graph
    /// of a vector get the links that filtered searches use
    /// (https://qdrant.tech/documentation/manage-data/indexing/#payload-index).
    public func create(_ collection: String, from definition: BerryDocument) async throws -> [RefusedSetting] {
        guard !isClosed else { throw DataSourceError.notConnected }
        // No point fits into a collection without its vectors.
        let isRequired: (String) -> Bool = { $0 == "vectors" || $0 == "sparse_vectors" }
        // With shard keys of its own, a collection refuses a point that does
        // not name one.
        let hasShardKeys = QdrantWire.hasShardKeys(definition)
        let later = ["payload_schema", "aliases"] + (hasShardKeys ? ["sharding_method"] : [])
        let fields = definition.fields.filter { !later.contains($0.0) }
        let required = fields.filter { isRequired($0.0) }
        let settings = fields.filter { !isRequired($0.0) }.map { (name: $0.0, value: $0.1) }
        var refused = try await RefusedSetting.leavingOut(settings) { [client] settings in
            let body = BerryDocument.object(required + settings.map { ($0.name, $0.value) })
            try await client.createCollection(name: collection, body: body.jsonObject as? [String: Any] ?? [:])
        }
        // From here on the collection is there, and an error would say that
        // it is not.
        if hasShardKeys { refused.append(.shardKeysOfPoints) }
        for (field, schema) in (definition["payload_schema"] ?? .null).fields {
            do {
                try await client.createPayloadIndex(collection: collection, field: field, schema: schema)
            } catch {
                refused.append(RefusedSetting(name: "payload_schema.\(field)", reason: Self.reason(error)))
            }
        }
        guard case .array(let aliases)? = definition["aliases"] else { return refused }
        let taken: [(alias: String, collection: String)]
        do { taken = try await client.aliases() } catch {
            return refused + [RefusedSetting(name: "aliases", reason: Self.reason(error))]
        }
        for case .string(let alias) in aliases {
            if let owner = taken.first(where: { $0.alias == alias })?.collection {
                refused.append(.aliasInUse(alias, by: owner))
                continue
            }
            do { try await client.createAlias(alias, of: collection) } catch {
                refused.append(RefusedSetting(name: "aliases." + alias, reason: Self.reason(error)))
            }
        }
        return refused
    }

    /// The words of the server alone, where there are any.
    private static func reason(_ error: any Error) -> String {
        switch error as? DataSourceError {
        case .queryFailed(let reason)?, .notAllowed(let reason)?: reason
        default: error.localizedDescription
        }
    }

    public func gaps(of collection: String, definition: BerryDocument) async throws -> [RefusedSetting] {
        guard !isClosed else { throw DataSourceError.notConnected }
        var gaps: [RefusedSetting] = QdrantWire.hasShardKeys(definition) ? [.shardKeysOfPoints] : []
        do { _ = try await client.aliases() } catch DataSourceError.queryFailed(let reason), DataSourceError.notAllowed(let reason) {
            gaps.append(RefusedSetting(name: "aliases", reason: reason))
        }
        return gaps
    }

    // MARK: - Query

    public nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await self.run(request, continuation: continuation)
            }
            cancelBox.current = task
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func run(
        _ request: DataSourceQuery,
        continuation: AsyncThrowingStream<DataSourceEvent, Error>.Continuation
    ) async {
        guard !isClosed else {
            continuation.finish(throwing: DataSourceError.notConnected)
            return
        }
        switch request {
        case .mongoFind, .mongoAggregate, .mongoListIndexes:
            continuation.finish(throwing: DataSourceError.unsupported(
                "QdrantConnection does not support Mongo-shaped queries"
            ))
        case .esSearch, .esScroll:
            continuation.finish(throwing: DataSourceError.unsupported(
                "QdrantConnection does not support Elasticsearch-shaped queries"
            ))
        case .qdrantSearch(let collection, let vector, let filter, let topK, let scoreThreshold):
            await runSearch(
                collection: collection, vector: vector, filter: filter,
                topK: topK, scoreThreshold: scoreThreshold, continuation: continuation
            )
        case .qdrantScroll(let collection, let filter, let pageToken, let withVectors):
            await runScroll(
                collection: collection, filter: filter, pageToken: pageToken, withVectors: withVectors,
                continuation: continuation
            )
        }
    }

    private func runSearch(
        collection: String, vector: VectorQuery, filter: BerryDocument?, topK: Int, scoreThreshold: Double?,
        continuation: AsyncThrowingStream<DataSourceEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let points = try await nearest(
                to: vector, in: collection, filter: filter, topK: topK, scoreThreshold: scoreThreshold
            )
            let docs = points.map(QdrantWire.document(fromPointJSON:))
            for chunk in docs.chunked(into: Self.batchSize) {
                continuation.yield(.items(chunk))
            }
            continuation.yield(.complete(
                DataSourceStats(itemsReturned: docs.count, duration: clock.now - started, nextPageToken: nil)
            ))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private func runScroll(
        collection: String, filter: BerryDocument?, pageToken: String?, withVectors: Bool,
        continuation: AsyncThrowingStream<DataSourceEvent, Error>.Continuation
    ) async {
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let page = try await client.scroll(
                collection: collection, filter: filter, pageToken: pageToken,
                limit: Self.batchSize, withVector: withVectors
            )
            let docs = page.points.map(QdrantWire.document(fromPointJSON:))
            if !docs.isEmpty { continuation.yield(.items(docs)) }
            continuation.yield(.complete(
                DataSourceStats(itemsReturned: docs.count, duration: clock.now - started, nextPageToken: page.nextPageToken)
            ))
            continuation.finish()
        } catch {
            continuation.finish(throwing: Self.mapError(error))
        }
    }

    private static func mapError(_ error: Error) -> DataSourceError {
        if let dataSourceError = error as? DataSourceError { return dataSourceError }
        if error is CancellationError { return .cancelled }
        return .connectionFailed(error.localizedDescription)
    }

    // MARK: - Write

    public func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        guard !isClosed else { throw DataSourceError.notConnected }
        try DataSourceDangerGuard.requireDocumentID(change)
        switch change {
        case .insert(let collection, let document):
            return try await insert(collection: collection, document: document)
        case .update(let collection, let id, let patch):
            return try await update(collection: collection, id: id, patch: patch)
        case .delete(let collection, let id):
            return try await delete(collection: collection, id: id)
        case .updateByFilter:
            throw DataSourceError.unsupported("Qdrant does not support filter-based bulk update — use the point's id.")
        case .deleteByFilter(let collection, _, _) where DataSourceDangerGuard.isUnfiltered(change):
            return try await deleteAll(collection: collection)
        case .deleteByFilter:
            throw DataSourceError.unsupported("Qdrant does not support filter-based bulk delete — use the point's id.")
        case .dropCollection(let collection):
            try await client.dropCollection(name: collection)
            return DataSourceWriteResult(affectedCount: 0)
        case .createIndex:
            throw DataSourceError.unsupported("Qdrant does not support index management through the shell.")
        case .dropIndex:
            throw DataSourceError.unsupported("Qdrant does not support index management through the shell.")
        case .renameCollection:
            throw DataSourceError.unsupported("Qdrant does not support renaming a collection through the shell.")
        }
    }

    /// Expects `document` shaped as `.object` with an optional `"id"` field,
    /// a required `"vector"` field, and an optional `"payload"` field — the
 /// point shape a caller builds for `.insert`.
    private func insert(collection: String, document: BerryDocument) async throws -> DataSourceWriteResult {
        guard let vectorDoc = document["vector"], let vector = QdrantWire.vectorValue(from: vectorDoc) else {
            throw DataSourceError.queryFailed("Insert requires a \"vector\" field")
        }
        let idDoc = document["id"] ?? .string(UUID().uuidString)
        let pointID = QdrantWire.pointID(from: idDoc)
        let payload = try Self.payloadDict(from: document["payload"])
        try await client.upsertPoint(collection: collection, id: pointID, vector: vector, payload: payload)
        return DataSourceWriteResult(affectedCount: 1, insertedID: idDoc)
    }

    /// Changes only what `patch` names: the vectors in `"vector"`, the fields
    /// in `"payload"`, and what `"removedVectors"` and `"removedPayload"`
    /// list by name. It never makes a point.
    private func update(collection: String, id: BerryDocument, patch: BerryDocument) async throws -> DataSourceWriteResult {
        let pointID = QdrantWire.pointID(from: id)
        let payload = try Self.payloadDict(from: patch["payload"])
        var vector: Any?
        if let vectorDoc = patch["vector"] {
            // Without it the payload would be merged and the vector stay,
            // which is not what the patch says.
            guard let value = QdrantWire.vectorValue(from: vectorDoc) else {
                throw DataSourceError.queryFailed("Update patch has a \"vector\" that is none")
            }
            vector = value
        }
        let removedVectors = Self.names(in: patch["removedVectors"])
        let removedPayload = Self.names(in: patch["removedPayload"])
        let removesNothing = removedVectors.isEmpty && removedPayload.isEmpty
        if removesNothing, vector == nil, payload == nil {
            throw DataSourceError.queryFailed("Update patch must include \"vector\" and/or \"payload\"")
        }
        if removesNothing, payload == nil, let vector {
            try await client.updateVectors(collection: collection, id: pointID, vector: vector)
        } else if removesNothing, vector == nil, let payload {
            try await client.setPayload(collection: collection, id: pointID, payload: payload)
        } else {
            try await client.changePoint(
                collection: collection, id: pointID, vector: vector, removedVectors: removedVectors,
                payload: payload, removedPayload: removedPayload
            )
        }
        return DataSourceWriteResult(affectedCount: 1)
    }

    private static func names(in list: BerryDocument?) -> [String] {
        guard case .array(let names)? = list else { return [] }
        return names.compactMap { name in
            if case .string(let text) = name { text } else { nil }
        }
    }

    /// The caller has confirmed the write before it gets here.
    private func deleteAll(collection: String) async throws -> DataSourceWriteResult {
        let countBefore = try? await client.collectionInfo(name: collection).pointsCount
        try await client.deleteByFilter(collection: collection, filter: [:])
        return DataSourceWriteResult(affectedCount: countBefore ?? 0)
    }

    private func delete(collection: String, id: BerryDocument) async throws -> DataSourceWriteResult {
        let pointID = QdrantWire.pointID(from: id)
        try await client.deleteByIDs(collection: collection, ids: [pointID])
        return DataSourceWriteResult(affectedCount: 1)
    }

    private static func payloadDict(from doc: BerryDocument?) throws -> [String: Any]? {
        guard let doc, doc != .null else { return nil }
        guard case .object = doc else { throw DataSourceError.queryFailed("\"payload\" has to be an object") }
        return doc.jsonObject as? [String: Any]
    }

    // MARK: - Control

    public nonisolated func cancelCurrentQuery() {
        cancelBox.current?.cancel()
    }

    public nonisolated var introspector: any DataSourceIntrospector {
        QdrantIntrospector(client: client)
    }

    public func ping() async -> Bool {
        guard !isClosed else { return false }
        return await client.ping()
    }

    public func serverVersion() async throws -> String? {
        guard !isClosed else { throw DataSourceError.notConnected }
        return try await client.serverVersion()
    }

    public func close() async {
        isClosed = true
    }
}

extension Array {
    fileprivate func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
