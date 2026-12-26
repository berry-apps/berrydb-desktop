import Foundation

/// MongoDB Extended JSON v2, the text form of a document that names the type
/// of every value JSON has no type for
/// (https://www.mongodb.com/docs/manual/reference/mongodb-extended-json/).
///
/// Written in the relaxed form, which is the easier one to read, and in the
/// canonical form where the relaxed one loses the type: a 64-bit integer
/// small enough for 32 bits, and a date outside the years 1970 to 9999. The
/// indented text a person edits shows a date from the year 0 on as text too.
/// Fields keep their order. `parse(text(document))` is `document`.
public enum ExtendedJSON {
    /// `document` on one line, or indented for a person to read.
    public static func text(_ document: BerryDocument, indented: Bool = false) -> String {
        var writer = ExtendedJSONWriter(indented: indented)
        writer.write(document, depth: 0)
        return writer.output
    }

    /// Reads both forms of Extended JSON v2.
    public static func parse(_ text: String) throws -> BerryDocument {
        var parser = JSONTextParser(text)
        return try typed(try parser.parse(), field: "")
    }

    /// What a person types into, which decides how a text may be written.
    public enum Input: Sendable {
        /// The text of a whole document; see `parseTyped`.
        case document
        /// A filter for MongoDB; see `DocumentFilter`.
        case filter
        /// JSON without the types of MongoDB, for the other stores.
        case plainJSON

        func parser(of text: String) -> JSONTextParser {
            JSONTextParser(text, takesShellForms: self != .plainJSON, isFilter: self == .filter)
        }
    }

    public static func read(_ text: String, as input: Input) throws -> BerryDocument {
        var parser = input.parser(of: text)
        let plain = try parser.parse()
        return input == .plainJSON ? plain : try typed(plain, field: "")
    }

    /// Where in `text` the cause of `error` is, in the UTF-16 units a text
    /// view counts in. Nil when the text does not tell, such as for a field
    /// whose name is there more than once.
    public static func offset(of error: any Error, in text: String, as input: Input) -> Int? {
        switch error as? ExtendedJSONError {
        case .syntax, .tooDeep:
            var parser = input.parser(of: text)
            return (try? parser.parse()) == nil ? parser.offset : nil
        case .value(let name, let marker): return offset(ofName: name.isEmpty ? marker : name, in: text)
        case .unknownType(let name): return offset(ofName: name, in: text)
        case .notADocument, .nullCharacter, nil: return nil
        }
    }

    static func offset(ofName name: String, in text: String) -> Int? {
        let pattern = #"(?<![\w$.])["']?"# + NSRegularExpression.escapedPattern(for: name) + #"["']?\s*:"#
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.count == 1 ? matches[0].range.location : nil
    }

    /// The value `marker` stands for with `content`, which is how the
    /// constructors of the shell are read.
    static func value(of marker: String, _ content: BerryDocument) throws -> BerryDocument {
        try typed(.object([(marker, content)]), field: "")
    }

    /// Reads what a person typed: one document, in which a `$` name that is
    /// no type is taken for a misspelled one unless `opened`, the document
    /// the text was made from, holds it too. A value may also be written the
    /// way the shell does, such as `ISODate("2026-01-31T09:30:00Z")`.
    public static func parseTyped(_ text: String, replacing opened: BerryDocument) throws -> BerryDocument {
        let document = try valueTyped(text, replacing: opened)
        guard case .object = document else { throw ExtendedJSONError.notADocument }
        return document
    }

    /// The same for a value of any type inside of a document.
    public static func valueTyped(_ text: String, replacing opened: BerryDocument) throws -> BerryDocument {
        let document = try read(text, as: .document)
        let unknown = dollarNames(in: document).subtracting(dollarNames(in: opened)).subtracting(["$ref", "$id", "$db"])
        if let name = unknown.min() { throw ExtendedJSONError.unknownType(name) }
        return document
    }

    private static func dollarNames(in document: BerryDocument) -> Set<String> {
        switch document {
        case .array(let items):
            return items.reduce(into: []) { $0.formUnion(dollarNames(in: $1)) }
        case .object(let fields):
            return fields.reduce(into: []) { names, field in
                if field.0.hasPrefix("$") { names.insert(field.0) }
                names.formUnion(dollarNames(in: field.1))
            }
        default:
            return []
        }
    }

    // MARK: Type markers

    /// Holds a document whose own field has the name of a marker, which
    /// Extended JSON cannot tell from the type: `{"$document": {"$oid": "x"}}`
    /// is a document with a field `$oid`. BerryDB's own, and not the name of
    /// a MongoDB operator, so that a query is never written with it.
    static let documentMarker = "$document"

