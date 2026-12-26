import Foundation

/// Filters a person types above a collection or chooses in it, each in the
/// format of its own store. They go into the filter of a read and nowhere
/// else.
public enum DocumentFilter {
    /// Nil for a text that leaves nothing out. Throws, with a reason for the
    /// person who typed it, before anything is sent.
    public static func parse(_ text: String, kind: DataSourceKind) throws -> BerryDocument? {
        guard text.contains(where: { !$0.isWhitespace }) else { return nil }
        let filter = try ExtendedJSON.read(text, as: input(of: kind))
        guard case .object(let fields) = filter else { throw ExtendedJSONError.notADocument }
        if let name = serverCode(in: filter, kind: kind) { throw DocumentFilterError.runsCode(name) }
        return fields.isEmpty ? nil : filter
    }

    public static func input(of kind: DataSourceKind) -> ExtendedJSON.Input {
        kind == .document ? .filter : .plainJSON
    }

    /// Where in `text` the cause of `error` is, as `ExtendedJSON.offset`.
    public static func offset(of error: any Error, in text: String, kind: DataSourceKind) -> Int? {
        if case .runsCode(let name)? = error as? DocumentFilterError { return ExtendedJSON.offset(ofName: name, in: text) }
        return ExtendedJSON.offset(of: error, in: text, as: input(of: kind))
    }

    // MARK: Code that runs on the server

    /// The operators of MongoDB that run JavaScript
    /// (https://www.mongodb.com/docs/manual/core/server-side-javascript/).
    private static let mongoCode: Set<String> = ["$where", "$function", "$accumulator"]

    /// The parts of an Elasticsearch query that hold a script
    /// (https://www.elastic.co/guide/en/elasticsearch/reference/current/modules-scripting-using.html).
    private static let searchCode: Set<String> = ["script", "script_score", "minimum_should_match_script"]
    private static let scriptParts = ["source", "id", "script", "inline"]

    /// The name of what runs code, at any depth; nil for a filter that only
    /// compares.
    private static func serverCode(in value: BerryDocument, kind: DataSourceKind) -> String? {
        switch value {
        case .array(let items):
            for item in items {
                if let name = serverCode(in: item, kind: kind) { return name }
            }
            return nil
        case .object(let fields):
            for (name, value) in fields {
                if runsCode(name, value, kind: kind) { return name }
                if let inner = serverCode(in: value, kind: kind) { return inner }
            }
            return nil
        case .bson(.code): return "$code"
        default: return nil
        }
    }

    private static func runsCode(_ name: String, _ value: BerryDocument, kind: DataSourceKind) -> Bool {
        switch kind {
        case .document: return mongoCode.contains(name)
        // A field of a document can be called "script" too. Its value is then
        // what it is compared with.
        case .search: return searchCode.contains(name) && scriptParts.contains { value[$0] != nil }
        case .vector: return false
        }
    }

    // MARK: Filter by a value

    /// A filter for the documents whose field at `path` holds `value`, of the
    /// same type; `value` is nil for those without the field. Nil where the
    /// store cannot compare such a value.
    public static func matching(_ path: [String], _ value: BerryDocument?, kind: DataSourceKind) -> BerryDocument? {
        guard !path.isEmpty else { return nil }
        switch kind {
        case .document: return mongo(path, value)
        case .search: return search(path, value)
        case .vector: return vector(path, value)
        }
    }

    /// Both filters at once.
    public static func combining(_ one: BerryDocument?, _ other: BerryDocument, kind: DataSourceKind) -> BerryDocument {
        guard let one, case .object(let first) = one, case .object(let second) = other else { return other }
        switch kind {
        case .document:
            let names = Set(first.map(\.0))
            let isShared = second.contains { names.contains($0.0) }
            return isShared ? .object([("$and", .array([one, other]))]) : .object(first + second)
        case .search: return .object([("bool", .object([("filter", .array([one, other]))]))])
        case .vector: return .object([("must", .array([one, other]))])
        }
    }

    private static func mongo(_ path: [String], _ value: BerryDocument?) -> BerryDocument? {
        if case .bson(.code)? = value { return nil }
        guard path.allSatisfy(isPathName) else {
            return path.count == 1 ? .object([("$expr", comparison(ofField: path[0], with: value))]) : nil
        }
        let name = path.joined(separator: ".")
        func field(_ condition: BerryDocument) -> BerryDocument { .object([(name, condition)]) }
        guard let value else { return field(.object([("$exists", .bool(false))])) }
        switch value {
        // `{field: null}` also matches documents without the field
        // (https://www.mongodb.com/docs/manual/tutorial/query-for-null-fields/).
        case .null: return field(.object([("$type", .int(10))]))
        case .bson(.undefined): return field(.object([("$type", .int(6))]))
        // Without `$eq` a regular expression is matched against texts, and a
        // document can be taken for operators.
        case .object, .bson(.regularExpression): return field(.object([("$eq", value)]))
        default: return field(value)
        }
    }

