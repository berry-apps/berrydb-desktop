import BerryCore
import Foundation

/// Any JSON, to keep what a later version adds. `JSONSerialization` writes 0.1
/// back as 0.10000000000000001 (tried on macOS 27.3). It calls itself for
/// each level, so ask `JSONText.extent(of:)` before one is made of a text.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Decimal)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
    /// A number that `Decimal` does not hold, such as 1e400. It costs the
    /// entry it stands in, not the file.
    case unreadable

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let text = try? value.decode(String.self) {
            self = .string(text)
        } else if let object = try? value.decode([String: JSONValue].self) {
            self = .object(object)
        } else if let array = try? value.decode([JSONValue].self) {
            self = .array(array)
        } else if value.decodeNil() {
            self = .null
        } else if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? value.decode(Decimal.self), !number.isNaN {
            self = .number(number)
        } else {
            self = .unreadable
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null, .unreadable: try container.encodeNil()
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .string(let text): try container.encode(text)
        case .array(let array): try container.encode(array)
        case .object(let object): try container.encode(object)
        }
    }

    var object: [String: JSONValue]? {
        guard case .object(let object) = self else { return nil }
        return object
    }

    var isReadable: Bool {
        switch self {
        case .unreadable: false
        case .null, .bool, .number, .string: true
        case .array(let array): array.allSatisfy(\.isReadable)
        case .object(let object): object.values.allSatisfy(\.isReadable)
        }
    }

    /// With `replace` applied to every text in it, but not to the keys.
    public func replacingTexts(_ replace: (String) -> String) -> JSONValue {
        switch self {
        case .string(let text): .string(replace(text))
        case .array(let array): .array(array.map { $0.replacingTexts(replace) })
        case .object(let object): .object(object.mapValues { $0.replacingTexts(replace) })
        case .null, .bool, .number, .unreadable: self
        }
    }

    /// Empty for a text that is no object, or one that is deeper than a file
    /// can hold.
    ///
    /// - Parameter level: where the object stands in a file. An entry is in
    ///   the third level.
    static func object(in text: String?, level: Int = 3) -> [String: JSONValue] {
        guard let data = text.map({ Data($0.utf8) }), let extent = JSONText.extent(of: data),
              extent.levels + level - 1 <= AnnotationFile.deepest
        else { return [:] }
        return (try? JSONDecoder().decode([String: JSONValue].self, from: data)) ?? [:]
    }

    /// With sorted keys, so equal objects are equal texts. Nil for an empty one.
    static func text(of object: [String: JSONValue]) -> String? {
        guard !object.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(object)).map { String(decoding: $0, as: UTF8.self) }
    }
}
