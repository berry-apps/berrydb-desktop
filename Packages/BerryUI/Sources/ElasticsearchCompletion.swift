import BerryDataSourceKit
import Foundation

/// What the editor of a search connection suggests: the names of indexes and
/// fields, the commands of ES|QL and the keys of a search script.
@MainActor
enum ElasticsearchCompletion {
    /// More than anybody scrolls through. The popup lays out a row for each.
    static let limit = 200

    private struct Candidate {
        let name: String
        /// The name as it stands in the text, with quotes where it needs them.
        let written: String
        let icon: String
        let detail: String
    }

    /// The indexes `text` reads, whether or not it can run yet.
    static func indexNames(in text: String) -> [String] {
        if ESQL.isQuery(text) { return ESQL(text).indexNames }
        guard let found = text.range(of: #""index"\s*:\s*"[^"]+""#, options: .regularExpression) else { return [] }
        let value = text[found].split(separator: "\"").last ?? ""
        return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// `fields` gives the fields of all the indexes it is handed.
    static func items(
        in text: String, utf16Cursor: Int, indexes: [SearchName], fields: ([String]) -> [SearchField]
    ) -> [CompletionItem] {
        let whole = text as NSString
        let head = whole.substring(to: min(max(utf16Cursor, 0), whole.length))
        if ESQL.isQuery(text) {
            return itemsOfESQL(head, indexes: indexes, fields: { fields(indexNames(in: text)) })
        }
        return itemsOfScript(head, indexes: indexes, fields: { fields(indexNames(in: text)) })
    }

    // MARK: ES|QL

    private static let sources = ["FROM", "ROW", "SHOW INFO", "TS"]
    private static let commands = [
        "CHANGE_POINT", "DISSECT", "DROP", "ENRICH", "EVAL", "FORK", "GROK", "INLINE STATS", "KEEP", "LIMIT", "LOOKUP JOIN",
        "MV_EXPAND", "RENAME", "SAMPLE", "SORT", "STATS", "WHERE",
    ]
    private static let metadata = ["_id", "_index", "_score", "_source", "_version"]

    private static func itemsOfESQL(
        _ head: String, indexes: [SearchName], fields: () -> [SearchField]
    ) -> [CompletionItem] {
        let ends = CharacterSet(charactersIn: "\"`|,()[]{}=<>!+*/%;").union(.whitespacesAndNewlines)
        let start = head.rangeOfCharacter(from: ends, options: .backwards)?.upperBound ?? head.startIndex
        let typed = String(head[start...]), before = String(head[..<start])
        let query = ESQL(before)
        guard query.isClear else { return [] }
        guard let last = before.last(where: { !$0.isWhitespace }), last != ";" else {
            return ranked(sources.map { command($0) }, typed: typed)
        }
        guard let current = query.current else { return [] }
        if last == "|" || (last == "(" && current.name == "FORK") { return ranked(commands.map { command($0) }, typed: typed) }

        let words = current.words.map { $0.uppercased() }
        switch current.name {
        case "FROM", "TS":
            if words.contains("METADATA") {
                return ranked(metadata.map { Candidate(name: $0, written: $0, icon: "tag", detail: L("field")) }, typed: typed)
            }
            return ranked(indexes.map { candidate($0, written: ESQL.sourceName($0.name)) }, typed: typed)
        case "LOOKUP" where !words.contains("ON"):
            return ranked(indexes.map { candidate($0, written: ESQL.sourceName($0.name)) }, typed: typed)
        case "ROW", "SHOW", "META", "SET", "LIMIT", "SAMPLE":
            return []
        default:
            // ES|QL leaves out nested fields and what is in them
            // (https://www.elastic.co/docs/reference/query-languages/esql/limitations).
            let all = fields()
            let nested = all.filter { $0.type == "nested" }.map(\.name)
            let readable = all.filter { field in
                !nested.contains { field.name == $0 || field.name.hasPrefix($0 + ".") }
            }
            return ranked(readable.map { candidate($0, written: columnName($0.name)) }, typed: typed)
        }
    }

    private static func command(_ name: String) -> Candidate {
        Candidate(name: name, written: name, icon: "terminal", detail: L("command"))
    }

    /// Each part between the dots is in backquotes when it is not a plain
    /// name.
    private static func columnName(_ field: String) -> String {
        let parts = field.split(separator: ".", omittingEmptySubsequences: false).map { part -> String in
            isPlain(part) ? String(part) : "`" + part.replacingOccurrences(of: "`", with: "``") + "`"
        }
        return parts.joined(separator: ".")
    }

    /// Asked for each field on each character, so without an expression.
    private static func isPlain(_ part: Substring) -> Bool {
        let body = part.utf8.first == UInt8(ascii: "@") ? part.utf8.dropFirst() : part.utf8[...]
        guard let first = body.first, first < UInt8(ascii: "0") || first > UInt8(ascii: "9") else { return false }
        return body.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"): true
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"): true
            default: false
            }
        }
    }

    // MARK: The JSON of a search

