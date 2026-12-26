import Foundation

/// The bytes of a key, field, member or value. Redis stores bytes, not text,
/// and two names that are no valid UTF-8 can read alike once they are decoded,
/// so nothing that is sent back to the server goes through a `String`.
public struct KeyValueBytes: Hashable, Sendable, ExpressibleByStringInterpolation {
    public let data: Data

    public init(_ data: Data) { self.data = data }
    public init(_ text: String) { data = Data(text.utf8) }
    public init(stringLiteral text: String) { self.init(text) }

    /// Nil when the bytes are not valid UTF-8. `String(data:encoding:)` leaves
    /// out a byte order mark, which would then be missing from what is saved.
    public var text: String? { String(validating: data, as: UTF8.self) }

    public var isText: Bool { text != nil }

    /// For a label: the text, with control characters as escapes, or every
    /// byte outside ASCII as an escape when the bytes are no text.
    public var display: String {
        guard let text else { return Self.escaped(data, quotes: false) }
        guard text.unicodeScalars.contains(where: Self.isControl) else { return text }
        return Self.escaped(text, quotes: false)
    }

    /// As an argument that `redis-cli` and the console read back as the same
    /// bytes: https://redis.io/docs/latest/develop/tools/cli/#string-quoting-and-escaping
    public var quoted: String {
        guard let text else { return "\"" + Self.escaped(data, quotes: true) + "\"" }
        let isPlain = !text.isEmpty && !text.unicodeScalars.contains { scalar in
            Self.isControl(scalar) || scalar.properties.isWhitespace || "\"'\\".unicodeScalars.contains(scalar)
        }
        return isPlain ? text : "\"" + Self.escaped(text, quotes: true) + "\""
    }

    /// Between quotes even where none are needed, to tell a value from a word.
    /// The end of one longer than `limit` is left out.
    public func inQuotes(upTo limit: Int) -> String {
        guard data.count <= limit else {
            return KeyValueBytes(Self.withoutCutCharacter(data.prefix(limit))).inQuotes(upTo: limit) + "… (\(data.count) bytes)"
        }
        return "\"" + (text.map { Self.escaped($0, quotes: true) } ?? Self.escaped(data, quotes: true)) + "\""
    }

    /// `quoted` for a preview, which has no room for a value of megabytes.
    public func quoted(upTo limit: Int) -> String {
        guard data.count > limit else { return quoted }
        return KeyValueBytes(Self.withoutCutCharacter(data.prefix(limit))).quoted + "… (\(data.count) bytes)"
    }

    /// `part` without the character that cutting the text after it broke, so
    /// that the first part of a text is a text.
    public static func withoutCutCharacter(_ part: Data) -> Data {
        guard String(validating: part, as: UTF8.self) == nil else { return part }
        for cut in 1...3 where part.count > cut {
            let shorter = part.dropLast(cut)
            if String(validating: shorter, as: UTF8.self) != nil { return Data(shorter) }
        }
        return part
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F..<0xA0).contains(scalar.value)
    }

    private static func escaped(_ text: String, quotes: Bool) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if isControl(scalar) || (quotes && (scalar == "\"" || scalar == "\\")) {
                result += escaped(Data(String(scalar).utf8), quotes: quotes)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func escaped(_ bytes: Data, quotes: Bool) -> String {
        var result = ""
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "\n"): result += "\\n"
            case UInt8(ascii: "\r"): result += "\\r"
            case UInt8(ascii: "\t"): result += "\\t"
            case UInt8(ascii: "\\"): result += "\\\\"
            case UInt8(ascii: "\"") where quotes: result += "\\\""
            case 0x20..<0x7F: result.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                let digits = String(byte, radix: 16)
                result += "\\x" + (digits.count == 1 ? "0" : "") + digits
            }
        }
        return result
    }
}

extension KeyValueBytes: Comparable {
    /// The order of the bytes, which is the one the server sorts by.
    public static func < (left: KeyValueBytes, right: KeyValueBytes) -> Bool {
        // Many times faster than `lexicographicallyPrecedes`, which matters
        // when a million keys are sorted.
        left.data.withUnsafeBytes { left in
            right.data.withUnsafeBytes { right in
                let shared = min(left.count, right.count)
                let order = shared == 0 ? 0 : memcmp(left.baseAddress!, right.baseAddress!, shared)
                return order == 0 ? left.count < right.count : order < 0
            }
        }
    }
}
