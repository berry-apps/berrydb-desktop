import BerryDataSourceKit
import Foundation

/// The Qdrant query DSL — a JSON document that is the canonical,
/// runnable form of a Qdrant query, the vector-store analogue of a Mongo shell
/// script. It is what the hybrid Form/JSON query tab edits, what history stores
/// verbatim, and what a saved query persists. Reads map to `DataSourceQuery`,
/// writes to `DataSourceChangeSet` (the driver already supports both).
///
/// ```jsonc
/// { "collection": "docs", "vector": [0.1, 0.2], "top": 10,
///   "filter": { "lang": "vi" }, "score_threshold": 0.7 }   // search
/// { "collection": "docs", "using": "title", "similar_to": 42,
///   "with_vector": true }                                    // search by the vector of a point
/// { "collection": "docs", "filter": { "lang": "vi" } }       // scroll (no vector)
/// { "op": "upsert", "collection": "docs",
///   "points": [ { "id": 1, "vector": [0.1, 0.2], "payload": { "lang": "vi" } } ] }
/// { "op": "delete", "collection": "docs", "ids": [1, 2, 3] }
/// ```
///
/// `vector` is a list of numbers, a list of such lists for a vector made of
/// several, or `{"indices": [1, 5], "values": [0.3, 0.8]}` for a sparse one.
/// A collection whose vectors have names needs one of them in `using`.
/// Points come without their vectors unless `with_vector` asks for them.
public enum QdrantQuery: Sendable, Equatable {
    case search(collection: String, vector: VectorQuery, filter: BerryDocument?, topK: Int, scoreThreshold: Double?)
    case scroll(collection: String, filter: BerryDocument?, withVectors: Bool = false)
    case upsert(collection: String, points: [BerryDocument])
    case delete(collection: String, ids: [BerryDocument])

    public var collection: String {
        switch self {
        case .search(let c, _, _, _, _), .scroll(let c, _, _), .upsert(let c, _), .delete(let c, _): return c
        }
    }

    public var isWrite: Bool {
        switch self {
        case .search, .scroll: return false
        case .upsert, .delete: return true
        }
    }

    /// The read query to stream into the result grid, or nil for a write op.
    public var readQuery: DataSourceQuery? {
        switch self {
        case let .search(c, vector, filter, topK, threshold):
            return .qdrantSearch(collection: c, vector: vector, filter: filter, topK: topK, scoreThreshold: threshold)
        case let .scroll(c, filter, withVectors):
            return .qdrantScroll(collection: c, filter: filter, pageToken: nil, withVectors: withVectors)
        case .upsert, .delete:
            return nil
        }
    }

    /// The write(s) to apply through the danger gate, or nil for a read op.
    /// Each point/id is one change so the confirm flow can preview them individually.
    public var changeSets: [DataSourceChangeSet]? {
        switch self {
        case let .upsert(c, points):
            return points.map { .insert(collection: c, document: $0) }
        case let .delete(c, ids):
            return ids.map { .delete(collection: c, id: $0) }
        case .search, .scroll:
            return nil
        }
    }
}

public enum QdrantQueryError: Error, Equatable, LocalizedError {
    case empty
    case notJSON
    case notObject
    case missingCollection
    case invalidOp(String)
    case searchNeedsVector
    /// `vector` is there and is none of the forms of one.
    case unreadableVector
    case unreadablePoint
    /// Both a vector and a point to compare with.
    case twoTargets
    case unreadableFilter
    /// `top` or `score_threshold`.
    case needsNumber(String)
    case upsertNeedsPoints
    case pointNeedsVector
    case deleteNeedsIDs

    public var errorDescription: String? {
        switch self {
        case .empty: return "Query is empty."
        case .notJSON: return "Query is not valid JSON."
        case .notObject: return "Query must be a JSON object."
        case .missingCollection: return "Query needs a \"collection\"."
        case .invalidOp(let op): return "Unknown op \"\(op)\" (expected search, scroll, upsert, or delete)."
        case .searchNeedsVector: return "A search needs a numeric \"vector\" array."
        case .unreadableVector:
            return L("The vector is not readable. Write it as [0.1, 0.2], as [[0.1, 0.2], [0.3, 0.4]], or as {\"indices\": [1, 5], \"values\": [0.3, 0.8]}. Nothing was sent.")
        case .unreadablePoint: return L("The id of a point is a whole number from 0 or a UUID. Nothing was sent.")
        case .twoTargets: return L("A search takes either \"vector\" or \"similar_to\". Nothing was sent.")
        case .unreadableFilter: return L("The filter has to be a JSON object. Nothing was sent.")
        case .needsNumber(let name): return L("\"\(name)\" has to be a number. Nothing was sent.")
        case .upsertNeedsPoints: return "upsert needs a non-empty \"points\" array."
        case .pointNeedsVector: return "Every upserted point needs a \"vector\"."
        case .deleteNeedsIDs: return "delete needs a non-empty \"ids\" array."
        }
    }
}