    /// How to write a value of each type.
    static let examples: [String: String] = [
        "$oid": #"{"$oid": "56e1fc72e0c917e9c4714161"}"#,
        "$date": #"{"$date": "2026-01-31T09:30:00Z"}"#,
        "$numberInt": #"{"$numberInt": "42"}"#,
        "$numberLong": #"{"$numberLong": "42"}"#,
        "$numberDouble": #"{"$numberDouble": "1.5"}"#,
        "$numberDecimal": #"{"$numberDecimal": "19.99"}"#,
        "$binary": #"{"$binary": {"base64": "aGVsbG8=", "subType": "00"}}"#,
        "$uuid": #"{"$uuid": "73ffd264-44b3-4c69-90e8-e7d1dfc035d4"}"#,
        "$regularExpression": #"{"$regularExpression": {"pattern": "^a", "options": "i"}}"#,
        "$timestamp": #"{"$timestamp": {"t": 1700000000, "i": 1}}"#,
        "$code": #"{"$code": "return 1"}"#,
        "$symbol": #"{"$symbol": "a"}"#,
        "$dbPointer": #"{"$dbPointer": {"$ref": "db.users", "$id": {"$oid": "56e1fc72e0c917e9c4714161"}}}"#,
        "$undefined": #"{"$undefined": true}"#,
        "$minKey": #"{"$minKey": 1}"#,
        "$maxKey": #"{"$maxKey": 1}"#,
        documentMarker: #"{"$document": {"$oid": "text"}}"#,
    ]

    static func holdsMarker(_ fields: [(String, BerryDocument)]) -> Bool {
        fields.contains { $0.0.utf8.first == UInt8(ascii: "$") && examples[$0.0] != nil }
    }

    // MARK: Plain JSON to types

    private static func typed(_ plain: BerryDocument, field: String) throws -> BerryDocument {
        switch plain {
        case .array(let items):
            return .array(try items.map { try typed($0, field: field) })
        case .object(let fields):
            guard let marker = fields.first(where: { examples[$0.0] != nil })?.0 else {
                return .object(try typedFields(fields))
            }
            guard let value = try value(marker, fields, field: field) else {
                throw ExtendedJSONError.value(field: field, marker: marker)
            }
            return value
        default:
            return plain
        }
    }

    private static func typedFields(_ fields: [(String, BerryDocument)]) throws -> [(String, BerryDocument)] {
        try fields.map { name, value in
            guard !name.utf8.contains(0) else { throw ExtendedJSONError.nullCharacter }
            return (name, try typed(value, field: name))
        }
    }

    /// The value `marker` stands for; nil when its fields are not the ones
    /// the type is written with.
    private static func value(
        _ marker: String, _ fields: [(String, BerryDocument)], field: String
    ) throws -> BerryDocument? {
        let object = BerryDocument.object(fields)
        if marker == "$code", fields.count == 2, case .string(let code)? = object["$code"],
           case .object(let scope)? = object["$scope"] {
            return .bson(.code(code, scope: .object(try typedFields(scope))))
        }
        guard fields.count == 1 else { return nil }
        switch (marker, fields[0].1) {
        case ("$oid", .string(let hex)): return objectID(hex)
        case ("$date", let value): return date(value)
        case ("$numberInt", .string(let text)): return Int32(text).map { .int(Int64($0)) }
        case ("$numberLong", .string(let text)): return Int64(text).map(BerryDocument.int64)
        case ("$numberDouble", .string(let text)): return double(text).map(BerryDocument.double)
        case ("$numberDecimal", .string(let text)): return Decimal128(text).map { .bson(.decimal128($0)) }
        case ("$uuid", .string(let text)): return uuid(text)
        case ("$code", .string(let code)): return .bson(.code(code, scope: nil))
        case ("$symbol", .string(let text)): return .bson(.symbol(text))
        case ("$undefined", .bool(true)): return .bson(.undefined)
        case ("$minKey", .int(1)): return .bson(.minKey)
        case ("$maxKey", .int(1)): return .bson(.maxKey)
        case (documentMarker, .object(let document)): return .object(try typedFields(document))
        case (_, .object(let parts)): return composite(marker, parts)
        default: return nil
        }
    }

