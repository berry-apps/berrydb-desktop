import BerryDataSourceKit
import Foundation

/// Pure JSON <-> `BerryDocument` conversions for the Qdrant REST wire format
/// no networking, so these are unit-testable
/// without a stubbed `URLSession`.
enum QdrantWire {
    /// A Qdrant point ID is either an unsigned integer or a UUID string.
    /// `.objectID`/`.string` both map to the string form; anything else falls
    /// back to its plain-JSON representation.
    static func pointID(from doc: BerryDocument) -> Any {
        switch doc {
        case .string(let s): return s
        case .objectID(let s): return s
        // The other half of the ids, which `berryDocument(fromPointID:)`
        // makes negative.
        case .int(let i) where i < 0: return UInt64(bitPattern: i)
        case .int(let i): return i
        default: return doc.jsonObject
        }
    }

    static func berryDocument(fromPointID id: Any) -> BerryDocument {
        switch id {
        case let s as String: return .string(s)
        case let n as Int64: return .int(n)
        case let n as Int: return .int(Int64(n))
        case let n as NSNumber: return .int(n.int64Value)
        default: return .null
        }
    }

    /// Accepts `.vector([Float])` directly, or a plain `.array` of numeric
    /// documents (e.g. built by hand rather than through `.vector`) — no
    /// information-losing coercion silently drops non-numeric elements instead
    /// of throwing, matching `BerryDocument`'s own no-loss philosophy is not
    /// possible here (a vector IS numbers), so a mismatch just yields nil.
    static func vectorArray(from doc: BerryDocument) -> [Double]? {
        switch doc {
        case .vector(let v): return v.map(Double.init)
        case .array(let items):
            var result: [Double] = []
            result.reserveCapacity(items.count)
            for item in items {
                switch item {
                case .double(let d) where d.isFinite: result.append(d)
                case .int(let i): result.append(Double(i))
                default: return nil
                }
            }
            return result
        default: return nil
        }
    }

    /// One Qdrant point (id + optional score + payload + vector) as seen in a
    /// `search`/`scroll` response, folded into the flat `BerryDocument.object`
    /// shape the driver streams to callers.
    static func document(fromPointJSON json: [String: Any]) -> BerryDocument {
        var fields: [(String, BerryDocument)] = []
        if let id = json["id"] {
            fields.append(("id", berryDocument(fromPointID: id)))
        }
        if let score = json["score"] as? NSNumber {
            fields.append(("score", .double(score.doubleValue)))
        }
        if let payload = json["payload"] as? [String: Any] {
            fields.append(("payload", BerryDocument(jsonObject: payload)))
        }
        if let vector = json["vector"], !(vector is NSNull) {
            fields.append(("vector", vectors(fromJSON: vector)))
        }
        return .object(fields)
    }

    /// The one vector of a point, or an object with its named ones
    /// (https://qdrant.tech/documentation/manage-data/vectors/). A name can be
    /// any text, also `indices`.
    private static func vectors(fromJSON json: Any) -> BerryDocument {
        guard let named = json as? [String: Any] else { return vector(fromJSON: json) }
        return .object(named.sorted { $0.key < $1.key }.map { name, value in (name, vector(fromJSON: value)) })
    }

    /// A list of numbers, a list of such lists, or for a sparse vector an
    /// object with `indices` and `values`. The indices stay integers, which a
    /// `Float` does not hold exactly.
    private static func vector(fromJSON json: Any) -> BerryDocument {
        if let sparse = json as? [String: Any] {
            return .object(sparse.sorted { $0.key < $1.key }.map { part, value in
                (part, part == "indices" ? BerryDocument(jsonObject: value) : vector(fromJSON: value))
            })
        }
        guard let items = json as? [Any] else { return BerryDocument(jsonObject: json) }
        let numbers = items.compactMap { ($0 as? NSNumber)?.floatValue }
        // A number that a `Float` makes an infinity of keeps its own value.
        let areFloats = numbers.count == items.count && numbers.allSatisfy(\.isFinite)
        return areFloats ? .vector(numbers) : .array(items.map(vector(fromJSON:)))
    }

    /// Any form of vector for a request; nil for what is none.
    static func vectorValue(from doc: BerryDocument) -> Any? {
        if let numbers = vectorArray(from: doc) { return numbers }
        switch doc {
        case .array(let rows): return rows.map { vectorArray(from: $0).map(neverSparse) ?? $0.jsonObject }
        case .object(let named): return Dictionary(named.map { ($0, vectorValue(from: $1) ?? $1.jsonObject) }) { $1 }
        default: return nil
        }
    }

    /// Qdrant reads two rows of a named vector as the indices and the values
    /// of a sparse one when the first has only whole numbers, and refuses
    /// `[[1,0],[0,1]]` (seen on 1.10 and 1.20). `JSONSerialization` writes 1.0
    /// as `1`, so such a row starts with the next `Double`, which is the same
    /// number as a `Float`. Needed for as long as a supported version of
    /// Qdrant refuses that request.
    private static func neverSparse(_ row: [Double]) -> [Double] {
        guard let first = row.first, row.allSatisfy({ $0 == $0.rounded() }) else { return row }
        return [first.nextUp] + row.dropFirst()
    }

    // MARK: Definitions

    /// The part of a collection's description that creates one like it, in
    /// the form of the request
    /// (https://api.qdrant.tech/api-reference/collections/create-collection),
    /// under `payload_schema` the indexes by field, and the aliases.
    static func definition(fromInfoJSON info: [String: Any], aliases: [String] = []) -> BerryDocument {
        let config = info["config"] as? [String: Any] ?? [:]
        var body = config["params"] as? [String: Any] ?? [:]
        for (name, value) in config where name != "params" {
            // The one that the request calls differently.
            body[name == "optimizer_config" ? "optimizers_config" : name] = value
        }
        let indexes = (info["payload_schema"] as? [String: Any] ?? [:]).compactMapValues { index -> Any? in
            let index = index as? [String: Any]
            let params = index?["params"]
            return params is [String: Any] ? params : index?["data_type"]
        }
        body = body.filter { !($0.value is NSNull) }
        body["payload_schema"] = indexes
        if !aliases.isEmpty { body["aliases"] = aliases }
        return BerryDocument(jsonObject: body)
    }

    /// Whether each point is written to a shard that it names
    /// (https://qdrant.tech/documentation/guides/distributed_deployment/#user-defined-sharding).
    static func hasShardKeys(_ definition: BerryDocument) -> Bool { definition["sharding_method"] == .string("custom") }

 /// Short label for the union-of-payload-fields schema inference
 /// describes shape, not a real type system.
    static func typeLabel(_ doc: BerryDocument) -> String {
        switch doc {
        case .null: return "null"
        case .bool: return "bool"
        case .int: return "int"
        case .double: return "double"
        case .string: return "string"
        case .binary: return "binary"
        case .objectID: return "objectID"
        case .date: return "date"
        case .vector: return "vector"
        case .array: return "array"
        case .object: return "object"
        case .bson: return "bson"
        }
    }
}
