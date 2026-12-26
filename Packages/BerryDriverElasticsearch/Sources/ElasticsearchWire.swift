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
    ///
    /// `name` is what the documents were asked for by. The `_index` is told
    /// where it is another one, as behind an alias.
    static func document(fromHitJSON json: [String: Any], of name: String? = nil) -> BerryDocument {
        var fields: [(String, BerryDocument)] = []
        if let id = json["_id"] as? String {
            fields.append(("_id", .string(id)))
        }
        // Which shard holds the document, where it was not chosen by the id.
        if let routing = json["_routing"] as? String {
            fields.append(("_routing", .string(routing)))
        }
        if let name, let index = json["_index"] as? String, index != name {
            fields.append(("_index", .string(index)))
        }
        if let score = json["_score"] as? NSNumber {
            fields.append(("_score", .double(score.doubleValue)))
        }
        if let source = json["_source"] as? [String: Any] {
            fields.append(("_source", BerryDocument(jsonObject: source)))
        }
        return .object(fields)
    }

    /// A document that was read by its id, with the version that a write can
    /// ask for.
    static func document(fromGetJSON json: [String: Any], of name: String) -> BerryDocument {
        guard case .object(var fields) = document(fromHitJSON: json, of: name) else { return .null }
        for part in ["_seq_no", "_primary_term"] {
            if let number = json[part] as? NSNumber { fields.append((part, .int(number.int64Value))) }
        }
        return .object(fields)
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
