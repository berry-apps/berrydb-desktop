import Foundation

/// Writes a document as Extended JSON; see `ExtendedJSON`.
struct ExtendedJSONWriter {
    private(set) var output = ""
    private let indented: Bool

    init(indented: Bool) {
        self.indented = indented
    }

    mutating func write(_ value: BerryDocument, depth: Int) {
        switch value {
        case .null: output += "null"
        case .bool(let bool): output += bool ? "true" : "false"
        case .int(let int): output += String(int)
        case .double(let double) where double.isFinite: output += double.description
        case .double(let double):
            writeMarker("$numberDouble", double.isNaN ? "NaN" : (double < 0 ? "-Infinity" : "Infinity"))
        case .string(let text): writeString(text)
        case .objectID(let hex): writeMarker("$oid", hex)
        case .date(let date):
            let milliseconds = date.wholeMilliseconds
            if indented || milliseconds >= 0, let text = ISODate.text(date) {
                writeMarker("$date", text)
            } else {
                writeDate(milliseconds: milliseconds)
            }
        case .binary(let bytes): writeBinary(0, bytes)
        case .vector: value.binaryParts.map { writeBinary($0.subtype, $0.bytes) }
        case .bson(let value): write(value)
        case .array(let items):
            writeList(items, open: "[", close: "]", depth: depth) { $0.write($1, depth: depth + 1) }
        case .object(let fields) where ExtendedJSON.holdsMarker(fields):
            output += "{\"\(ExtendedJSON.documentMarker)\"" + colon
            writeFields(fields, depth: depth)
            output += "}"
        case .object(let fields):
            writeFields(fields, depth: depth)
        }
    }

    private mutating func write(_ value: BSONValue) {
        switch value {
        case .int64(let int): writeMarker("$numberLong", String(int))
        case .decimal128(let decimal): writeMarker("$numberDecimal", decimal.description)
        case .binary(let subtype, let bytes):
            if let uuid = BerryDocument.uuid(subtype: subtype, bytes) {
                writeMarker("$uuid", uuid.uuidString.lowercased())
            } else {
                writeBinary(subtype, bytes)
            }
        case .distantDate(let milliseconds): writeDate(milliseconds: milliseconds)
        case .regularExpression(let pattern, let options):
            writeInline([("$regularExpression", { writer in
                writer.writeInline([
                    ("pattern", { $0.writeString(pattern) }), ("options", { $0.writeString(options) }),
                ])
            })])
        case .timestamp(let seconds, let increment):
            writeInline([("$timestamp", { writer in
                writer.writeInline([
                    ("t", { $0.output += String(seconds) }), ("i", { $0.output += String(increment) }),
                ])
            })])
        case .code(let code, scope: nil): writeMarker("$code", code)
        case .code(let code, let scope?):
            let scopeText = ExtendedJSONWriter.scope(scope)
            writeInline([("$code", { $0.writeString(code) }), ("$scope", { $0.output += scopeText })])
        case .symbol(let text): writeMarker("$symbol", text)
        case .dbPointer(let namespace, let id):
            writeInline([("$dbPointer", { writer in
                writer.writeInline([
                    ("$ref", { $0.writeString(namespace) }), ("$id", { $0.writeMarker("$oid", id) }),
                ])
            })])
        case .undefined: writeInline([("$undefined", { $0.output += "true" })])
        case .minKey: writeInline([("$minKey", { $0.output += "1" })])
        case .maxKey: writeInline([("$maxKey", { $0.output += "1" })])
        }
    }

    /// The scope of a `$code` value is read as a document whatever its field
    /// names are, so it needs no `$document` around it.
    private static func scope(_ scope: BerryDocument) -> String {
        var writer = ExtendedJSONWriter(indented: false)
        guard case .object(let fields) = scope else { return "{}" }
        writer.writeFields(fields, depth: 0)
        return writer.output
    }

    // MARK: Pieces

    private var colon: String { indented ? ": " : ":" }

