import BerryDataSourceKit
import Foundation

/// The Elasticsearch query DSL script format — a
/// JSON document that is the canonical, runnable form of an Elasticsearch
/// query/command, the search-engine sibling of `QdrantQuery`. It is what the
/// JSON query tab edits, what history stores verbatim, and what a saved
/// query persists. Reads map to `DataSourceQuery`, writes to
/// `DataSourceChangeSet` (the driver already supports both).
///
/// ```jsonc
/// { "index": "logs", "query": { "match": { "level": "error" } }, "from": 0, "size": 50 }  // search
/// { "index": "logs", "size": 0, "aggs": { "levels": { "terms": { "field": "level" } } } }     // the same with other parts of the search body
/// { "op": "scroll", "index": "logs", "query": { "match_all": {} } }                          // scroll (paginated browse)
/// { "op": "index", "index": "logs", "document": { "level": "info" } }                        // insert
/// { "op": "update", "index": "logs", "id": "abc", "doc": { "level": "warn" } }                // update
/// { "op": "delete", "index": "logs", "id": "abc" }                                            // delete by id
/// { "op": "delete_by_query", "index": "logs", "query": { "term": { "level": "debug" } } }     // deleteByFilter
/// ```
public enum ElasticsearchQuery: Sendable, Equatable {
    /// `size` is nil when the script names none. `parts` holds the other keys
    /// of the search body (`ElasticsearchQueryScript.searchParts`) by name,
    /// `.null` when there are none.
    case search(index: String, query: BerryDocument, from: Int, size: Int?, parts: BerryDocument = .null)
    case scroll(index: String, query: BerryDocument)
    case index(index: String, document: BerryDocument)
    case update(index: String, id: String, doc: BerryDocument)
    case delete(index: String, id: String)
    case deleteByQuery(index: String, query: BerryDocument)

    public var index: String {
        switch self {
        case .search(let i, _, _, _, _), .scroll(let i, _), .index(let i, _),
             .update(let i, _, _), .delete(let i, _), .deleteByQuery(let i, _):
            return i
        }
    }

    public var isWrite: Bool {
        switch self {
        case .search, .scroll: return false
        case .index, .update, .delete, .deleteByQuery: return true
        }
    }

    /// The read query to stream into the result grid, or nil for a write op.
    public var readQuery: DataSourceQuery? {
        switch self {
        case let .search(index, query, from, size, parts):
            return .esSearch(index: index, query: query, from: from, size: size, parts: parts)
        case let .scroll(index, query):
            return .esScroll(index: index, query: query, pageToken: nil)
        case .index, .update, .delete, .deleteByQuery:
            return nil
        }
    }

    /// The write to apply through the danger gate, or nil for a read op.
    public var changeSets: [DataSourceChangeSet]? {
        switch self {
        case let .index(index, document):
            return [.insert(collection: index, document: document)]
        case let .update(index, id, doc):
            return [.update(collection: index, id: .string(id), patch: doc)]
        case let .delete(index, id):
            return [.delete(collection: index, id: .string(id))]
        case let .deleteByQuery(index, query):
            return [.deleteByFilter(collection: index, filter: query, multi: true)]
        case .search, .scroll:
            return nil
        }
    }
}

public enum ElasticsearchQueryError: Error, Equatable, LocalizedError {
    case empty
    case notJSON
    case notObject
    case missingIndex
    case invalidOp(String)
    case indexNeedsDocument
    case updateNeedsIDAndDoc
    case deleteNeedsID
    case queryNotObject
    /// Keys of a search or a scroll that would be left out without a word.
    case unsupportedParts([String], isScroll: Bool)
    /// `"sort": {"a": "asc", "b": "desc"}`: which of the two comes first is
    /// lost when the object is read.
    case sortNeedsList
    /// `from` or `size`.
    case needsWholeNumber(String)

    public var errorDescription: String? {
        switch self {
        case .empty: return "Query is empty."
        case .notJSON: return "Query is not valid JSON."
        case .notObject: return "Query must be a JSON object."
        case .missingIndex: return "Query needs an \"index\"."
        case .invalidOp(let op): return "Unknown op \"\(op)\" (expected search, scroll, index, update, delete, or delete_by_query)."
        case .indexNeedsDocument: return "index needs a \"document\" object."
        case .updateNeedsIDAndDoc: return "update needs an \"id\" and a \"doc\" object."
        case .deleteNeedsID: return "delete needs an \"id\"."
        case .queryNotObject: return L("\"query\" has to be a JSON object. Nothing was sent.")
        case .unsupportedParts(let names, let isScroll):
            let list = names.map { "\"\($0)\"" }.joined(separator: ", ")
            return isScroll
                ? L("A scroll reads the documents in the order they are stored and does not take \(list). Remove \"op\": \"scroll\" to search with it. Nothing was sent.")
                : L("BerryDB does not support this part of a search: \(list). Remove it to run the search. Nothing was sent.")
        case .sortNeedsList:
            return L("Write \"sort\" as a list, such as [{\"a\": \"asc\"}, {\"b\": \"desc\"}], so that the order of its fields is kept. Nothing was sent.")
        case .needsWholeNumber(let name): return L("\"\(name)\" has to be a whole number. Nothing was sent.")
        }
    }
}

