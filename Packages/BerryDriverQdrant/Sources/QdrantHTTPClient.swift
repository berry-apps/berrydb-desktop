import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// Best-effort collection metadata from `GET /collections/{name}` — vector
/// size/distance feed `inferredSchema`.
struct QdrantCollectionInfo: Sendable {
    let pointsCount: Int?
    let vectorSize: Int?
    let distance: String?
}

/// Thin REST/JSON client over `URLSession` — zero vendored dependency, same
/// pattern as the AI client. Every method
/// maps failures to `DataSourceError` so the actor above never touches
/// HTTP/JSON details directly.
struct QdrantHTTPClient: Sendable {
    let baseURL: URL
    /// Pragmatic reuse of `ConnectionConfig.password` as the Qdrant API key:
    /// Qdrant auth is a single header value, not a user/password pair, but
 /// `ConnectionConfig` has no dedicated "API key"
    /// secret shape yet. Growing it for one driver isn't worth it for v1 —
    /// revisit if a second header-only-auth driver shows up.
    let apiKey: String?
    let session: HTTPDriverSession

    /// `session` is a test's stub; without one the client makes its own for
    /// the base URL, which checks the certificate the way the profile asks.
    init(config: ConnectionConfig, session: HTTPDriverSession? = nil) throws {
        guard let host = config.host, !host.isEmpty else {
            throw DataSourceError.connectionFailed("Missing host")
        }
        var components = URLComponents()
        components.scheme = config.tlsMode == .disable ? "http" : "https"
        components.host = host
        components.port = config.port ?? 6333
        guard let url = components.url else {
            throw DataSourceError.connectionFailed("Invalid host/port")
        }
        self.baseURL = url
        self.apiKey = config.password
        self.session = try session ?? HTTPDriverSession(config: config, endpoint: url)
    }

    // MARK: Request plumbing

