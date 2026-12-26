import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// The answer to an ES|QL query.
struct ElasticsearchRows: Sendable {
    let columns: [ColumnMeta]
    let rows: [[BerryValue]]
    let notices: [ResultNotice]

    /// No query returns more rows, whatever its LIMIT says, unless
    /// `esql.query.result_truncation_max_size` is set to something else
    /// (https://www.elastic.co/docs/reference/query-languages/esql/limitations).
    static let mostRows = 10_000

    /// `warnings` is the `Warning` header of the answer, `limit` the LIMIT of
    /// the query.
    init(fromJSON json: [String: Any], warnings header: String?, limit: Int?) {
        let described = json["columns"] as? [[String: Any]] ?? []
        var columns: [ColumnMeta] = []
        var types: [String] = []
        for column in described {
            let type = column["type"] as? String ?? ""
            let original = (column["original_types"] as? [String])?.joined(separator: ", ")
            types.append(type)
            columns.append(ColumnMeta(
                name: column["name"] as? String ?? "", declaredType: type == Self.unsupported ? original ?? type : type
            ))
        }
        var rows: [[BerryValue]] = []
        for values in json["values"] as? [[Any]] ?? [] {
            rows.append(zip(values, types).map { value, type in Self.cell(value, type: type) })
        }
        self.columns = columns
        self.rows = rows

        var notices: [ResultNotice] = []
        if json["is_partial"] as? Bool == true { notices.append(.partial(reason: Self.failure(inJSON: json))) }
        for warning in Self.warnings(inHeader: header) {
            if warning.hasPrefix("No limit defined") {
                let number = warning.split { !$0.isNumber }.first.flatMap { Int($0) }
                if let number, rows.count >= number { notices.append(.limitOfServer(number)) }
            } else if !notices.contains(.warning(warning)) {
                notices.append(.warning(warning))
            }
        }
        if let limit, limit > Self.mostRows, rows.count == Self.mostRows { notices.append(.maximumOfServer(Self.mostRows)) }
        let unreadable = zip(columns, types).filter { $0.1 == Self.unsupported }.map { $0.0.name }
        if !unreadable.isEmpty { notices.append(.unreadable(columns: unreadable)) }
        self.notices = notices
    }

    /// The type of a column whose values are null because ES|QL cannot read
    /// them (https://www.elastic.co/docs/reference/query-languages/esql/limitations).
    private static let unsupported = "unsupported"

    // MARK: Values

    /// Dates stay the text the server sent: they have milliseconds or, as
    /// `date_nanos`, nanoseconds, and the text can be used in a query again.
    static func cell(_ value: Any, type: String) -> BerryValue {
        switch value {
        case let number as NSNumber:
            if isBool(number) { return .bool(number.boolValue) }
            if type.hasSuffix("double") { return .double(number.doubleValue) }
            if let whole = number as? Int64 { return .int(whole) }
            if let whole = number as? UInt64 { return .decimal(String(whole)) }
            return .double(number.doubleValue)
        case let text as String:
            return .text(text)
        case is NSNull:
            return .null
        default:
            return .json(json(value))
        }
    }

    /// `JSONSerialization` reads a boolean as the only number of this type.
    private static func isBool(_ number: NSNumber) -> Bool { String(cString: number.objCType) == "c" }

    /// Several values of a field, and what a field like `_source` holds.
    /// `JSONSerialization` would write 0.1 as 0.10000000000000001.
    private static func json(_ value: Any) -> String {
        switch value {
        case let number as NSNumber:
            if isBool(number) { return number.boolValue ? "true" : "false" }
            let isFraction = ["d", "f"].contains(String(cString: number.objCType))
            return isFraction ? "\(number.doubleValue)" : number.stringValue
        case let text as String:
            let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return data.map { String(decoding: $0, as: UTF8.self) } ?? "null"
        case let list as [Any]:
            return "[" + list.map(json).joined(separator: ",") + "]"
        case let object as [String: Any]:
            let entries = object.sorted { $0.key < $1.key }.map { json($0.key) + ":" + json($0.value) }
            return "{" + entries.joined(separator: ",") + "}"
        default:
            return "null"
        }
    }

    // MARK: What the rows do not say

    /// The reason of the first shard or cluster that failed, which servers
    /// from 9.2 on send along with a partial result.
    private static func failure(inJSON json: [String: Any]) -> String? {
        let clusters = json["_clusters"] as? [String: Any]
        let details = clusters?["details"] as? [String: Any] ?? [:]
        for name in details.keys.sorted() {
            let failures = (details[name] as? [String: Any])?["failures"] as? [[String: Any]]
            guard let reason = failures?.first?["reason"] as? [String: Any] else { continue }
            let text = (reason["reason"] ?? reason["type"]) as? String ?? ""
            return name == "(local)" ? text : "\(name): \(text)"
        }
        return nil
    }

    /// The texts of a `Warning` header, such as
    /// `299 Elasticsearch-9.2.0-… "No limit defined, …"`. Several are joined
    /// with commas, and characters outside of ASCII are written in percent
    /// form
    /// (https://github.com/elastic/elasticsearch/blob/main/server/src/main/java/org/elasticsearch/common/logging/HeaderWarning.java).
    static func warnings(inHeader header: String?) -> [String] {
        var texts: [String] = []
        /// The text whose closing quote is still to come.
        var open: String?
        var isEscaped = false
        for character in header ?? "" {
            if isEscaped || (character != "\\" && character != "\"") {
                open?.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = open != nil
            } else if let text = open {
                texts.append(text.removingPercentEncoding ?? text)
                open = nil
            } else {
                open = ""
            }
        }
        return texts
    }
}
