import BerryDataSourceKit
import Foundation

extension QdrantConnection: VectorSearching {
    public func vectorFields(of collection: String) async throws -> [VectorField] {
        guard !isClosed else { throw DataSourceError.notConnected }
        return try await client.vectorFields(of: collection)
    }

    public func point(_ id: PointID, in collection: String) async throws -> BerryDocument? {
        guard !isClosed else { throw DataSourceError.notConnected }
        return try await client.point(id, in: collection)
    }

    /// The version that brought the Query API
    /// (https://qdrant.tech/documentation/concepts/hybrid-queries/).
    private static let firstWithQueryAPI = "1.10"

    /// The points nearest to `query`, which is held against the vectors of
    /// the collection first, so that a wrong one is not sent and the message
    /// can say what the collection takes.
    func nearest(
        to query: VectorQuery, in collection: String, filter: BerryDocument?, topK: Int, scoreThreshold: Double?
    ) async throws -> QdrantHTTPClient.QdrantSearchResults {
        let fields = try await client.vectorFields(of: collection)
        if let refusal = query.refusal(by: fields) { throw DataSourceError.refused(refusal) }
        let kind = fields.first { $0.name == query.using }?.kind
        /// What a server before the Query API has.
        func searchTheOldWay() async throws -> QdrantHTTPClient.QdrantSearchResults {
            guard case .dense(let numbers) = query.target, query.using == nil, kind == .dense else {
                throw DataSourceError.refused(.tooOldForVectorQuery(version: knownVersion))
            }
            return try await client.search(
                collection: collection, vector: numbers, filter: filter, topK: topK, scoreThreshold: scoreThreshold,
                loadsVectors: query.loadsVectors
            )
        }
        if knownVersion == nil { knownVersion = try? await client.version() }
        if let version = knownVersion, version.compare(Self.firstWithQueryAPI, options: .numeric) == .orderedAscending {
            return try await searchTheOldWay()
        }
        var sent = query
        if kind == .multi, case .dense(let numbers) = query.target { sent.target = .multi([numbers]) }
        do {
            return try await client.nearest(
                to: sent, in: collection, filter: filter, topK: topK, scoreThreshold: scoreThreshold
            )
        } catch DataSourceError.queryFailed("HTTP 404") where knownVersion == nil {
            // A server that does not tell its version is taken for a new one
            // until it turns out not to have the route. The 404 for a point that
            // is not there carries a reason, so its message is another one.
            return try await searchTheOldWay()
        }
    }
}

extension QdrantHTTPClient {
    /// `GET /` answers without the API key as well
    /// (https://github.com/qdrant/qdrant/blob/v1.10.1/src/actix/mod.rs#L84).
    func version() async throws -> String? {
        let req = try request(method: "GET", path: "")
        return try await send(req, .reads)["version"] as? String
    }

    /// https://api.qdrant.tech/api-reference/collections/get-collection
    func vectorFields(of collection: String) async throws -> [VectorField] {
        let req = try request(method: "GET", path: "collections/\(collection)")
        let result = try await send(req, .reads)["result"] as? [String: Any]
        let config = result?["config"] as? [String: Any]
        guard let params = config?["params"] as? [String: Any] else {
            throw DataSourceError.refused(.collectionNotDescribed)
        }
        return QdrantWire.vectorFields(fromParams: params)
    }

    /// https://api.qdrant.tech/api-reference/points/get-points
    func point(_ id: PointID, in collection: String) async throws -> BerryDocument? {
        let body: [String: Any] = ["ids": [id.jsonObject], "with_payload": true, "with_vector": true]
        let req = try request(method: "POST", path: "collections/\(collection)/points", jsonBody: body)
        let points = try await send(req, .reads)["result"] as? [[String: Any]]
        guard let point = points?.first else { return nil }
        let document = QdrantWire.document(fromPointJSON: point)
        // One without vectors is whole as well, and is saved with none.
        guard document["vector"] == nil, case .object(let fields) = document else { return document }
        return .object(fields + [("vector", .object([]))])
    }

    /// https://api.qdrant.tech/api-reference/search/query-points
    func nearest(
        to query: VectorQuery, in collection: String, filter: BerryDocument?, topK: Int, scoreThreshold: Double?
    ) async throws -> QdrantSearchResults {
        var body: [String: Any] = [
            "query": QdrantWire.requestValue(of: query.target),
            "limit": topK,
            "with_payload": true,
            "with_vector": query.loadsVectors,
        ]
        if let using = query.using { body["using"] = using }
        if let filter { body["filter"] = filter.jsonObject }
        if let scoreThreshold { body["score_threshold"] = scoreThreshold }
        let req = try request(method: "POST", path: "collections/\(collection)/points/query", jsonBody: body)
        let result = try await send(req, .reads)["result"] as? [String: Any]
        return QdrantSearchResults(points: result?["points"] as? [[String: Any]] ?? [])
    }
}

extension QdrantWire {
    /// `params` has the one vector without a name, or the vectors by name,
    /// under `vectors`, and the sparse ones by name under `sparse_vectors`
    /// (https://qdrant.tech/documentation/concepts/collections/). The one
    /// without a name comes first, the others follow by name.
    static func vectorFields(fromParams params: [String: Any]) -> [VectorField] {
        let vectors = params["vectors"] as? [String: Any] ?? [:]
        let sparse = params["sparse_vectors"] as? [String: Any] ?? [:]
        var fields: [VectorField] = []
        if vectors["size"] is NSNumber {
            fields.append(vectorField(nil, vectors))
        } else {
            for (name, value) in vectors {
                guard let settings = value as? [String: Any] else { continue }
                fields.append(vectorField(name.isEmpty ? nil : name, settings))
            }
        }
        for name in sparse.keys { fields.append(VectorField(name: name, kind: .sparse)) }
        return fields.sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    private static func vectorField(_ name: String?, _ settings: [String: Any]) -> VectorField {
        let isMulti = settings["multivector_config"] is [String: Any]
        return VectorField(
            name: name, kind: isMulti ? .multi : .dense, size: (settings["size"] as? NSNumber)?.intValue,
            distance: settings["distance"] as? String, datatype: settings["datatype"] as? String
        )
    }

    static func requestValue(of target: VectorQuery.Target) -> Any {
        switch target {
        case .dense(let numbers):
            return numbers.map(Double.init)
        case .sparse(let indices, let values):
            let sparse: [String: Any] = ["indices": indices, "values": values.map(Double.init)]
            return sparse
        case .multi(let rows):
            let document = BerryDocument.array(rows.map { BerryDocument.vector($0) })
            return vectorValue(from: document) ?? []
        case .point(let id):
            return id.jsonObject
        }
    }
}
