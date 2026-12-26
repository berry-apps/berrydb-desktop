import Foundation

/// Queries in the words of mongosh, for a query tab.
public enum MongoShellText {
    /// `db.users`, or `db.getCollection("a-b")` for a name that is no
    /// JavaScript identifier
    /// (https://www.mongodb.com/docs/manual/reference/method/db.getCollection/).
    public static func collection(_ name: String) -> String {
        isIdentifier(name) && name != "getCollection" ? "db.\(name)" : "db.getCollection(\(quoted(name)))"
    }

    /// The first documents of a page as a command. Nil when the query tab
    /// would not read the same out of it, which can be for a value the shell
    /// has no words for.
    public static func find(collection name: String, filter: BerryDocument, sort: DocumentSort?, limit: Int) -> String? {
        var text = "\(collection(name)).find(\(value(filter)))"
        if let sort {
            var order: [(String, BerryDocument)] = [(sort.field, .int(sort.ascending ? 1 : -1))]
            if sort.field != "_id" { order.append(("_id", .int(1))) }
            text += ".sort(\(value(.object(order))))"
        }
        text += ".limit(\(limit))"
        guard let statements = try? MongoShellParser.parse(text), statements.count == 1,
              statements[0].collection == name, let read = statements[0].calls.first?.arguments.first,
              read == filter, ExtendedJSON.text(read) == ExtendedJSON.text(filter)
        else { return nil }
        return text
    }

    /// https://www.mongodb.com/docs/mongodb-shell/reference/data-types/
    static func value(_ value: BerryDocument) -> String {
        switch value {
        case .null: return "null"
        case .bool(let bool): return bool ? "true" : "false"
        case .int(let int): return Int32(exactly: int) == nil ? "NumberLong(\"\(int)\")" : String(int)
        case .double(let double): return text(of: double)
        case .string(let text): return quoted(text)
        case .objectID(let hex): return "ObjectId(\"\(hex)\")"
        case .date(let date):
            return ISODate.text(date).map { "ISODate(\"\($0)\")" } ?? "new Date(\(date.wholeMilliseconds))"
        case .binary, .vector:
            guard let parts = value.binaryParts else { return "null" }
            return binary(parts.subtype, parts.bytes)
        case .bson(let bson): return text(of: bson)
        case .array(let items): return "[" + items.map(Self.value).joined(separator: ", ") + "]"
        case .object(let fields):
            guard !fields.isEmpty else { return "{}" }
            let texts = fields.map { "\(name($0.0)): \(Self.value($0.1))" }
            return "{ " + texts.joined(separator: ", ") + " }"
        }
    }

    /// A number without a fraction is an integer to the shell.
    private static func text(of double: Double) -> String {
        if double.isNaN { return "Number(\"NaN\")" }
        if double.isInfinite { return double < 0 ? "Number(\"-Infinity\")" : "Number(\"Infinity\")" }
        return double == double.rounded() ? "Double(\(double.description))" : double.description
    }

    private static func text(of value: BSONValue) -> String {
        switch value {
        case .int64(let int): return "NumberLong(\"\(int)\")"
        case .decimal128(let decimal): return "NumberDecimal(\"\(decimal.description)\")"
        case .binary(let subtype, let bytes):
            if let uuid = BerryDocument.uuid(subtype: subtype, bytes) { return "UUID(\"\(uuid.uuidString.lowercased())\")" }
            return binary(subtype, bytes)
        case .distantDate(let milliseconds): return "new Date(\(milliseconds))"
        case .regularExpression(let pattern, let options):
            // JavaScript refuses the options only MongoDB has.
            let isJavaScript = options.allSatisfy { "ims".contains($0) }
            return "\(isJavaScript ? "RegExp" : "BSONRegExp")(\(quoted(pattern)), \(quoted(options)))"
        case .timestamp(let seconds, let increment): return "Timestamp({ t: \(seconds), i: \(increment) })"
        case .minKey: return "MinKey()"
        case .maxKey: return "MaxKey()"
        case .code, .symbol, .dbPointer, .undefined: return ExtendedJSON.text(.bson(value))
        }
    }

    private static func binary(_ subtype: UInt8, _ bytes: Data) -> String {
        "BinData(\(subtype), \"\(bytes.base64EncodedString())\")"
    }

    private static func quoted(_ text: String) -> String { ExtendedJSON.text(.string(text)) }

    private static func name(_ name: String) -> String {
        isIdentifier(name) && !["true", "false", "null", "new"].contains(name) ? name : quoted(name)
    }

    private static func isIdentifier(_ name: String) -> Bool {
        guard let first = name.utf8.first, !(UInt8(ascii: "0")...UInt8(ascii: "9")).contains(first) else { return false }
        return name.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "$"): true
            default: false
            }
        }
    }
}