    private static let keys = ["index", "op", "query", "from", "size"] + ElasticsearchQueryScript.searchParts.sorted()
    private static let operations = ["search", "scroll", "index", "update", "delete", "delete_by_query"]
    /// Parts of a search whose text names fields.
    private static let namesFields: Set<String> = [
        "field", "fields", "path", "default_field", "sort", "_source", "includes", "excludes", "docvalue_fields",
        "stored_fields",
    ]
    /// Objects whose keys are clauses, or names the user makes up.
    private static let namesNoFields: Set<String> = [
        "query", "bool", "must", "should", "filter", "must_not", "post_filter", "nested", "aggs", "aggregations", "highlight",
        "script", "script_fields", "exists",
    ]

    private static func itemsOfScript(
        _ head: String, indexes: [SearchName], fields: () -> [SearchField]
    ) -> [CompletionItem] {
        let place = JSONPlace(endOf: head)
        guard place.depth > 0 else { return [] }
        let typed: String
        if let text = place.typed {
            typed = text
        } else {
            typed = String(head[tokenStart(in: head)...])
            let before = head.dropLast(typed.count).last { !$0.isWhitespace }
            guard let before, "{[,:".contains(before) else { return [] }
        }
        let quote = place.typed == nil ? "\"" : ""
        func written(_ text: String) -> String { quote + text + quote }

        if place.isKey, place.depth == 1 {
            return ranked(keys.map {
                Candidate(name: $0, written: written($0), icon: "key", detail: L("part of the search"))
            }, typed: typed)
        }
        let name = place.name ?? ""
        switch name {
        case "index" where place.depth == 1:
            return ranked(indexes.map { candidate($0, written: written($0.name)) }, typed: typed)
        case "op" where place.depth == 1:
            return ranked(operations.map {
                Candidate(name: $0, written: written($0), icon: "bolt", detail: L("operation"))
            }, typed: typed)
        default:
            let isField = place.isKey ? !namesNoFields.contains(name) : namesFields.contains(name)
            return isField ? ranked(fields().map { candidate($0, written: written($0.name)) }, typed: typed) : []
        }
    }

    // MARK: Candidates

    private static func candidate(_ index: SearchName, written: String) -> Candidate {
        let detail = switch index.kind {
        case .index: L("index")
        case .alias: L("alias")
        case .dataStream: L("data stream")
        }
        return Candidate(name: index.name, written: written, icon: "tray.full", detail: detail)
    }

    private static func candidate(_ field: SearchField, written: String) -> Candidate {
        Candidate(name: field.name, written: written, icon: "tag", detail: field.type)
    }

    /// Where the letters and digits before the end start, which the popup
    /// replaces with the chosen item.
    private static func tokenStart(in text: String) -> String.Index {
        let whole = text as NSString
        var start = whole.length
        while start > 0, SQLEditorTextView.Coordinator.isWordChar(whole.character(at: start - 1)) { start -= 1 }
        return String.Index(utf16Offset: start, in: text)
    }

    /// The candidates that go on from `typed`, first those whose next letters
    /// were typed. Of a name with dots or hyphens only the rest is inserted:
    /// what stands before the last of them stays in the text.
    private static func ranked(_ candidates: [Candidate], typed: String) -> [CompletionItem] {
        let start = tokenStart(in: typed)
        let kept = typed[..<start], token = typed[start...].lowercased()
        var first: [CompletionItem] = []
        var others: [CompletionItem] = []
        for candidate in candidates where candidate.written.hasPrefix(kept) {
            let rest = String(candidate.written.dropFirst(kept.count))
            let compared = rest.lowercased()
            let item = CompletionItem(display: candidate.name, insert: rest, icon: candidate.icon, detail: candidate.detail)
            // Nothing is left to complete.
            if compared == token { continue }
            if compared.drop(while: { "\"`".contains($0) }).hasPrefix(token) {
                first.append(item)
            } else if compared.contains(token) {
                others.append(item)
            }
            if first.count == limit { break }
        }
        return Array((first + others).prefix(limit))
    }
}

/// Where an unfinished JSON text ends.
struct JSONPlace {
    private struct Container {
        let isObject: Bool
        let name: String?
    }

    private var containers: [Container] = []
    private var expectsKey = false
    private var key: String?
    /// The text of the string the end is in, nil outside of one.
    private(set) var typed: String?

    /// How many objects and lists the end is in.
    var depth: Int { containers.count }
    /// Whether the name of a value belongs there, not the value.
    var isKey: Bool { containers.last?.isObject == true && expectsKey }
    /// The name of the value there, or of the object a key is in. A list and
    /// what is in it have the name of the list.
    var name: String? { containers.last?.isObject == true && !expectsKey ? key : containers.last?.name }

    init(endOf text: String) {
        let bytes = Array(text.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch byte {
            case UInt8(ascii: "\""):
                let start = index
                while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                    index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
                }
                let content = String(decoding: bytes[start..<min(index, bytes.count)], as: UTF8.self)
                guard index < bytes.count else {
                    typed = content
                    return
                }
                index += 1
                if isKey { key = content }
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                containers.append(Container(isObject: byte == UInt8(ascii: "{"), name: name))
                expectsKey = byte == UInt8(ascii: "{")
                key = nil
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                _ = containers.popLast()
                expectsKey = false
                key = nil
            case UInt8(ascii: ","):
                expectsKey = containers.last?.isObject == true
            case UInt8(ascii: ":"):
                expectsKey = false
            default:
                break
            }
        }
    }
}