    func request(
        method: String, path: String, query: [URLQueryItem] = [], jsonBody: [String: Any]? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false
        ) else {
            throw DataSourceError.connectionFailed("Invalid request URL")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw DataSourceError.connectionFailed("Invalid request URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let apiKey, !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "api-key")
        }
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            } catch {
                throw DataSourceError.queryFailed("Could not encode request body: \(error.localizedDescription)")
            }
        }
        return req
    }

    /// A request about one collection, whose name stays one part of the path
    /// (`QueryRefusal.isOnePathPart`). `path` is what follows the name.
    func request(
        method: String, collection: String, path: String = "", query: [URLQueryItem] = [], jsonBody: [String: Any]? = nil
    ) throws -> URLRequest {
        guard QueryRefusal.isOnePathPart(collection) else {
            throw DataSourceError.refused(.noCollectionName(collection))
        }
        let whole = path.isEmpty ? "collections/\(collection)" : "collections/\(collection)/\(path)"
        return try request(method: method, path: whole, query: query, jsonBody: jsonBody)
    }

    func send(_ request: URLRequest, _ effect: HTTPRequestEffect) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, effect: effect)
        } catch let error as DriverError {
            throw DataSourceError(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DataSourceError.connectionFailed("Non-HTTP response from Qdrant")
        }
        if HTTPDriverSession.isRedirect(http) {
            throw DataSourceError.connectionFailed("Refused HTTP \(http.statusCode) redirect from Qdrant")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let message = Self.errorMessage(status: http.statusCode, json: json)
            throw http.statusCode == 403 ? DataSourceError.notAllowed(message) : .queryFailed(message)
        }
        guard let json else {
            throw DataSourceError.queryFailed("Qdrant returned a non-JSON response (HTTP \(http.statusCode))")
        }
        return json
    }

    private static func errorMessage(status: Int, json: [String: Any]?) -> String {
        if let statusField = json?["status"] as? [String: Any], let error = statusField["error"] as? String {
            return "HTTP \(status): \(error)"
        }
        if let statusField = json?["status"] as? String {
            return "HTTP \(status): \(statusField)"
        }
        return "HTTP \(status)"
    }

    // MARK: Collections

    func listCollections() async throws -> [CollectionRef] {
        let req = try request(method: "GET", path: "collections")
        let json = try await send(req, .reads)
        let result = json["result"] as? [String: Any]
        let collections = result?["collections"] as? [[String: Any]] ?? []
        return collections.compactMap { entry in
            (entry["name"] as? String).map { CollectionRef(name: $0) }
        }
    }

    /// `PUT /collections/{name}` — explicit collection creation
 /// Qdrant has no implicit-creation-on-insert
    /// equivalent to Mongo's, so this is the only path into an existing
    /// collection. Caller (`QdrantConnection.createCollection`) has already
    /// validated `vectorSize`/`distance`.
    func createCollection(name: String, vectorSize: Int, distance: String) async throws {
        try await createCollection(name: name, body: ["vectors": ["size": vectorSize, "distance": distance]])
    }

    func createCollection(name: String, body: [String: Any]) async throws {
        let req = try request(method: "PUT", collection: name, jsonBody: body)
        _ = try await send(req, .writesOnce)
    }

    func dropCollection(name: String) async throws {
        _ = try await send(request(method: "DELETE", collection: name), .writes)
    }

    /// See `QdrantWire.definition(fromInfoJSON:)`.
    func definition(name: String) async throws -> BerryDocument {
        let json = try await send(request(method: "GET", collection: name), .reads)
        // A user who may not list them gets the rest; `gaps` says so.
        let own = ((try? await aliases()) ?? []).filter { $0.collection == name }.map(\.alias)
        return QdrantWire.definition(fromInfoJSON: json["result"] as? [String: Any] ?? [:], aliases: own.sorted())
    }

    /// https://api.qdrant.tech/api-reference/aliases/get-collections-aliases
    func aliases() async throws -> [(alias: String, collection: String)] {
        let result = try await send(request(method: "GET", path: "aliases"), .reads)["result"] as? [String: Any]
        return (result?["aliases"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let alias = entry["alias_name"] as? String, let collection = entry["collection_name"] as? String else { return nil }
            return (alias, collection)
        }
    }

    /// Takes the alias from a collection that has it
    /// (https://api.qdrant.tech/api-reference/aliases/update-aliases).
    func createAlias(_ alias: String, of collection: String) async throws {
        let action = ["create_alias": ["collection_name": collection, "alias_name": alias]]
        _ = try await send(request(method: "POST", path: "collections/aliases", jsonBody: ["actions": [action]]), .writesTheSame)
    }

    /// `schema` is the name of a type, or the type with its parameters
    /// (https://qdrant.tech/documentation/manage-data/indexing/#payload-index).
    func createPayloadIndex(collection: String, field: String, schema: BerryDocument) async throws {
        let req = try request(
            method: "PUT", collection: collection, path: "index",
            query: Self.waitForResult, jsonBody: ["field_name": field, "field_schema": schema.jsonObject]
        )
        _ = try await send(req, .writesTheSame)
    }

    func collectionInfo(name: String) async throws -> QdrantCollectionInfo {
        let req = try request(method: "GET", collection: name)
        let json = try await send(req, .reads)
        let result = json["result"] as? [String: Any]
        let pointsCount = (result?["points_count"] as? NSNumber)?.intValue
        let params = (result?["config"] as? [String: Any])?["params"] as? [String: Any]

        var size: Int?
        var distance: String?
        if let vectors = params?["vectors"] as? [String: Any] {
            if let s = (vectors["size"] as? NSNumber)?.intValue {
                size = s
                distance = vectors["distance"] as? String
            } else {
                // Named-vector collection — best-effort: report the first one
                // (scopes to a single default vector).
                for (_, value) in vectors {
                    guard let dict = value as? [String: Any] else { continue }
                    size = (dict["size"] as? NSNumber)?.intValue
                    distance = dict["distance"] as? String
                    break
                }
            }
        }
        return QdrantCollectionInfo(pointsCount: pointsCount, vectorSize: size, distance: distance)
    }

    // MARK: Query

    /// Search hits from Qdrant. Marked `@unchecked Sendable` because the
    /// underlying JSON dictionary contains `Any` values that cross the actor boundary.
    struct QdrantSearchResults: @unchecked Sendable, RandomAccessCollection {
        typealias Element = [String: Any]
        typealias Index = Int

        let points: [[String: Any]]

        init(points: [[String: Any]]) {
            self.points = points
        }

        var startIndex: Int { points.startIndex }
        var endIndex: Int { points.endIndex }
        subscript(position: Int) -> [String: Any] { points[position] }
    }

    func search(
        collection: String, vector: [Float], filter: BerryDocument?, topK: Int, scoreThreshold: Double?,
        loadsVectors: Bool = false
    ) async throws -> QdrantSearchResults {
        var body: [String: Any] = [
            "vector": vector.map(Double.init),
            "limit": topK,
            "with_payload": true,
            "with_vector": loadsVectors,
        ]
        if let filter { body["filter"] = filter.jsonObject }
        if let scoreThreshold { body["score_threshold"] = scoreThreshold }
        let req = try request(method: "POST", collection: collection, path: "points/search", jsonBody: body)
        let json = try await send(req, .reads)
        return QdrantSearchResults(points: (json["result"] as? [[String: Any]]) ?? [])
    }

    /// Result of a scroll query in Qdrant. Marked `@unchecked Sendable` because
    /// the underlying JSON points dictionary contains `Any` values that cross
    /// the actor boundary.
    struct QdrantScrollPage: @unchecked Sendable {
        let points: [[String: Any]]
        let nextPageToken: String?

        init(points: [[String: Any]], nextPageToken: String?) {
            self.points = points
            self.nextPageToken = nextPageToken
        }
    }

    /// One page per call — `nextPageToken` drives the next `scroll` the same
    /// way DynamoDB's `LastEvaluatedKey` drives sequential paging
 /// no seek, caller passes the token back in.
    func scroll(
        collection: String, filter: BerryDocument?, pageToken: String?, limit: Int, withVector: Bool
    ) async throws -> QdrantScrollPage {
        var body: [String: Any] = [
            "limit": limit,
            "with_payload": true,
            "with_vector": withVector,
        ]
        if let filter { body["filter"] = filter.jsonObject }
        if let pageToken { body["offset"] = Self.decodeOffset(pageToken) }
        let req = try request(method: "POST", collection: collection, path: "points/scroll", jsonBody: body)
        let json = try await send(req, .reads)
        let result = json["result"] as? [String: Any]
        let points = (result?["points"] as? [[String: Any]]) ?? []
        let nextOffset = result?["next_page_offset"]
        let nextToken: String? =
            if nextOffset == nil || nextOffset is NSNull { nil } else { Self.encodeOffset(nextOffset!) }
        return QdrantScrollPage(points: points, nextPageToken: nextToken)
    }

    // MARK: Write

    /// `wait=true` on every write below: Qdrant applies writes asynchronously
    /// by default, so a query issued right after an unwaited write can miss
    /// it. BerryDB always previews-then-applies and the UI expects
    /// the change visible immediately afterward, so this trades a little
    /// latency for read-after-write consistency.
    ///
    /// Writes to points by id can be sent again: Qdrant documents that
    /// carrying one out several times equals doing it once
    /// (https://qdrant.tech/documentation/manage-data/points/#idempotence).
    private static let waitForResult = [URLQueryItem(name: "wait", value: "true")]

    /// `vector` is a list of numbers, or for a collection of named, sparse or
    /// multiple vectors what `QdrantWire.vectorValue(from:)` makes of them.
    func upsertPoint(collection: String, id: Any, vector: Any, payload: [String: Any]?) async throws {
        var point: [String: Any] = ["id": id, "vector": vector]
        if let payload { point["payload"] = payload }
        let req = try request(
            method: "PUT", collection: collection, path: "points",
            query: Self.waitForResult, jsonBody: ["points": [point]]
        )
        _ = try await send(req, .writesTheSame)
    }

    /// Merges into the existing payload without touching the vector — used
    /// for a payload-only `.update` so a partial patch never wipes the vector.
    func setPayload(collection: String, id: Any, payload: [String: Any]) async throws {
        let body: [String: Any] = ["payload": payload, "points": [id]]
        let req = try request(
            method: "POST", collection: collection, path: "points/payload",
            query: Self.waitForResult, jsonBody: body
        )
        _ = try await send(req, .writesTheSame)
    }

    /// Replaces only the vectors in `vector`, which has the forms of
    /// `upsertPoint`. The other named ones and the payload stay, and a point
    /// that is gone is an error and not made again
    /// (https://qdrant.tech/documentation/manage-data/points/#update-vectors,
    /// since 1.2).
    func updateVectors(collection: String, id: Any, vector: Any) async throws {
        let point: [String: Any] = ["id": id, "vector": vector]
        let req = try request(
            method: "PUT", collection: collection, path: "points/vectors",
            query: Self.waitForResult, jsonBody: ["points": [point]]
        )
        _ = try await send(req, .writesTheSame)
    }

    /// Several changes of one point in one request
    /// (https://api.qdrant.tech/api-reference/points/batch-update). The
    /// server carries them out in this order and stops at one that it
    /// refuses. A vector can be refused for its size, so it comes first.
    func changePoint(
        collection: String, id: Any, vector: Any?, removedVectors: [String], payload: [String: Any]?, removedPayload: [String]
    ) async throws {
        var operations: [[String: Any]] = []
        if let vector {
            let point: [String: Any] = ["id": id, "vector": vector]
            operations.append(["update_vectors": ["points": [point]]])
        }
        if !removedVectors.isEmpty {
            operations.append(["delete_vectors": ["points": [id], "vector": removedVectors] as [String: Any]])
        }
        if let payload { operations.append(["set_payload": ["payload": payload, "points": [id]] as [String: Any]]) }
        if !removedPayload.isEmpty {
            let keys = removedPayload.compactMap(DocumentFilter.payloadKey)
            operations.append(["delete_payload": ["keys": keys, "points": [id]] as [String: Any]])
        }
        let req = try request(
            method: "POST", collection: collection, path: "points/batch",
            query: Self.waitForResult, jsonBody: ["operations": operations]
        )
        _ = try await send(req, .writesTheSame)
    }

    func deleteByIDs(collection: String, ids: [Any]) async throws {
        let req = try request(
            method: "POST", collection: collection, path: "points/delete",
            query: Self.waitForResult, jsonBody: ["points": ids]
        )
        _ = try await send(req, .writesTheSame)
    }

    /// An empty filter `{}` matches every point. Not sent again:
    /// it would also delete the points added since the first request.
    func deleteByFilter(collection: String, filter: [String: Any]) async throws {
        let req = try request(
            method: "POST", collection: collection, path: "points/delete",
            query: Self.waitForResult, jsonBody: ["filter": filter]
        )
        _ = try await send(req, .writes)
    }

    func ping() async -> Bool {
        guard let req = try? request(method: "GET", path: "collections") else { return false }
        return (try? await send(req, .reads)) != nil
    }

    /// The root answers with the title and the version of the server, without
    /// the API key as well
    /// (https://github.com/qdrant/qdrant/blob/v1.10.1/src/actix/mod.rs#L84).
    func serverVersion() async throws -> String? {
        try await send(request(method: "GET", path: ""), .reads)["version"] as? String
    }

    // MARK: Page token encoding

    /// `next_page_offset` is a number or a string ID depending on the
    /// collection's ID type — tag it so the opaque `String`
    /// `DataSourceStats.nextPageToken` round-trips either shape intact.
    private static func encodeOffset(_ value: Any) -> String {
        if let s = value as? String { return "s:" + s }
        if let n = value as? NSNumber { return "n:" + n.stringValue }
        return "s:" + String(describing: value)
    }

    private static func decodeOffset(_ token: String) -> Any {
        if token.hasPrefix("n:"), let n = UInt64(token.dropFirst(2)) { return n }
        if token.hasPrefix("s:") { return String(token.dropFirst(2)) }
        return token
    }
}
