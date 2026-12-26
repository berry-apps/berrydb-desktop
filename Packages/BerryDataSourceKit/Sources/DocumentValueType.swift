import Foundation

/// The type of a value in a document, and how one of it is typed.
public enum DocumentValueType: Hashable, Sendable {
    case string, int32, int64, double, decimal128, boolean, date, objectID, null, object, array
    /// A type that is only written as Extended JSON.
    case other

    /// The types a person can choose for a field, in the order of a menu.
    /// JSON has one kind of numbers.
    public static func choices(for kind: DataSourceKind) -> [DocumentValueType] {
        kind == .document
            ? [.string, .int32, .int64, .double, .decimal128, .boolean, .date, .objectID, .null, .object, .array]
            : [.string, .double, .boolean, .null, .object, .array]
    }

    public init(of value: BerryDocument, kind: DataSourceKind) {
        self = switch value {
        case .null: .null
        case .bool: .boolean
        case .int where kind != .document: .double
        case .int(let int): Int32(exactly: int) != nil ? .int32 : .int64
        case .double: .double
        case .string: .string
        case .objectID: .objectID
        case .date, .bson(.distantDate): .date
        case .array: .array
        case .object: .object
        case .bson(.int64): .int64
        case .bson(.decimal128): .decimal128
        case .binary, .vector, .bson: .other
        }
    }

    /// The names of MongoDB, which are the same in every language, or those
    /// of JSON.
    public static func title(of value: BerryDocument, kind: DataSourceKind) -> String {
        let type = DocumentValueType(of: value, kind: kind)
        guard type == .other else { return type.title(for: kind) }
        switch value {
        case .vector: return "Vector"
        case .bson(.binary(subtype: 4, _)): return "UUID"
        case .bson(.regularExpression): return "Regex"
        case .bson(.timestamp): return "Timestamp"
        case .bson(.code): return "Code"
        case .bson(.symbol): return "Symbol"
        case .bson(.dbPointer): return "DBPointer"
        case .bson(.undefined): return "Undefined"
        case .bson(.minKey): return "MinKey"
        case .bson(.maxKey): return "MaxKey"
        default: return "Binary"
        }
    }

    public func title(for kind: DataSourceKind) -> String {
        switch self {
        case .string: "String"
        case .int32: "Int32"
        case .int64: "Int64"
        case .double: kind == .document ? "Double" : "Number"
        case .decimal128: "Decimal128"
        case .boolean: "Boolean"
        case .date: "Date"
        case .objectID: "ObjectId"
        case .null: "Null"
        case .object: "Object"
        case .array: "Array"
        case .other: "Extended JSON"
        }
    }

    /// The value of a new field.
    public func newValue(for kind: DataSourceKind) -> BerryDocument {
        switch self {
        case .string: .string("")
        case .int32: .int(0)
        case .int64: .int64(0)
        case .double: kind == .document ? .double(0) : .int(0)
        case .decimal128: value(of: "0", kind: kind) ?? .null
        case .boolean: .bool(false)
        case .date: .date(milliseconds: Date().wholeMilliseconds)
        case .objectID: .newObjectID()
        case .null, .other: .null
        case .object: .object([])
        case .array: .array([])
        }
    }

    // MARK: Text

    /// `value` as it is typed.
    public static func text(of value: BerryDocument) -> String {
        switch value {
        case .string(let text): text
        case .int(let int), .bson(.int64(let int)): String(int)
        case .double(let double): self.text(of: double)
        case .bson(.decimal128(let decimal)): decimal.description
        case .bool(let bool): bool ? "true" : "false"
        case .objectID(let hex): hex
        case .date(let date): ISODate.text(date) ?? ExtendedJSON.text(value)
        default: ExtendedJSON.text(value)
        }
    }

    private static func text(of double: Double) -> String {
        if double.isNaN { return "NaN" }
        if double.isInfinite { return double < 0 ? "-Infinity" : "Infinity" }
        return String(double)
    }

    /// The value `text` stands for as one of this type; nil when it is none,
    /// such as a number that is too large for the type.
    public func value(of text: String, kind: DataSourceKind) -> BerryDocument? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .string: return .string(text)
        case .boolean:
            guard trimmed == "true" || trimmed == "false" else { return nil }
            return .bool(trimmed == "true")
        case .null: return trimmed == "null" ? .null : nil
        case .double where kind != .document:
            guard let number = try? ExtendedJSON.read(trimmed, as: .plainJSON), DocumentValueType(of: number, kind: kind) == .double
            else { return nil }
            return number
        case .object, .array, .other:
            let input: ExtendedJSON.Input = kind == .document ? .document : .plainJSON
            guard let value = try? ExtendedJSON.read(trimmed, as: input), DocumentValueType(of: value, kind: kind) == self
            else { return nil }
            return value
        case .int32, .int64, .double, .decimal128, .date, .objectID:
            // A date outside the years 0 to 9999 has no other text.
            if trimmed.hasPrefix("{") {
                let value = try? ExtendedJSON.read(trimmed, as: .document)
                return value.flatMap { DocumentValueType(of: $0, kind: kind) == self ? $0 : nil }
            }
            guard let marker else { return nil }
            return try? ExtendedJSON.value(of: marker, .string(trimmed))
        }
    }

    private var marker: String? {
        switch self {
        case .int32: "$numberInt"
        case .int64: "$numberLong"
        case .double: "$numberDouble"
        case .decimal128: "$numberDecimal"
        case .date: "$date"
        case .objectID: "$oid"
        case .string, .boolean, .null, .object, .array, .other: nil
        }
    }

    /// How a value of this type is written, for a text that is none.
    public var example: String {
        switch self {
        case .int32, .int64: "42"
        case .double: "1.5"
        case .decimal128: "19.99"
        case .boolean: "true"
        case .date: "2026-01-31T09:30:00Z"
        case .objectID: "56e1fc72e0c917e9c4714161"
        case .null: "null"
        case .array: "[1, 2]"
        case .string, .object, .other: "{\"a\": 1}"
        }
    }

    // MARK: Another type

    /// `value` as one of this type. Nil when it would become another value,
    /// such as 2.5 as a whole number. Null takes the place of any value, and
    /// any type that of null.
    public func converted(_ value: BerryDocument, kind: DataSourceKind) -> BerryDocument? {
        let current = DocumentValueType(of: value, kind: kind)
        if self == current { return value }
        if self == .null { return .null }
        if current == .null { return newValue(for: kind) }
        switch current {
        case .object, .array, .other: return nil
        default: break
        }
        if self == .object || self == .array || self == .other { return nil }
        var text = Self.text(of: value)
        // No text of another type is longer.
        if self != .string, text.utf8.count > 100 { return nil }
        // 5.0 is a whole number, which is not written with a point.
        if self == .int32 || self == .int64, case .double(let double) = value {
            guard let int = Int64(exactly: double) else { return nil }
            text = String(int)
        }
        guard let new = self.value(of: text, kind: kind) else { return nil }
        guard isNumber else { return new }
        return Self.isSameNumber(text, Self.text(of: new)) ? new : nil
    }

    private var isNumber: Bool {
        switch self {
        case .int32, .int64, .double, .decimal128: true
        default: false
        }
    }

    private static func isSameNumber(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        let locale = Locale(identifier: "en_US_POSIX")
        guard let one = Decimal(string: one, locale: locale), let other = Decimal(string: other, locale: locale) else { return false }
        return one == other
    }
}
