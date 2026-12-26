import BerryDataSourceKit
import Foundation

/// Pure JSON <-> `BerryDocument` conversions for the Elasticsearch REST wire
/// format — no networking, so these are
/// unit-testable without a stubbed `URLSession`, same split as `QdrantWire`.
enum ElasticsearchWire {
    /// One search hit (`_id`/`_score`/`_index`/`_source`) folded into the flat
    /// `BerryDocument.object` shape the driver streams to callers — `_source`
    /// fields nest under a `"_source"` key rather than being merged at the top
    /// level, same reasoning as Qdrant's payload nesting under `"payload"`
    /// (avoids a silent field-name collision between `_id`/`_score` and a
    /// document field that happens to be named the same).
    static func document(fromHitJSON json: [String: Any]) -> BerryDocument {
        var fields: [(String, BerryDocument)] = []
        if let id = json["_id"] as? String {
            fields.append(("_id", .string(id)))
        }
        if let score = json["_score"] as? NSNumber {
            fields.append(("_score", .double(score.doubleValue)))
        }
        if let source = json["_source"] as? [String: Any] {
            fields.append(("_source", BerryDocument(jsonObject: source)))
        }
        return .object(fields)
    }

    /// The parts of a hit that are there only because the search asked for
    /// them.
    private static let requestedParts = [
        "highlight", "fields", "sort", "inner_hits", "matched_queries", "_version", "_seq_no", "_primary_term", "_explanation",
    ]

    /// `document(fromHitJSON:)` and what else the body of the search asked
    /// for. A scroll sorts by itself, so its sort values say nothing.
    static func searchDocument(fromHitJSON json: [String: Any]) -> BerryDocument {
        guard case .object(var fields) = document(fromHitJSON: json) else { return .null }
        for name in requestedParts {
            guard let value = json[name] else { continue }
            fields.append((name, BerryDocument(jsonObject: value)))
        }
        return .object(fields)
    }

    /// The value of `key` in the outermost object of `json`, character by
    /// character as the server wrote it. Nil when it has no such key.
    static func text(of key: String, in json: Data) -> String? {
        let bytes = [UInt8](json)
        let name = Array("\"\(key)\"".utf8)
        let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), colon = UInt8(ascii: ":")
        var depth = 0
        var isInText = false
        var start: Int?
        /// The last byte outside of a text that is not white space.
        var previous: UInt8 = 0
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if isInText {
                if byte == UInt8(ascii: "\\") { index += 1 }
                if byte == quote { isInText = false }
                index += 1
                continue
            }
            switch byte {
            case quote:
                // After a colon it is a value and not a key.
                if start == nil, depth == 1, previous != colon, bytes[index...].starts(with: name) {
                    start = index + name.count
                }
                isInText = true
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                depth += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"), comma:
                if byte != comma { depth -= 1 }
                let isEnd = depth == (byte == comma ? 1 : 0)
                if let start, isEnd {
                    let value = bytes[start..<index].drop { $0 == colon || $0 <= UInt8(ascii: " ") }
                    return String(decoding: value, as: UTF8.self)
                }
            default:
                break
            }
            if byte > UInt8(ascii: " ") { previous = byte }
            index += 1
        }
        return nil
    }

    /// The `sort` array on a hit — the tiebreaker values `search_after` needs
 /// to resume from this hit on the next page.
    static func sortValues(fromHitJSON json: [String: Any]) -> [Any]? {
        json["sort"] as? [Any]
    }

    /// Why a search answered 200 without all of its documents, which is the
    /// default when a shard fails or the time is up
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-search,
    /// `allow_partial_search_results`).
    static func missingResults(fromSearchJSON json: [String: Any]) -> MissingResults? {
        let shards = json["_shards"] as? [String: Any]
        if let failed = (shards?["failed"] as? NSNumber)?.intValue, failed > 0 {
            let failure = (shards?["failures"] as? [[String: Any]])?.first?["reason"] as? [String: Any]
            return .shards(
                failed: failed, total: (shards?["total"] as? NSNumber)?.intValue ?? failed,
                reason: (failure?["reason"] ?? failure?["type"]) as? String
            )
        }
        return json["timed_out"] as? Bool == true ? .timedOut : nil
    }

    /// Whether more documents match a search than its first `count`. By
    /// default the server counts to 10,000 and says when it stopped there
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-search,
    /// `track_total_hits`). Nil for an answer without a count.
    static func matchesMore(than count: Int, inSearchJSON json: [String: Any]) -> Bool? {
        guard let total = (json["hits"] as? [String: Any])?["total"] as? [String: Any],
              let value = (total["value"] as? NSNumber)?.intValue
        else { return nil }
        return value > count || total["relation"] as? String == "gte"
    }

    /// `query.jsonObject` as an ES Query DSL body — `.null`/empty means "match
    /// everything", same empty-means-match-all convention as `.mongoFind`'s
    /// filter (unlike Qdrant's `filter: BerryDocument?`, this case's `query`
    /// is non-optional).
    static func queryDSLBody(_ query: BerryDocument) -> [String: Any] {
        if case .object(let fields) = query, fields.isEmpty { return ["match_all": [String: Any]()] }
        if case .null = query { return ["match_all": [String: Any]()] }
        return (query.jsonObject as? [String: Any]) ?? ["match_all": [String: Any]()]
    }

    /// The fields of a `_field_caps` answer by name, without what the server
    /// keeps for itself (`_id`, `_seq_no`) and without the objects that only
    /// hold other fields. A nested field stays: a query names it as a path.
    static func fields(fromCapabilities json: [String: Any]) -> [SearchField] {
        var fields: [SearchField] = []
        for (name, raw) in json["fields"] as? [String: [String: Any]] ?? [:] {
            let types = raw.filter { type, details in
                let isMetadata = (details as? [String: Any])?["metadata_field"] as? Bool ?? false
                return type != "object" && !isMetadata
            }
            guard !types.isEmpty else { continue }
            fields.append(SearchField(name: name, type: types.keys.sorted().joined(separator: ", ")))
        }
        return fields.sorted { $0.name < $1.name }
    }

    /// Short label for the field-type schema shown alongside the real ES
 /// `_mapping` — mirrors `QdrantWire.typeLabel`'s
    /// intent but reports the ES-declared type name, not an inferred shape.
    static func flattenMapping(_ properties: [String: Any], prefix: String = "") -> [String: String] {
        var result: [String: String] = [:]
        for (name, raw) in properties {
            guard let field = raw as? [String: Any] else { continue }
            let path = prefix.isEmpty ? name : "\(prefix).\(name)"
            if let nested = field["properties"] as? [String: Any] {
                result.merge(flattenMapping(nested, prefix: path)) { _, new in new }
            } else if let type = field["type"] as? String {
                result[path] = type
            } else {
                // `properties`-less object field with no explicit `type` —
                // ES's implicit "object" default.
                result[path] = "object"
            }
        }
        return result
    }
}
