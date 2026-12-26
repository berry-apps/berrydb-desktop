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

    // MARK: Definitions

    /// What the server sets itself, and refuses in a request
    /// (https://www.elastic.co/docs/reference/elasticsearch/index-settings/).
    private static let ownSettings: Set<String> = [
        "uuid", "creation_date", "provided_name", "version", "history", "resize", "verified_before_close",
    ]

    /// Settings that would change or refuse the documents on their way back:
    /// a pipeline has already changed them once.
    private static let deferred = ["default_pipeline", "final_pipeline", "blocks"]

    static func definition(fromIndexJSON json: [String: Any]) -> BerryDocument {
        let settings = (json["settings"] as? [String: Any])?["index"] as? [String: Any] ?? [:]
        return BerryDocument(jsonObject: [
            "aliases": json["aliases"] ?? [String: Any](), "mappings": json["mappings"] ?? [String: Any](),
            "settings": settings.filter { !ownSettings.contains($0.key) },
        ])
    }

    /// One entry for each part that a server can refuse by itself: a
    /// setting, a field, an alias.
    static func settings(of definition: BerryDocument) -> RefusedSetting.Settings {
        func parts(_ name: String, of parent: BerryDocument?, prefix: String) -> RefusedSetting.Settings {
            (parent?[name] ?? .null).fields.map { (name: prefix + $0.0, value: $0.1) }
        }
        let index = parts("settings", of: definition, prefix: "index.").filter { setting in
            !deferred.contains { setting.name == "index." + $0 }
        }
        let mappings = parts("mappings", of: definition, prefix: "mappings.").filter { $0.name != "mappings.properties" }
        return index + mappings + parts("properties", of: definition["mappings"], prefix: "mappings.properties.")
            + parts("aliases", of: definition, prefix: "aliases.")
    }

    /// The body that creates an index with `settings`, the reverse of
    /// `settings(of:)`.
    static func createBody(_ settings: RefusedSetting.Settings) -> [String: Any] {
        func values(_ prefix: String) -> [String: Any] {
            let named = settings.filter { $0.name.hasPrefix(prefix) }
            return Dictionary(named.map { (String($0.name.dropFirst(prefix.count)), $0.value.jsonObject) }) { $1 }
        }
        let properties = "mappings.properties."
        var mappings = values("mappings.").filter { !("mappings." + $0.key).hasPrefix(properties) }
        mappings["properties"] = values(properties)
        return ["settings": ["index": values("index.")], "mappings": mappings, "aliases": values("aliases.")]
    }

    /// Fields that the mapping keeps out of `_source`, so that no search gives
    /// them back
    /// (https://www.elastic.co/docs/reference/elasticsearch/mapping-reference/mapping-source-field).
    static func fieldsNotKept(by definition: BerryDocument) -> [RefusedSetting] {
        func names(_ list: String) -> [String] {
            switch definition["mappings"]?["_source"]?[list] {
            case .array(let names)?: names.compactMap { if case .string(let name) = $0 { name } else { nil } }
            case .string(let name)?: [name]
            default: []
            }
        }
        let kept = names("includes"), leftOut = names("excludes")
        var gaps: [RefusedSetting] = []
        if !kept.isEmpty { gaps.append(.fieldsNotKept(kept, areTheOnlyOnesKept: true)) }
        if !leftOut.isEmpty { gaps.append(.fieldsNotKept(leftOut, areTheOnlyOnesKept: false)) }
        return gaps
    }

    static func lateSettings(of definition: BerryDocument) -> RefusedSetting.Settings {
        deferred.compactMap { name in
            guard var value = definition["settings"]?[name] else { return nil }
            if name == "blocks" {
                // Set by the server when a disk was full.
                value = .object(value.fields.filter { $0.0 != "read_only_allow_delete" })
                guard !value.fields.isEmpty else { return nil }
            }
            return (name, value)
        }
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