    private mutating func writeFields(_ fields: [(String, BerryDocument)], depth: Int) {
        writeList(fields, open: "{", close: "}", depth: depth) { writer, field in
            writer.writeString(field.0)
            writer.output += writer.colon
            writer.write(field.1, depth: depth + 1)
        }
    }

    private mutating func writeList<Item>(
        _ items: [Item], open: String, close: String, depth: Int, _ writeItem: (inout Self, Item) -> Void
    ) {
        output += open
        for (index, item) in items.enumerated() {
            if index > 0 { output += "," }
            if indented { output += "\n" + String(repeating: "  ", count: depth + 1) }
            writeItem(&self, item)
        }
        if indented, !items.isEmpty { output += "\n" + String(repeating: "  ", count: depth) }
        output += close
    }

    /// A type marker stays on one line in either layout.
    private mutating func writeInline(_ fields: [(String, (inout Self) -> Void)]) {
        output += "{"
        for (index, field) in fields.enumerated() {
            if index > 0 { output += indented ? ", " : "," }
            writeString(field.0)
            output += colon
            field.1(&self)
        }
        output += "}"
    }

    private mutating func writeMarker(_ marker: String, _ text: String) {
        writeInline([(marker, { $0.writeString(text) })])
    }

    private mutating func writeDate(milliseconds: Int64) {
        writeInline([("$date", { $0.writeMarker("$numberLong", String(milliseconds)) })])
    }

    private mutating func writeBinary(_ subtype: UInt8, _ bytes: Data) {
        writeInline([("$binary", { writer in
            writer.writeInline([
                ("base64", { $0.writeString(bytes.base64EncodedString()) }),
                ("subType", { $0.writeString((subtype < 16 ? "0" : "") + String(subtype, radix: 16)) }),
            ])
        })])
    }

    /// JSON requires `"`, `\` and the characters below U+0020 to be escaped.
    /// The three line separators are escaped as well: a backup holds one
    /// document a line, and `URL.lines` ends a line at each of them.
    private mutating func writeString(_ text: String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case "\u{0}"..<" ", "\u{85}", "\u{2028}", "\u{2029}":
                let hex = String(scalar.value, radix: 16)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }
}

/// Reads JSON into plain `BerryDocument` cases, keeping what
/// `JSONSerialization` drops: the order of fields, repeated names, and
/// whether a number was written as `5` or `5.0`.
struct JSONTextParser {
    private let bytes: [UInt8]
    private let takesShellForms: Bool
    /// A filter is typed by hand into a small field, so it may be written the
    /// shorter way the shell also takes: names without quotes, single quotes
    /// and `/^a/i`.
    private let isFilter: Bool
    private var index = 0
    private var line = 1

    /// The Extended JSON specification asks parsers for at least 200 levels.
    /// The limit keeps a hostile text from exhausting the stack.
    private static let maximumDepth = 200

    /// The functions of the shell that hold a type JSON has none for, and
    /// the marker each is read as.
    private static let shellForms = [
        ("ISODate", "$date"), ("Date", "$date"), ("ObjectId", "$oid"), ("UUID", "$uuid"),
        ("NumberInt", "$numberInt"), ("NumberLong", "$numberLong"), ("NumberDecimal", "$numberDecimal"),
    ]

    init(_ text: String, takesShellForms: Bool = false, isFilter: Bool = false) {
        bytes = Array(text.utf8)
        self.takesShellForms = takesShellForms
        self.isFilter = isFilter
    }

    /// How far the text was read, in the UTF-16 units a text view counts in.
    var offset: Int { String(decoding: bytes[..<index], as: UTF8.self).utf16.count }

    mutating func parse() throws -> BerryDocument {
        let value = try value(depth: 0)
        skipSpace()
        guard index == bytes.count else { throw syntaxError }
        return value
    }

