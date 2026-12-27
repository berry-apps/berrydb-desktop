import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// One page of a PIT + `search_after` scroll. Marked
/// `@unchecked Sendable` because the underlying JSON dictionary contains `Any`
/// values that cross the actor boundary.
struct ElasticsearchScrollPage: @unchecked Sendable {
    let hits: [[String: Any]]
    /// nil once the PIT has been closed (last page reached).
    let nextPageToken: String?
    let missing: MissingResults?
}

/// Thin REST/JSON client over `URLSession` — zero vendored dependency, same
/// pattern as `QdrantHTTPClient` (no maintained
/// Swift Elasticsearch client exists either). Every method maps failures to
/// `DataSourceError` so the actor above never touches HTTP/JSON details
/// directly.
struct ElasticsearchHTTPClient: Sendable {
    let baseURL: URL
    private let authHeader: (name: String, value: String)?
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
        components.port = config.port ?? 9200
        guard let url = components.url else {
            throw DataSourceError.connectionFailed("Invalid host/port")
        }
        self.baseURL = url
        self.authHeader = Self.authHeader(config: config)
        self.session = try session ?? HTTPDriverSession(config: config, endpoint: url)
    }

    /// API key wins over Basic auth when both are set — self-hosted clusters
    /// default to Basic (`username`/`password`), Elastic Cloud/Serverless
 /// pushes/requires API keys. `elasticsearchAPIKey`
    /// is expected already `base64(id:api_key)`-encoded, the same "encoded"
    /// value ES's own `POST /_security/api_key` response returns — BerryDB
    /// does not mint keys itself in v1, only consumes an existing one.
    private static func authHeader(config: ConnectionConfig) -> (name: String, value: String)? {
        if let apiKey = config.elasticsearchAPIKey, !apiKey.isEmpty {
            return ("Authorization", "ApiKey \(apiKey)")
        }
        if let username = config.username, !username.isEmpty {
            let raw = "\(username):\(config.password ?? "")"
            return ("Authorization", "Basic \(Data(raw.utf8).base64EncodedString())")
        }
        return nil
    }

    // MARK: Request plumbing

    private func request(
        method: String, path: String, documentID: String? = nil, query: [URLQueryItem] = [], jsonBody: [String: Any]? = nil
    ) throws -> URLRequest {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false
        ) else {
            throw DataSourceError.connectionFailed("Invalid request URL")
        }
        if let documentID {
            guard !Self.readsAsPath(documentID) else { throw DataSourceError.refused(.idReadsAsPath(documentID)) }
            // An id can hold any character, a slash too.
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
            components.percentEncodedPath += "/" + (documentID.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }
        if !query.isEmpty {
            components.queryItems = query
            // `URLComponents` leaves a plus as it is, and a server reads it as
            // a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else {
            throw DataSourceError.connectionFailed("Invalid request URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let authHeader {
            req.setValue(authHeader.value, forHTTPHeaderField: authHeader.name)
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

    /// Whether a proxy that resolves the dots and joins the slashes of a
    /// path (https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2.3) could
    /// make another document of `id`, or none: `DELETE /logs/_doc/..` is then
    /// the request that deletes the index. Encoding does not prevent it, since
    /// a proxy can decode the path first, as nginx does
    /// (https://nginx.org/en/docs/http/ngx_http_core_module.html#location).
    private static func readsAsPath(_ id: String) -> Bool {
        let parts = id.split { $0 == "/" || $0 == "\\" }
        if parts.contains(".") || parts.contains("..") { return true }
        return id.contains("/") && id.split(separator: "/").count < 2
    }

    private struct Answer {
        let json: [String: Any]
        let data: Data
        let response: HTTPURLResponse
    }

    private func send(_ request: URLRequest, _ effect: HTTPRequestEffect) async throws -> [String: Any] {
        try await answer(to: request, effect).json
    }

    private func answer(to request: URLRequest, _ effect: HTTPRequestEffect) async throws -> Answer {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, effect: effect)
        } catch let error as DriverError {
            throw DataSourceError(error)
        }
        guard let http = response as? HTTPURLResponse else {
            throw DataSourceError.connectionFailed("Non-HTTP response from Elasticsearch")
        }
        if HTTPDriverSession.isRedirect(http) {
            throw DataSourceError.connectionFailed("Refused HTTP \(http.statusCode) redirect from Elasticsearch")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(http.statusCode) else {
            let message = Self.errorMessage(status: http.statusCode, json: json)
            throw http.statusCode == 403 ? DataSourceError.notAllowed(message) : .queryFailed(message)
        }
        guard let json else {
            throw DataSourceError.queryFailed("Elasticsearch returned a non-JSON response (HTTP \(http.statusCode))")
        }
        return Answer(json: json, data: data, response: http)
    }

    private static func errorMessage(status: Int, json: [String: Any]?) -> String {
        if let error = json?["error"] as? [String: Any], let reason = error["reason"] as? String {
            return "HTTP \(status): \(reason)"
        }
        if let error = json?["error"] as? String {
            return "HTTP \(status): \(error)"
        }
        return "HTTP \(status)"
    }

 // MARK: Indices

    /// `GET /_resolve/index/*` — NOT `_cat/indices`, which Elastic's own docs
    /// scope to human/CLI consumption rather than application use. The
    /// default wildcard excludes hidden/dot-prefixed system indices, same
    /// "user's own objects only" scope as Postgres excluding system schemas.
    func listIndices() async throws -> [CollectionRef] {
        let req = try request(method: "GET", path: "_resolve/index/*")
        let json = try await send(req, .reads)
        let indices = (json["indices"] as? [[String: Any]]) ?? []
        return indices.compactMap { entry in
            (entry["name"] as? String).map { CollectionRef(name: $0) }
        }
    }

    /// `GET /_resolve/index/*`, with the aliases and the data streams that
    /// `listIndices` leaves out
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-indices-resolve-index).
    func searchNames() async throws -> [SearchName] {
        let json = try await send(request(method: "GET", path: "_resolve/index/*"), .reads)
        let kinds: [(key: String, kind: SearchName.Kind)] = [
            ("indices", .index), ("aliases", .alias), ("data_streams", .dataStream),
        ]
        var names: [SearchName] = []
        for (key, kind) in kinds {
            for entry in json[key] as? [[String: Any]] ?? [] {
                if let name = entry["name"] as? String { names.append(SearchName(name: name, kind: kind)) }
            }
        }
        return names
    }

    /// `GET /{index}/_field_caps`, one flat list where `_mapping` has a tree
    /// for each index: nested fields, multi-fields, runtime fields and aliases
    /// are all in it, and it takes aliases, data streams and patterns
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-field-caps).
    func fields(of index: String) async throws -> [SearchField] {
        let json = try await send(request(method: "GET", path: "\(Self.onePart(index))/_field_caps", query: [
            URLQueryItem(name: "fields", value: "*"), URLQueryItem(name: "ignore_unavailable", value: "true"),
        ]), .reads)
        return ElasticsearchWire.fields(fromCapabilities: json)
    }

    /// `PUT /{name}` with an empty body — dynamic mapping infers field types
    /// from the first document indexed, so no upfront mapping is required.
    func createIndex(name: String, body: [String: Any]? = nil) async throws {
        let req = try request(method: "PUT", path: Self.onePart(name), jsonBody: body)
        _ = try await send(req, .writesOnce)
    }

    /// The aliases, the mappings and the settings of an index
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-indices-get).
    func definition(index: String) async throws -> BerryDocument {
        let json = try await send(request(method: "GET", path: Self.onePart(index)), .reads)
        guard let entry = json[index] as? [String: Any] else {
            throw DataSourceError.queryFailed("Elasticsearch did not describe the index")
        }
        return ElasticsearchWire.definition(fromIndexJSON: entry)
    }

    /// The other indexes that have `alias`.
    func indexes(withAlias alias: String) async throws -> [String] {
        do {
            return try await send(request(method: "GET", path: "_alias/\(Self.onePart(alias))"), .reads).keys.sorted()
        } catch DataSourceError.queryFailed(let message) where message.hasPrefix("HTTP 404") { return [] }
    }

    func putSetting(index: String, name: String, value: BerryDocument) async throws {
        let req = try request(method: "PUT", path: "\(Self.onePart(index))/_settings", jsonBody: ["index": [name: value.jsonObject]])
        _ = try await send(req, .writesTheSame)
    }

    /// Not sent again: a program that keeps writing can have created the
    /// index anew since the first request dropped it.
    func dropIndex(name: String) async throws {
        let req = try request(method: "DELETE", path: Self.onePart(name))
        _ = try await send(req, .writes)
    }

    /// `GET /{name}/_mapping` — a real, authoritative field/type catalog
    /// (unlike Mongo's sample-based inference), flattened to dot-path keys.
    func mapping(index: String) async throws -> [String: String] {
        let req = try request(method: "GET", path: "\(Self.onePart(index))/_mapping")
        let json = try await send(req, .reads)
        guard let indexEntry = json[index] as? [String: Any],
              let mappings = indexEntry["mappings"] as? [String: Any],
              let properties = mappings["properties"] as? [String: Any]
        else { return [:] }
        return ElasticsearchWire.flattenMapping(properties)
    }

 // MARK: Query

    /// `refresh=true` on every write below, same read-after-write reasoning
    /// as `QdrantHTTPClient.waitForResult`: ES's default 1s refresh interval
    /// means a query issued right after an unwaited write can miss it, and
 /// BerryDB always previews-then-applies expecting the change
    /// visible immediately afterward.
    private static let refreshTrue = [URLQueryItem(name: "refresh", value: "true")]

    /// Search hits from Elasticsearch. Marked `@unchecked Sendable` because the
    /// underlying JSON dictionary contains `Any` values that cross the actor boundary.
    struct ElasticsearchSearchResults: @unchecked Sendable, RandomAccessCollection {
        typealias Element = [String: Any]
        typealias Index = Int

        let hits: [[String: Any]]
        /// More documents match after these.
        let hasMore: Bool
        let missing: MissingResults?
        /// See `DataSourceStats.aggregations`.
        let aggregations: String?

        var startIndex: Int { hits.startIndex }
        var endIndex: Int { hits.endIndex }
        subscript(position: Int) -> [String: Any] { hits[position] }
    }

    /// The name of an index in the path of a request. A slash in it would make
    /// that another request: a search of `logs/_doc` is
    /// `POST /logs/_doc/_search`, which saves a document with the id `_search`
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-index),
    /// and a read is never asked about. So would the first word of another
    /// route: `POST /_index_template/_search` saves a template. No index has
    /// such a name
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-indices-create);
    /// `_all` stands for every index.
    private static func onePart(_ index: String) throws -> String {
        guard !index.contains("/") else { throw DataSourceError.refused(.indexHasSlash(index)) }
        let first = index.prefix { $0 != "," }
        guard !first.hasPrefix("_") || first == "_all", QueryRefusal.isOnePathPart(index) else {
            throw DataSourceError.refused(.noIndexName(index))
        }
        return index
    }

    /// `parts` holds the keys of the body other than `query`, `from` and
    /// `size`.
    func search(
        index: String, query: BerryDocument, from: Int, size: Int, parts: BerryDocument = .null
    ) async throws -> ElasticsearchSearchResults {
        let name = try Self.onePart(index)
        var body = parts.jsonObject as? [String: Any] ?? [:]
        body["query"] = ElasticsearchWire.queryDSLBody(query)
        body["from"] = from
        body["size"] = size
        let req = try request(method: "POST", path: "\(name)/_search", jsonBody: body)
        let reply = try await answer(to: req, .reads)
        let json = reply.json
        let hitsWrapper = json["hits"] as? [String: Any]
        let hits = (hitsWrapper?["hits"] as? [[String: Any]]) ?? []
        // `search_after` and `collapse` leave out documents that the count has.
        let isFull = !hits.isEmpty && hits.count >= size
        return ElasticsearchSearchResults(
            hits: hits,
            hasMore: isFull && ElasticsearchWire.matchesMore(than: from + hits.count, inSearchJSON: json) == true,
            missing: ElasticsearchWire.missingResults(fromSearchJSON: json),
            aggregations: json["aggregations"] == nil ? nil : ElasticsearchWire.text(of: "aggregations", in: reply.data)
        )
    }

    /// `POST /_query`, from Elasticsearch 8.11 on
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-esql-query).
    /// The server cancels the query when the connection closes, which is what
    /// ending the task does
    /// (https://github.com/elastic/elasticsearch/blob/v8.11.0/x-pack/plugin/esql/src/main/java/org/elasticsearch/xpack/esql/action/RestEsqlQueryAction.java).
    func rows(of query: String) async throws -> ElasticsearchRows {
        var req = try request(method: "POST", path: "_query", jsonBody: ["query": query])
        // It sends nothing before the query is done, and the usual minute
        // would end one that reads much. Stop ends it sooner.
        req.timeoutInterval = 600
        let onlyReads = ESQL.classify(query).effect == .read
        let reply: Answer
        do {
            reply = try await answer(to: req, onlyReads ? .reads : .writes)
        } catch DataSourceError.queryFailed(let message) where message.contains(Self.noHandler) {
            throw await missingESQL()
        }
        guard reply.json["columns"] is [Any] else {
            throw DataSourceError.queryFailed("Elasticsearch did not return columns")
        }
        return ElasticsearchRows(
            fromJSON: reply.json, warnings: reply.response.value(forHTTPHeaderField: "Warning"), limit: ESQL(query).limit
        )
    }

    /// Part of the answer for a path or a method the server does not have:
    /// "no handler found for uri [/_query] and method [POST]" or "Incorrect
    /// HTTP method for uri [/_query] and method [POST], allowed: …"
    /// (https://github.com/elastic/elasticsearch/blob/main/server/src/main/java/org/elasticsearch/rest/RestController.java).
    private static let noHandler = "for uri ["

    /// Why the server has no ES|QL. OpenSearch says what it is in the answer
    /// to `GET /`
    /// (https://github.com/opensearch-project/OpenSearch/blob/main/server/src/main/java/org/opensearch/action/main/MainResponse.java),
    /// which a user without the privilege for it cannot read.
    private func missingESQL() async -> DataSourceError {
        let root = try? await send(request(method: "GET", path: ""), .reads)
        let version = root?["version"] as? [String: Any]
        let number = version?["number"] as? String
        if version?["distribution"] as? String == "opensearch" { return .refused(.openSearchHasNoESQL(version: number)) }
        if let number, number.compare("8.11", options: .numeric) == .orderedAscending {
            return .refused(.tooOldForESQL(version: number))
        }
        return .refused(.esqlNotOffered)
    }

    /// One page per call, `pageToken` opaquely carrying `(pit_id,
    /// search_after)` forward — `nil` `pageToken` opens a fresh PIT.
    /// `_doc` order is the tiebreaker sort: cheapest to compute, and the
    /// standard choice for deep pagination when relevance ranking doesn't
    /// matter (Elastic's own deep-pagination guidance).
    ///
    /// From 9.2 on a search leaves vectors out of `_source` unless it is told
    /// not to
    /// (https://www.elastic.co/docs/reference/elasticsearch/mapping-reference/dense-vector).
    /// An earlier server refuses to be told with a 400, and the first page is
    /// then asked for again without that. After any other failure that would
    /// give documents that lack their vectors without a word.
    func scroll(
        index: String, query: BerryDocument, pageToken: String?, size: Int, withVectors: Bool = false
    ) async throws -> ElasticsearchScrollPage {
        let pitID: String
        var searchAfter: [Any]?
        var asksForVectors = withVectors
        if let pageToken, let decoded = Self.decodePageToken(pageToken) {
            pitID = decoded.pitID
            searchAfter = decoded.searchAfter
            asksForVectors = decoded.asksForVectors
        } else {
            pitID = try await openPIT(index: index)
        }

        var body: [String: Any] = [
            "query": ElasticsearchWire.queryDSLBody(query),
            "size": size,
            "sort": [["_doc": "asc"]],
            "pit": ["id": pitID, "keep_alive": Self.pitKeepAlive],
        ]
        if let searchAfter { body["search_after"] = searchAfter }
        if asksForVectors { body["_source"] = ["exclude_vectors": false] }
        let json: [String: Any]
        do {
            json = try await send(request(method: "POST", path: "_search", jsonBody: body), .reads)
        } catch DataSourceError.queryFailed(let message) where asksForVectors && pageToken == nil && message.hasPrefix("HTTP 400") {
            asksForVectors = false
            body["_source"] = nil
            json = try await send(request(method: "POST", path: "_search", jsonBody: body), .reads)
        } catch DataSourceError.queryFailed(let message) where pageToken != nil && message.hasPrefix("HTTP 404") {
            // The request names no index, so nothing but the point in time
            // can be missing
            // (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-open-point-in-time).
            throw DataSourceError.expiredPage
        }
        let hitsWrapper = json["hits"] as? [String: Any]
        let hits = (hitsWrapper?["hits"] as? [[String: Any]]) ?? []

        let missing = ElasticsearchWire.missingResults(fromSearchJSON: json)

        // The count is of the whole scroll, so it tells only on the first page
        // that nothing follows.
        let isWhole = pageToken == nil && ElasticsearchWire.matchesMore(than: hits.count, inSearchJSON: json) == false
        guard hits.count >= size, !isWhole, let lastSort = hits.last.flatMap(ElasticsearchWire.sortValues(fromHitJSON:)) else {
            await closePIT(pitID)
            return ElasticsearchScrollPage(hits: hits, nextPageToken: nil, missing: missing)
        }
        return ElasticsearchScrollPage(
            hits: hits, nextPageToken: Self.encodePageToken(pitID: pitID, searchAfter: lastSort, asksForVectors: asksForVectors),
            missing: missing
        )
    }

    /// How long the next page may be asked for. A person reads one before that.
    private static let pitKeepAlive = "5m"

    private func openPIT(index: String) async throws -> String {
        let name = try Self.onePart(index)
        let req = try request(method: "POST", path: "\(name)/_pit", query: [URLQueryItem(name: "keep_alive", value: Self.pitKeepAlive)])
        let json = try await send(req, .reads)
        guard let id = json["id"] as? String else {
            throw DataSourceError.queryFailed("Elasticsearch did not return a point-in-time id")
        }
        return id
    }

    private func closePIT(_ id: String) async {
        guard let req = try? request(method: "DELETE", path: "_pit", jsonBody: ["id": id]) else { return }
        _ = try? await send(req, .reads)
    }

    private static func encodePageToken(pitID: String, searchAfter: [Any], asksForVectors: Bool) -> String {
        let payload: [String: Any] = ["pit_id": pitID, "search_after": searchAfter, "vectors": asksForVectors]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return "" }
        return data.base64EncodedString()
    }

    private static func decodePageToken(_ token: String) -> (pitID: String, searchAfter: [Any], asksForVectors: Bool)? {
        guard let data = Data(base64Encoded: token),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pitID = json["pit_id"] as? String,
              let searchAfter = json["search_after"] as? [Any]
        else { return nil }
        return (pitID, searchAfter, json["vectors"] as? Bool ?? false)
    }

    /// Reads documents of one index past the search index, which a write
    /// reaches only with the next refresh. Nil stands for one that is not
    /// there. The ids are in the body, so that one with a slash is no other
    /// path
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-mget).
    ///
    /// From 9.2 on the answer leaves vectors out of `_source` unless it is
    /// told not to
    /// (https://www.elastic.co/docs/reference/elasticsearch/mapping-reference/dense-vector).
    /// That takes a parameter here: `_source` in the body of this request has
    /// room only for `includes` and `excludes`
    /// (https://github.com/elastic/elasticsearch/blob/v9.2.0/server/src/main/java/org/elasticsearch/action/get/MultiGetRequest.java).
    /// An earlier server leaves none out and refuses the parameter by its
    /// name, so it is asked again without it. Any other failure stays one:
    /// documents that lack their vectors look like any other.
    ///
    /// `name` is what the documents are shown under, such as an alias of
    /// `index`.
    func documents(
        index: String, shownAs name: String, ids: [ElasticsearchDocumentID], withVectors: Bool
    ) async throws -> [BerryDocument?] {
        let parts = ids.map { id -> [String: Any] in
            var part: [String: Any] = ["_id": id.id]
            if let routing = id.routing { part["routing"] = routing }
            return part
        }
        let option = "_source_exclude_vectors"
        let query = withVectors ? [URLQueryItem(name: option, value: "false")] : []
        let path = try Self.onePart(index) + "/_mget"
        let json: [String: Any]
        do {
            json = try await send(request(method: "POST", path: path, query: query, jsonBody: ["docs": parts]), .reads)
        } catch DataSourceError.queryFailed(let message)
            where withVectors && message.hasPrefix("HTTP 400") && message.contains(option) {
            json = try await send(request(method: "POST", path: path, jsonBody: ["docs": parts]), .reads)
        }
        let answers = (json["docs"] as? [[String: Any]]) ?? []
        guard answers.count == ids.count else {
            throw DataSourceError.queryFailed("Elasticsearch did not answer for each document")
        }
        return try answers.map { answer in
            if let error = answer["error"] as? [String: Any] {
                throw DataSourceError.queryFailed(error["reason"] as? String ?? "Elasticsearch could not read the document")
            }
            return answer["found"] as? Bool == true ? ElasticsearchWire.document(fromGetJSON: answer, of: name) : nil
        }
    }

    private static func query(of id: ElasticsearchDocumentID) -> [URLQueryItem] {
        id.parameters.map { URLQueryItem(name: $0.name, value: $0.value) }
    }

 // MARK: Write

    /// `id` nil lets Elasticsearch auto-generate one; the response's `_id`
    /// becomes the caller's `insertedID`. Sent again, that insert would add a
    /// second document, while one under a given id replaces itself
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-index).
    ///
    /// Nil when `id` asks for a new document and the index already has one
    /// with this `_id`.
    func indexDocument(index: String, id: ElasticsearchDocumentID?, source: [String: Any]) async throws -> String? {
        let name = try Self.onePart(id?.index ?? index)
        let query = Self.refreshTrue + (id.map { Self.query(of: $0) } ?? [])
        let req = try request(
            method: id == nil ? "POST" : "PUT", path: "\(name)/_doc", documentID: id?.id, query: query, jsonBody: source
        )
        let json: [String: Any]
        do {
            json = try await send(req, id == nil ? .writes : .writesTheSame)
        } catch DataSourceError.queryFailed(let message) where id?.condition == .isNew && message.hasPrefix("HTTP 409") {
            return nil
        }
        guard let insertedID = json["_id"] as? String else {
            throw DataSourceError.queryFailed("Elasticsearch did not return an _id for the indexed document")
        }
        return insertedID
    }

    /// `POST /{index}/_update/{id}` with the body of
    /// `DocumentEdit.elasticsearchBody`, which leaves every field that is not
    /// in the patch as it is. The same patch a second time changes nothing
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-update).
    ///
    /// False when `id` asks for a version that the document no longer has, or
    /// the document is gone. After a lost connection the request is sent once
    /// more; another version is then an unknown outcome, since the first
    /// request can have made it.
    func updateDocument(index: String, id: ElasticsearchDocumentID, body: [String: Any]) async throws -> Bool {
        let name = try Self.onePart(id.index ?? index)
        let req = try request(
            method: "POST", path: "\(name)/_update", documentID: id.id,
            query: Self.refreshTrue + Self.query(of: id), jsonBody: body
        )
        do {
            _ = try await send(req, .writesTheSame)
            return true
        } catch DataSourceError.queryFailed(let message) where id.condition != .none && Self.isUnmet(message) {
            return false
        }
    }

    /// Whether the server refused a write since the document is not in the
    /// state that the write asked for: 409 for another version, 404 for none.
    private static func isUnmet(_ message: String) -> Bool {
        message.hasPrefix("HTTP 409") || message.hasPrefix("HTTP 404")
    }

    /// False as for `updateDocument`
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-delete).
    func deleteDocument(index: String, id: ElasticsearchDocumentID) async throws -> Bool {
        let name = try Self.onePart(id.index ?? index)
        let req = try request(
            method: "DELETE", path: "\(name)/_doc", documentID: id.id, query: Self.refreshTrue + Self.query(of: id)
        )
        do {
            _ = try await send(req, .writesOnce)
            return true
        } catch DataSourceError.queryFailed(let message) where id.condition != .none && Self.isUnmet(message) {
            return false
        }
    }

    /// `POST /{index}/_delete_by_query` — an empty/`match_all` query is the
    /// whole-index delete, with no id and no filter. Not sent
    /// again: it would also delete what was added since the first request.
    func deleteByQuery(index: String, query: BerryDocument) async throws -> Int {
        let body: [String: Any] = ["query": ElasticsearchWire.queryDSLBody(query)]
        let req = try request(
            method: "POST", path: "\(Self.onePart(index))/_delete_by_query", query: Self.refreshTrue, jsonBody: body
        )
        let json = try await send(req, .writes)
        return (json["deleted"] as? NSNumber)?.intValue ?? 0
    }

    func ping() async -> Bool {
        guard let req = try? request(method: "GET", path: "_cluster/health") else { return false }
        return (try? await send(req, .reads)) != nil
    }

    /// https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-info
    func serverVersion() async throws -> String? {
        let version = try await send(request(method: "GET", path: ""), .reads)["version"] as? [String: Any]
        return version?["number"] as? String
    }
}
