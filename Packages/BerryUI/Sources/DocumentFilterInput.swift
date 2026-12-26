import BerryDataSourceKit
import Foundation

/// The names a filter can use, read from documents.
enum DocumentFieldNames {
    /// More documents seldom add a name, and all of this runs on the main
    /// thread.
    private static let documentLimit = 50
    private static let nameLimit = 200
    private static let depthLimit = 4

    /// Paths with dots, as every store writes them, in the order they are
    /// found.
    static func names(in documents: [BerryDocument], kind: DataSourceKind) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []
        for document in documents.prefix(documentLimit) {
            // The other stores keep the fields one level down, and a filter
            // does not name that level.
            let fields: BerryDocument? = switch kind {
            case .document: document
            case .search: document["_source"]
            case .vector: document["payload"]
            }
            if let fields { collect(fields, prefix: "", depth: 0, into: &names, &seen) }
        }
        return names
    }

    private static func collect(
        _ value: BerryDocument, prefix: String, depth: Int, into names: inout [String], _ seen: inout Set<String>
    ) {
        guard depth < depthLimit, names.count < nameLimit else { return }
        switch value {
        case .object(let fields):
            for (name, inner) in fields.prefix(nameLimit) where DocumentFilter.isPathName(name) {
                let path = prefix + name
                if seen.insert(path).inserted { names.append(path) }
                collect(inner, prefix: path + ".", depth: depth + 1, into: &names, &seen)
            }
        // A path goes through a list to the fields of its documents.
        case .array(let items):
            for item in items.prefix(3) { collect(item, prefix: prefix, depth: depth + 1, into: &names, &seen) }
        default: break
        }
    }
}

/// A field name offered while a filter is typed.
struct FilterSuggestion: Identifiable, Equatable {
    let name: String
    /// The whole text once the name is taken over.
    let text: String
    var id: String { name }

    private static let limit = 12
    /// Behind `{` or `,`, where a name starts, or as the value of `key` or
    /// `field`, where Qdrant and Elasticsearch name one. The groups are the
    /// quote and what is typed of the name.
    private static let start = try! NSRegularExpression(
        pattern: #"(?:[{,]\s*|"(?:key|field)"\s*:\s*(?="))(["']?)([\p{L}\p{N}_.]*)$"#
    )

    /// Suggestions for the end of `filter`, where the text is being typed.
    static func suggestions(for filter: String, names: [String]) -> [FilterSuggestion] {
        let range = NSRange(filter.startIndex..., in: filter)
        guard let match = start.firstMatch(in: filter, range: range),
              let quoteRange = Range(match.range(at: 1), in: filter), let typedRange = Range(match.range(at: 2), in: filter)
        else { return [] }
        let head = String(filter[..<quoteRange.lowerBound])
        guard !endsInList(head) else { return [] }
        let typed = String(filter[typedRange])
        let quote = quoteRange.isEmpty ? "\"" : String(filter[quoteRange])
        let isValue = head.last(where: { !$0.isWhitespace }) == ":"
        let end = isValue ? quote : quote + ": "
        var found: [FilterSuggestion] = []
        for name in names where found.count < limit && name != typed {
            guard typed.isEmpty || name.range(of: typed, options: .caseInsensitive) != nil else { continue }
            found.append(FilterSuggestion(name: name, text: head + quote + name + end))
        }
        return found
    }

    /// Whether the end of `text` is inside of `[…]`, which holds values.
    private static func endsInList(_ text: String) -> Bool {
        var open: [Character] = []
        for character in text {
            if character == "{" || character == "[" { open.append(character) }
            if character == "}" || character == "]" { _ = open.popLast() }
        }
        return open.last == "["
    }
}