    private var syntaxError: ExtendedJSONError { .syntax(line: line) }
    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    private mutating func skipSpace() {
        while let byte = next {
            switch byte {
            case UInt8(ascii: "\n"): line += 1
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"): break
            default: return
            }
            index += 1
        }
    }

    /// Skips space, then takes `character` if it is next.
    private mutating func take(_ character: Unicode.Scalar) -> Bool {
        skipSpace()
        guard next == UInt8(ascii: character) else { return false }
        index += 1
        return true
    }

    private mutating func value(depth: Int) throws -> BerryDocument {
        guard depth <= Self.maximumDepth else { throw ExtendedJSONError.tooDeep }
        skipSpace()
        if takesShellForms, let marker = try shellForm() { return marker }
        switch next {
        case UInt8(ascii: "{"): return try object(depth: depth)
        case UInt8(ascii: "["): return try array(depth: depth)
        case UInt8(ascii: "\""): return .string(try string())
        case UInt8(ascii: "'") where isFilter: return .string(try string())
        case UInt8(ascii: "/") where isFilter: return try regularExpression()
        case UInt8(ascii: "t"): return try word("true", .bool(true))
        case UInt8(ascii: "f"): return try word("false", .bool(false))
        case UInt8(ascii: "n"): return try word("null", .null)
        default: return try number()
        }
    }

    private mutating func object(depth: Int) throws -> BerryDocument {
        index += 1
        var fields: [(String, BerryDocument)] = []
        if take("}") { return .object(fields) }
        repeat {
            let name = try fieldName()
            guard take(":") else { throw syntaxError }
            fields.append((name, try value(depth: depth + 1)))
        } while take(",")
        guard take("}") else { throw syntaxError }
        return .object(fields)
    }

    private var isAtQuote: Bool { next == UInt8(ascii: "\"") || (isFilter && next == UInt8(ascii: "'")) }