    /// A path cannot name a field with a dot or a `$`, while `$getField` can
    /// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/getField/,
    /// MongoDB 5.0 and later). `value` is nil for a missing field.
    static func comparison(ofField name: String, with value: BerryDocument?) -> BerryDocument {
        let field = BerryDocument.object([("$getField", .object([("$literal", .string(name))]))])
        let sides: [BerryDocument]
        if let value {
            sides = [field, .object([("$literal", value)])]
        } else {
            sides = [.object([("$type", field)]), .string("missing")]
        }
        return .object([("$eq", .array(sides))])
    }

    /// Whether a path can name the field
    /// (https://www.mongodb.com/docs/manual/core/dot-dollar-considerations/).
    public static func isPathName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("$") && !name.contains(".")
    }

    /// The fields of a document stand in its `_source`.
    private static func search(_ path: [String], _ value: BerryDocument?) -> BerryDocument? {
        if path == ["_id"] {
            guard case .string(let id)? = value else { return nil }
            return .object([("ids", .object([("values", .array([.string(id)]))]))])
        }
        guard path.count > 1, path[0] == "_source" else { return nil }
        let name = path.dropFirst().joined(separator: ".")
        switch value {
        case .null?, nil:
            let exists = BerryDocument.object([("exists", .object([("field", .string(name))]))])
            return .object([("bool", .object([("must_not", .array([exists]))]))])
        // A text field is split into words, which `term` does not do with the
        // value. A phrase finds it there and equals `term` on a keyword field
        // (https://www.elastic.co/guide/en/elasticsearch/reference/current/query-dsl-term-query.html).
        case .string(let text)?: return .object([("match_phrase", .object([(name, .string(text))]))])
        case .bool?, .int?, .double?: return value.map { .object([("term", .object([(name, $0)]))]) }
        default: return nil
        }
    }

    /// `name` as Qdrant reads it in a path: one with other characters than
    /// these stands in quotes, and none can hold a quote or a backslash
    /// (https://github.com/qdrant/qdrant/blob/master/lib/segment/src/json_path/parse.rs).
    public static func payloadKey(_ name: String) -> String? {
        let isPlain = !name.isEmpty && name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"): return true
            default: return false
            }
        }
        if isPlain { return name }
        return name.contains("\"") || name.contains("\\") ? nil : "\"\(name)\""
    }

    /// https://qdrant.tech/documentation/concepts/filtering/
    private static func vector(_ path: [String], _ value: BerryDocument?) -> BerryDocument? {
        let condition: [(String, BerryDocument)]
        if path == ["id"], let value {
            // An id from the upper half of the numbers, which would go into
            // the filter as a negative one; see `PointID`.
            if case .int(let number) = value, number < 0 { return nil }
            condition = [("has_id", .array([value]))]
        } else {
            let names = path.dropFirst().compactMap(payloadKey)
            guard path.count > 1, path[0] == "payload", names.count == path.count - 1 else { return nil }
            let key = ("key", BerryDocument.string(names.joined(separator: ".")))
            switch value {
            case .null?: condition = [("is_null", .object([key]))]
            case nil: condition = [("is_empty", .object([key]))]
            case .string?, .bool?, .int?: condition = [key, ("match", .object([("value", value ?? .null)]))]
            // `match` takes no number with a fraction.
            case .double(let number)?:
                condition = [key, ("range", .object([("gte", .double(number)), ("lte", .double(number))]))]
            default: return nil
            }
        }
        return .object([("must", .array([.object(condition)]))])
    }
}

/// Why a filter is not sent although it can be read.
public enum DocumentFilterError: Error, Equatable, Sendable {
    case runsCode(String)
}

extension DocumentFilterError: LocalizedError {
    public var errorDescription: String? { message(in: dataSourceKitModuleBundle) }

    func message(in bundle: Bundle) -> String {
        switch self {
        case .runsCode(let name):
            String(
                localized: "“\(name)” runs code on the server, which this filter does not do. Compare fields with values instead.",
                bundle: bundle
            )
        }
    }
}
