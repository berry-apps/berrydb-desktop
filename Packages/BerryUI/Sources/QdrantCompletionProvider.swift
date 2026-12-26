import BerryCore
import BerryDataSourceKit
import Foundation

/// Suggestions for the Qdrant JSON query editor — the vector
/// sibling of `MongoShellCompletionProvider`. Token-position heuristics on the
/// text before the cursor: top-level keys of the DSL, `op` values, and
/// collection names right after `"collection":`, and those of its vectors
/// right after `"using":`.
enum QdrantCompletionProvider {
    private static let keys: [(String, String)] = [
        ("collection", "the target collection"),
        ("vector", "query vector [Float] — omit to scroll/browse"),
        ("using", "name of the vector to search by"),
        ("similar_to", "id of the point to find similar ones of"),
        ("with_vector", "true loads the vectors of the points"),
        ("top", "max results (search)"),
        ("filter", "payload filter object"),
        ("score_threshold", "min similarity score (search)"),
        ("op", "search | scroll | upsert | delete"),
        ("points", "points to upsert"),
        ("ids", "point ids to delete"),
    ]

    static func suggestions(
        text: String, utf16Cursor: Int, collections: [String], vectors: [VectorField] = []
    ) -> [CompletionItem] {
        let ns = text as NSString
        let cursor = min(max(utf16Cursor, 0), ns.length)
        let prefix = ns.substring(to: cursor)

        // Value of "op": suggest the four ops.
        if prefix.range(of: "\"op\"\\s*:\\s*\"?$", options: .regularExpression) != nil {
            return ["search", "scroll", "upsert", "delete"].map {
                CompletionItem(display: $0, insert: $0, icon: "bolt", detail: L("operation"))
            }
        }

        // Value of "collection": suggest collection names.
        if prefix.range(of: "\"collection\"\\s*:\\s*\"?$", options: .regularExpression) != nil {
            return collections.sorted().map {
                CompletionItem(display: $0, insert: $0, icon: "point.3.filled.connected.trianglepath.dotted", detail: L("collection"))
            }
        }

        if prefix.range(of: "\"using\"\\s*:\\s*\"?$", options: .regularExpression) != nil {
            return vectors.compactMap { field in
                guard let name = field.name else { return nil }
                return CompletionItem(display: name, insert: name, icon: "arrow.up.right", detail: field.summary)
            }
        }

        // Key position: right after `{` or `,` (with optional whitespace and an
        // optional opening quote) → suggest DSL keys.
        if prefix.range(of: "[{,]\\s*\"?$", options: .regularExpression) != nil {
            return keys.map {
                CompletionItem(display: $0.0, insert: $0.0, icon: "key", detail: $0.1)
            }
        }

        return []
    }
}