    private mutating func fieldName() throws -> String {
        skipSpace()
        if isAtQuote { return try string() }
        let start = index
        while isFilter, let byte = next, Self.isInName(byte, isFirst: index == start) { index += 1 }
        guard index > start else { throw syntaxError }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private static func isInName(_ byte: UInt8, isFirst: Bool) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "_"), UInt8(ascii: "$"), 0x80...0xFF: return true
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return !isFirst
        default: return false
        }
    }

    /// `/^a/i` as `{"$regularExpression": {"pattern": "^a", "options": "i"}}`.
    /// A slash inside of `[…]` or behind a backslash belongs to the pattern.
    private mutating func regularExpression() throws -> BerryDocument {
        index += 1
        var pattern: [UInt8] = []
        var isInClass = false
        while let byte = next, byte != UInt8(ascii: "\n") {
            index += 1
            switch byte {
            case UInt8(ascii: "/") where !isInClass:
                let start = index
                while let flag = next, (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(flag) { index += 1 }
                let options = String(decoding: bytes[start..<index], as: UTF8.self)
                return .object([("$regularExpression", .object([
                    ("pattern", .string(String(decoding: pattern, as: UTF8.self))), ("options", .string(options)),
                ]))])
            case UInt8(ascii: "\\"):
                guard let escaped = next else { throw syntaxError }
                index += 1
                if escaped != UInt8(ascii: "/") { pattern.append(byte) }
                pattern.append(escaped)
            default:
                if byte == UInt8(ascii: "[") { isInClass = true }
                if byte == UInt8(ascii: "]") { isInClass = false }
                pattern.append(byte)
            }
        }
        throw syntaxError
    }

    private mutating func array(depth: Int) throws -> BerryDocument {
        index += 1
        var items: [BerryDocument] = []
        if take("]") { return .array(items) }
        repeat { items.append(try value(depth: depth + 1)) } while take(",")
        guard take("]") else { throw syntaxError }
        return .array(items)
    }

    /// `ISODate("…")` or `new Date("…")` as `{"$date": "…"}`; nil when no
    /// function of `shellForms` is next.
    private mutating func shellForm() throws -> BerryDocument? {
        if bytes[index...].starts(with: "new ".utf8) {
            index += 4
            skipSpace()
        }
        guard let (name, marker) = Self.shellForms.first(where: { bytes[index...].starts(with: $0.0.utf8) }) else {
            return nil
        }
        index += name.utf8.count
        guard take("(") else { throw syntaxError }
        skipSpace()
        let text: String
        if isFilter, !isAtQuote, marker.hasPrefix("$number") {
            text = try numberText().text
        } else {
            guard isAtQuote else { throw syntaxError }
            text = try string()
        }
        guard take(")") else { throw syntaxError }
        return .object([(marker, .string(text))])
    }

    private mutating func word(_ word: String, _ value: BerryDocument) throws -> BerryDocument {
        guard bytes[index...].starts(with: word.utf8) else { throw syntaxError }
        index += word.utf8.count
        return value
    }

    /// An integer is the smallest type that holds it exactly, else a double,
    /// as the Extended JSON specification says; anything with a point or an
    /// exponent is a double.
    private mutating func number() throws -> BerryDocument {
        let (text, isInteger) = try numberText()
        if isInteger, let int = Int64(text) { return .int(int) }
        guard let double = Double(text), double.isFinite else { throw syntaxError }
        return .double(double)
    }

    private mutating func numberText() throws -> (text: String, isInteger: Bool) {
        let start = index
        if next == UInt8(ascii: "-") { index += 1 }
        let first = next
        guard let whole = digits(), !(first == UInt8(ascii: "0") && whole > 1) else { throw syntaxError }
        var isInteger = true
        if next == UInt8(ascii: ".") {
            index += 1
            guard digits() != nil else { throw syntaxError }
            isInteger = false
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            index += 1
            if next == UInt8(ascii: "+") || next == UInt8(ascii: "-") { index += 1 }
            guard digits() != nil else { throw syntaxError }
            isInteger = false
        }
        return (String(decoding: bytes[start..<index], as: UTF8.self), isInteger)
    }

    /// How many digits it passed; nil for none.
    private mutating func digits() -> Int? {
        let start = index
        while let byte = next, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { index += 1 }
        return index > start ? index - start : nil
    }

    /// Ends at the same quote it starts with.
    private mutating func string() throws -> String {
        let quote = bytes[index]
        index += 1
        var text: [UInt8] = []
        while let byte = next {
            index += 1
            switch byte {
            case quote: return String(decoding: text, as: UTF8.self)
            case UInt8(ascii: "\\"): try escape(into: &text)
            case 0..<0x20: throw syntaxError
            default: text.append(byte)
            }
        }
        throw syntaxError
    }

    private mutating func escape(into text: inout [UInt8]) throws {
        guard let byte = next else { throw syntaxError }
        index += 1
        switch byte {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): text.append(byte)
        case UInt8(ascii: "'") where isFilter: text.append(byte)
        case UInt8(ascii: "b"): text.append(0x08)
        case UInt8(ascii: "f"): text.append(0x0C)
        case UInt8(ascii: "n"): text.append(0x0A)
        case UInt8(ascii: "r"): text.append(0x0D)
        case UInt8(ascii: "t"): text.append(0x09)
        case UInt8(ascii: "u"):
            var units = [try codeUnit()]
            if UTF16.isLeadSurrogate(units[0]), bytes[index...].starts(with: Array("\\u".utf8)) {
                index += 2
                units.append(try codeUnit())
            }
            guard let decoded = String(validating: units, as: UTF16.self) else { throw syntaxError }
            text.append(contentsOf: decoded.utf8)
        default: throw syntaxError
        }
    }

    private mutating func codeUnit() throws -> UInt16 {
        let end = index + 4
        guard end <= bytes.count, !bytes[index..<end].contains(where: { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }),
              let unit = UInt16(String(decoding: bytes[index..<end], as: UTF8.self), radix: 16) else { throw syntaxError }
        index = end
        return unit
    }
}