    /// The types written as a document of two fields.
    private static func composite(_ marker: String, _ parts: [(String, BerryDocument)]) -> BerryDocument? {
        guard parts.count == 2 else { return nil }
        let object = BerryDocument.object(parts)
        switch marker {
        case "$binary":
            guard case .string(let base64)? = object["base64"], let bytes = Data(base64Encoded: base64),
                  case .string(let subtype)? = object["subType"], subtype.count <= 2,
                  let number = UInt8(subtype, radix: 16) else { return nil }
            return .binary(subtype: number, bytes)
        case "$regularExpression":
            guard case .string(let pattern)? = object["pattern"], case .string(let options)? = object["options"],
                  !(pattern + options).utf8.contains(0) else { return nil }
            // BSON stores the options in alphabetical order.
            return .bson(.regularExpression(pattern: pattern, options: String(options.sorted())))
        case "$timestamp":
            guard case .int(let t)? = object["t"], case .int(let i)? = object["i"],
                  let seconds = UInt32(exactly: t), let increment = UInt32(exactly: i) else { return nil }
            return .bson(.timestamp(seconds: seconds, increment: increment))
        case "$dbPointer":
            guard case .string(let namespace)? = object["$ref"], case .object(let id)? = object["$id"], id.count == 1,
                  id[0].0 == "$oid", case .string(let text) = id[0].1, case .objectID(let hex)? = objectID(text)
            else { return nil }
            return .bson(.dbPointer(namespace: namespace, id: hex))
        default:
            return nil
        }
    }

    private static func objectID(_ text: String) -> BerryDocument? {
        text.utf8.count == 24 && text.utf8.allSatisfy(isHexDigit) ? .objectID(text.lowercased()) : nil
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"),
             UInt8(ascii: "A")...UInt8(ascii: "F"): return true
        default: return false
        }
    }

    private static func date(_ value: BerryDocument) -> BerryDocument? {
        switch value {
        case .string(let text):
            return ISODate.milliseconds(text).map(BerryDocument.date(milliseconds:))
        case .object(let parts):
            guard parts.count == 1, parts[0].0 == "$numberLong", case .string(let text) = parts[0].1 else { return nil }
            return Int64(text).map(BerryDocument.date(milliseconds:))
        default:
            return nil
        }
    }

    /// `Double` also reads hexadecimal numbers and `inf`, which are no
    /// Extended JSON.
    private static func double(_ text: String) -> Double? {
        switch text {
        case "NaN": return .nan
        case "Infinity": return .infinity
        case "-Infinity": return -.infinity
        default:
            let isDecimal = text.utf8.allSatisfy { "0123456789+-.eE".utf8.contains($0) }
            return isDecimal ? Double(text) : nil
        }
    }

    private static func uuid(_ text: String) -> BerryDocument? {
        guard let uuid = UUID(uuidString: text) else { return nil }
        return .binary(subtype: 4, withUnsafeBytes(of: uuid.uuid) { Data($0) })
    }
}

/// Why a text is not a document in Extended JSON.
public enum ExtendedJSONError: Error, Equatable, Sendable {
    case syntax(line: Int)
    case tooDeep
    case notADocument
    /// `field` holds a value the type of `marker` cannot be read from; empty
    /// outside any field.
    case value(field: String, marker: String)
    case unknownType(String)
    case nullCharacter
}

extension ExtendedJSONError: LocalizedError {
    public var errorDescription: String? { message(in: dataSourceKitModuleBundle) }

    func message(in bundle: Bundle) -> String {
        switch self {
        case .syntax(let line):
            return String(
                localized: "Line \(line) is not valid JSON. Check its quotes, commas and brackets.",
                bundle: bundle
            )
        case .tooDeep:
            return String(localized: "The document is nested too deeply.", bundle: bundle)
        case .notADocument:
            return String(
                localized: "Write one document, starting with { and ending with }.", bundle: bundle
            )
        case .value(let name, let marker):
            let field = name.isEmpty ? marker : name
            let example = ExtendedJSON.examples[marker] ?? marker
            switch marker {
            case "$date":
                return String(
                    localized: "“\(field)” does not hold a valid date. Write it like \(example).",
                    bundle: bundle
                )
            case "$oid":
                return String(
                    localized: "“\(field)” does not hold a valid ObjectId. Write its 24 digits, 0–9 and a–f, like \(example).",
                    bundle: bundle
                )
            default:
                return String(
                    localized: "“\(field)” does not hold a valid \(marker) value. Write it like \(example).",
                    bundle: bundle
                )
            }
        case .unknownType(let name):
            return String(
                localized: "“\(name)” is not a MongoDB type. Write a date like \(ExtendedJSON.examples["$date"] ?? "") and an ObjectId like \(ExtendedJSON.examples["$oid"] ?? "").",
                bundle: bundle
            )
        case .nullCharacter:
            return String(localized: "A field name cannot hold a null character.", bundle: bundle)
        }
    }
}

// MARK: - Dates