/// Parser/serializer for the Qdrant query DSL — the vector-store sibling of
/// `MongoShellParser`/`MongoShellResolver`.
public enum QdrantQueryScript {
    public static func parse(_ text: String) throws -> QdrantQuery {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw QdrantQueryError.empty }
        guard let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else { throw QdrantQueryError.notJSON }
        guard let dict = parsed as? [String: Any] else { throw QdrantQueryError.notObject }
        guard let collection = dict["collection"] as? String, !collection.isEmpty else { throw QdrantQueryError.missingCollection }

        let filter = filterDocument(dict["filter"])
        let op = (dict["op"] as? String)?.lowercased()

        switch op {
        case "upsert":
            guard let rawPoints = dict["points"] as? [Any], !rawPoints.isEmpty else { throw QdrantQueryError.upsertNeedsPoints }
            var points: [BerryDocument] = []
            for raw in rawPoints {
                guard let object = raw as? [String: Any] else { throw QdrantQueryError.upsertNeedsPoints }
                guard object["vector"] != nil else { throw QdrantQueryError.pointNeedsVector }
                guard let point = PointID.point(fromJSONObject: object) else { throw QdrantQueryError.unreadablePoint }
                points.append(point)
            }
            return .upsert(collection: collection, points: points)

        case "delete":
            guard let rawIDs = dict["ids"] as? [Any], !rawIDs.isEmpty else { throw QdrantQueryError.deleteNeedsIDs }
            let ids = try rawIDs.map { raw -> BerryDocument in
                guard let id = PointID(jsonObject: raw) else { throw QdrantQueryError.unreadablePoint }
                return id.document
            }
            return .delete(collection: collection, ids: ids)

        case "search", "scroll", nil:
            try checkFilter(dict["filter"])
            // Qdrant also takes the names of some of them.
            let withVectors = dict["with_vector"] as? Bool ?? (dict["with_vector"] is [Any])
            if op == "scroll" { return .scroll(collection: collection, filter: filter, withVectors: withVectors) }
            // Explicit "search", or no op with something to compare with → vector search.
            guard let target = try searchTarget(of: dict) else {
                if op == "search" { throw QdrantQueryError.searchNeedsVector }
                return .scroll(collection: collection, filter: filter, withVectors: withVectors)
            }
            let using = dict["using"] as? String
            let vector = VectorQuery(target, using: using == "" ? nil : using, loadsVectors: withVectors)
            let top = try numberValue("top", in: dict) ?? 10
            guard let topK = Int(exactly: top) else { throw QdrantQueryError.needsNumber("top") }
            let threshold = try numberValue("score_threshold", in: dict)
            return .search(collection: collection, vector: vector, filter: filter, topK: topK, scoreThreshold: threshold)

        default:
            throw QdrantQueryError.invalidOp(op ?? "")
        }
    }

    /// Canonical JSON text for a query — used to seed the JSON editor from the
    /// form, and to persist history/saved queries.
    public static func json(for query: QdrantQuery) -> String {
        var dict: [String: Any] = [:]
        switch query {
        case let .search(collection, vector, filter, topK, threshold):
            dict["collection"] = collection
            if case .point(let id) = vector.target {
                dict["similar_to"] = id.jsonObject
            } else {
                dict["vector"] = jsonObject(for: vector.target)
            }
            if let using = vector.using { dict["using"] = using }
            if vector.loadsVectors { dict["with_vector"] = true }
            dict["top"] = topK
            if let filter { dict["filter"] = filter.jsonObject }
            if let threshold { dict["score_threshold"] = threshold }
        case let .scroll(collection, filter, withVectors):
            dict["collection"] = collection
            if withVectors { dict["with_vector"] = true }
            if let filter { dict["filter"] = filter.jsonObject }
        case let .upsert(collection, points):
            dict["op"] = "upsert"
            dict["collection"] = collection
            dict["points"] = points.map { PointID.jsonObject(ofPoint: $0) }
        case let .delete(collection, ids):
            dict["op"] = "delete"
            dict["collection"] = collection
            dict["ids"] = ids.map { PointID($0)?.jsonObject ?? $0.jsonObject }
        }
        return json(of: dict)
    }

    /// `dict` has the keys of a script.
    static func json(of dict: [String: Any]) -> String {
        // For an infinite number `data(withJSONObject:)` raises an exception,
        // which Swift cannot catch.
        guard JSONSerialization.isValidJSONObject(dict), let data = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func similar(to id: PointID, by field: VectorField, in collection: String) -> String {
        json(for: .search(
            collection: collection, vector: VectorQuery(.point(id), using: field.name), filter: nil, topK: 10, scoreThreshold: nil
        ))
    }

    // MARK: - Form-field helpers (Form ⇄ JSON sync)

    /// The value of a form field for a script; nil when the field is blank.
    /// Text that is no JSON stays text, which `parse` refuses by name: left
    /// out, it would change what the query finds.
    static func fieldValue(_ text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed])) ?? trimmed
    }

    /// A vector as JSON with the fewest digits that keep each number; blank
    /// for the vector of a point.
    static func text(of target: VectorQuery.Target) -> String {
        switch target {
        case .dense(let numbers):
            return text(of: numbers)
        case .multi(let rows):
            return "[" + rows.map { text(of: $0) }.joined(separator: ", ") + "]"
        case .sparse(let indices, let values):
            let list = indices.map(String.init).joined(separator: ", ")
            return "{\"indices\": [\(list)], \"values\": \(text(of: values))}"
        case .point:
            return ""
        }
    }

    static func text(of numbers: [Float]) -> String {
        "[" + numbers.map(\.description).joined(separator: ", ") + "]"
    }

    /// A document as compact JSON text, for seeding the form's filter field.
    public static func jsonText(for document: BerryDocument) -> String {
        compactJSON(document.jsonObject)
    }

    private static func compactJSON(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value) || value is [Any],
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    // MARK: - JSON value helpers

    /// Read as no filter, another value would return every point.
    private static func checkFilter(_ value: Any?) throws {
        guard let value, !(value is NSNull) else { return }
        guard value is [String: Any] else { throw QdrantQueryError.unreadableFilter }
    }

    private static func filterDocument(_ value: Any?) -> BerryDocument? {
        guard let object = value as? [String: Any], !object.isEmpty else { return nil }
        return BerryDocument(jsonObject: object)
    }

    /// What to compare the points with; nil when the script says neither.
    private static func searchTarget(of dict: [String: Any]) throws -> VectorQuery.Target? {
        let vector = try vectorTarget(dict["vector"])
        guard let point = dict["similar_to"], !(point is NSNull) else { return vector }
        guard vector == nil else { throw QdrantQueryError.twoTargets }
        guard let id = PointID(jsonObject: point) else { throw QdrantQueryError.unreadablePoint }
        return .point(id)
    }

    /// Nil for no vector and for an empty one.
    private static func vectorTarget(_ value: Any?) throws -> VectorQuery.Target? {
        guard let value, !(value is NSNull) else { return nil }
        if let sparse = value as? [String: Any] {
            guard let indices = sparse["indices"] as? [Any], let values = sparse["values"] as? [Any] else {
                throw QdrantQueryError.unreadableVector
            }
            return .sparse(indices: try indices.map(sparseIndex), values: try numbers(values))
        }
        guard let items = value as? [Any] else { throw QdrantQueryError.unreadableVector }
        if items.isEmpty { return nil }
        guard let rows = items as? [[Any]] else { return .dense(try numbers(items)) }
        return .multi(try rows.map(numbers))
    }

    private static func numbers(_ items: [Any]) throws -> [Float] {
        try items.map { item in
            guard let number = jsonNumber(item) else { throw QdrantQueryError.unreadableVector }
            guard number.floatValue.isFinite else { throw DataSourceError.refused(.numberTooLarge(type: "float32")) }
            return number.floatValue
        }
    }

    private static func sparseIndex(_ item: Any) throws -> UInt32 {
        guard let number = jsonNumber(item), let index = number as? UInt32 else {
            throw QdrantQueryError.unreadableVector
        }
        return index
    }

    /// `true` is a number to `JSONSerialization` as well, of the type "c".
    private static func jsonNumber(_ item: Any) -> NSNumber? {
        guard let number = item as? NSNumber, String(cString: number.objCType) != "c" else { return nil }
        return number
    }

    private static func jsonObject(for target: VectorQuery.Target) -> Any {
        switch target {
        case .dense(let numbers): return numbers.map { Double($0) }
        case .multi(let rows): return rows.map { row in row.map { Double($0) } }
        case .sparse(let indices, let values):
            let sparse: [String: Any] = ["indices": indices, "values": values.map { Double($0) }]
            return sparse
        case .point(let id): return id.jsonObject
        }
    }

    /// Also from a number written as text, which Qdrant does not take.
    private static func numberValue(_ name: String, in dict: [String: Any]) throws -> Double? {
        guard let value = dict[name], !(value is NSNull) else { return nil }
        if let number = jsonNumber(value) { return number.doubleValue }
        if let text = value as? String, let number = Double(text), number.isFinite { return number }
        throw QdrantQueryError.needsNumber(name)
    }
}