/// Parser/serializer for the Elasticsearch query script format — the
/// search-engine sibling of `QdrantQueryScript`.
public enum ElasticsearchQueryScript {
    /// What a search body can hold besides `query`, `from` and `size`, sent
    /// as it is written
    /// (https://www.elastic.co/docs/api/doc/elasticsearch/operation/operation-search).
    /// Of the other parts, `knn`, `retriever` and `rank` search by vector,
    /// `pit` and `slice` need a search that stays open, and `suggest` and
    /// `profile` answer in places the tab does not show.
    static let searchParts: Set<String> = [
        "sort", "aggs", "aggregations", "highlight", "_source", "fields", "docvalue_fields", "stored_fields",
        "script_fields", "runtime_mappings", "post_filter", "min_score", "rescore", "indices_boost", "collapse",
        "search_after", "track_total_hits", "track_scores", "terminate_after", "timeout", "version",
        "seq_no_primary_term", "explain",
    ]

    /// A scroll has always left out `from` and `size`, so a saved one with
    /// them still runs.
    private static let ownKeys: Set<String> = ["op", "index", "query", "from", "size"]

    /// The parts of a search body in `dict`, by name. Throws for one that is
    /// not known or cannot be kept as it is written.
    private static func parts(of dict: [String: Any], isScroll: Bool) throws -> BerryDocument {
        let names = dict.keys.filter { !ownKeys.contains($0) }.sorted()
        let refused = names.filter { isScroll || !searchParts.contains($0) }
        guard refused.isEmpty else { throw ElasticsearchQueryError.unsupportedParts(refused, isScroll: isScroll) }
        if let sort = dict["sort"] as? [String: Any], sort.count > 1 { throw ElasticsearchQueryError.sortNeedsList }
        guard !names.isEmpty else { return .null }
        return .object(names.map { ($0, BerryDocument(jsonObject: dict[$0] ?? NSNull())) })
    }

    public static func parse(_ text: String) throws -> ElasticsearchQuery {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ElasticsearchQueryError.empty }
        guard let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else { throw ElasticsearchQueryError.notJSON }
        guard let dict = parsed as? [String: Any] else { throw ElasticsearchQueryError.notObject }
        guard let index = dict["index"] as? String, !index.isEmpty else { throw ElasticsearchQueryError.missingIndex }

        let query = try queryDocument(dict["query"])
        let op = (dict["op"] as? String)?.lowercased()

        switch op {
        case "index", "insert":
            guard let raw = dict["document"] as? [String: Any] else { throw ElasticsearchQueryError.indexNeedsDocument }
            return .index(index: index, document: BerryDocument(jsonObject: raw))

        case "update":
            guard let id = dict["id"] as? String, !id.isEmpty,
                  let raw = dict["doc"] as? [String: Any]
            else { throw ElasticsearchQueryError.updateNeedsIDAndDoc }
            return .update(index: index, id: id, doc: BerryDocument(jsonObject: raw))

        case "delete":
            guard let id = dict["id"] as? String, !id.isEmpty else { throw ElasticsearchQueryError.deleteNeedsID }
            return .delete(index: index, id: id)

        case "delete_by_query":
            return .deleteByQuery(index: index, query: query ?? .null)

        case "scroll":
            _ = try parts(of: dict, isScroll: true)
            return .scroll(index: index, query: query ?? .null)

        case "search", nil:
            let from = try wholeNumber("from", in: dict) ?? 0
            let size = try wholeNumber("size", in: dict)
            let others = try parts(of: dict, isScroll: false)
            return .search(index: index, query: query ?? .null, from: from, size: size, parts: others)

        default:
            throw ElasticsearchQueryError.invalidOp(op ?? "")
        }
    }

    /// Canonical JSON text for a query — used to persist history/saved queries.
    public static func json(for query: ElasticsearchQuery) -> String {
        var dict: [String: Any] = [:]
        switch query {
        case let .search(index, query, from, size, parts):
            dict = parts.jsonObject as? [String: Any] ?? [:]
            dict["index"] = index
            if query != .null { dict["query"] = query.jsonObject }
            dict["from"] = from
            if let size { dict["size"] = size }
        case let .scroll(index, query):
            dict["op"] = "scroll"
            dict["index"] = index
            if query != .null { dict["query"] = query.jsonObject }
        case let .index(index, document):
            dict["op"] = "index"
            dict["index"] = index
            dict["document"] = document.jsonObject
        case let .update(index, id, doc):
            dict["op"] = "update"
            dict["index"] = index
            dict["id"] = id
            dict["doc"] = doc.jsonObject
        case let .delete(index, id):
            dict["op"] = "delete"
            dict["index"] = index
            dict["id"] = id
        case let .deleteByQuery(index, query):
            dict["op"] = "delete_by_query"
            dict["index"] = index
            if query != .null { dict["query"] = query.jsonObject }
        }
        guard let data = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// Nil matches every document, so anything else that is no object is an
    /// error: a delete by query would otherwise empty the index.
    private static func queryDocument(_ value: Any?) throws -> BerryDocument? {
        guard let value, !(value is NSNull) else { return nil }
        guard let object = value as? [String: Any] else { throw ElasticsearchQueryError.queryNotObject }
        return object.isEmpty ? nil : BerryDocument(jsonObject: object)
    }

    /// Elasticsearch also takes the number as text.
    private static func wholeNumber(_ name: String, in dict: [String: Any]) throws -> Int? {
        guard let value = dict[name], !(value is NSNull) else { return nil }
        if let number = value as? NSNumber, let whole = Int(exactly: number.doubleValue) { return whole }
        if let text = value as? String, let whole = Int(text) { return whole }
        throw ElasticsearchQueryError.needsWholeNumber(name)
    }
}