/// Dates as Extended JSON writes them, in whole milliseconds. Integer
/// arithmetic, since a formatter goes through a floating-point `Date`, and
/// one runs for every date of a backup and every visible date of a grid.
public enum ISODate {
    /// `date` in UTC, with milliseconds only when there are some. Nil outside
    /// the years 0 to 9999, which `milliseconds` does not read.
    public static func text(_ date: Date) -> String? {
        let milliseconds = date.wholeMilliseconds
        guard (-62_167_219_200_000..<253_402_300_800_000).contains(milliseconds) else { return nil }
        // Rounded down, so that the rest is the time of the day before 1970 too.
        let days = (milliseconds >= 0 ? milliseconds : milliseconds - 86_399_999) / 86_400_000
        let rest = milliseconds - days * 86_400_000

        // Days since 1970 to a calendar date, counting years from March so
        // that a leap day ends one:
        // https://howardhinnant.github.io/date_algorithms.html#civil_from_days
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthFromMarch = (5 * dayOfYear + 2) / 153
        let dayOfMonth = dayOfYear - (153 * monthFromMarch + 2) / 5 + 1
        let month = monthFromMarch < 10 ? monthFromMarch + 3 : monthFromMarch - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)

        let seconds = rest / 1000
        let fraction = rest % 1000
        let day = [padded(year, 4), padded(month, 2), padded(dayOfMonth, 2)].joined(separator: "-")
        let time = [seconds / 3600, seconds / 60 % 60, seconds % 60].map { padded($0, 2) }.joined(separator: ":")
        return "\(day)T\(time)\(fraction == 0 ? "" : "." + padded(fraction, 3))Z"
    }

    private static func padded(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    /// Milliseconds since 1970 of `2026-01-31T09:30:00.123Z`, of the same
    /// with an offset such as `+07:00`, or of a day alone, which starts at
    /// midnight UTC. A time without a zone is refused, since its instant is
    /// not known. Digits beyond the milliseconds a BSON date holds are
    /// dropped.
    static func milliseconds(_ text: String) -> Int64? {
        var scanner = DigitScanner(text)
        guard let year = scanner.number(4), scanner.skip("-"), let month = scanner.number(2), scanner.skip("-"),
              let day = scanner.number(2), (1...12).contains(month), (1...daysIn(month, of: year)).contains(day)
        else { return nil }
        let midnight = daysSince1970(year: year, month: month, day: day) * 86_400_000
        if scanner.isAtEnd { return midnight }

        guard scanner.skip("T") || scanner.skip("t") || scanner.skip(" "),
              let hour = scanner.number(2), scanner.skip(":"), let minute = scanner.number(2), scanner.skip(":"),
              let second = scanner.number(2), hour < 24, minute < 60, second < 60 else { return nil }
        var fraction: Int64 = 0
        if scanner.skip(".") {
            guard let digits = scanner.fraction() else { return nil }
            fraction = digits
        }
        guard let offset = offsetMinutes(&scanner), scanner.isAtEnd else { return nil }
        return midnight + ((hour * 60 + minute - offset) * 60 + second) * 1000 + fraction
    }

    private static func offsetMinutes(_ scanner: inout DigitScanner) -> Int64? {
        if scanner.skip("Z") || scanner.skip("z") { return 0 }
        let isWest = scanner.skip("-")
        guard isWest || scanner.skip("+"), let hours = scanner.number(2), hours < 24 else { return nil }
        _ = scanner.skip(":")
        guard let minutes = scanner.number(2), minutes < 60 else { return nil }
        return (hours * 60 + minutes) * (isWest ? -1 : 1)
    }

    private struct DigitScanner {
        private let bytes: [UInt8]
        private var index = 0

        init(_ text: String) { bytes = Array(text.utf8) }

        var isAtEnd: Bool { index == bytes.count }

        mutating func skip(_ character: Unicode.Scalar) -> Bool {
            guard index < bytes.count, bytes[index] == UInt8(ascii: character) else { return false }
            index += 1
            return true
        }

        /// Exactly `count` digits.
        mutating func number(_ count: Int) -> Int64? {
            var value: Int64 = 0
            for _ in 0..<count {
                guard let digit = digit() else { return nil }
                value = value * 10 + digit
            }
            return value
        }

        /// One digit or more after the decimal point, in thousandths.
        mutating func fraction() -> Int64? {
            guard var value = digit() else { return nil }
            var count = 1
            while let digit = digit() {
                if count < 3 { value = value * 10 + digit; count += 1 }
            }
            while count < 3 { value *= 10; count += 1 }
            return value
        }

        private mutating func digit() -> Int64? {
            guard index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else { return nil }
            index += 1
            return Int64(bytes[index - 1] - UInt8(ascii: "0"))
        }
    }

    private static func daysIn(_ month: Int64, of year: Int64) -> Int64 {
        switch month {
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = year % 400 == 0 || (year % 4 == 0 && year % 100 != 0)
            return isLeap ? 29 : 28
        default: return 31
        }
    }

    /// https://howardhinnant.github.io/date_algorithms.html#days_from_civil,
    /// for the years 0 to 9999.
    private static func daysSince1970(year: Int64, month: Int64, day: Int64) -> Int64 {
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
