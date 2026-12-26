import Foundation

/// A reply as the server gave it: a missing value differs from an empty one,
/// and lists keep their nesting.
public indirect enum KeyValueReply: Sendable, Equatable {
    public struct Pair: Sendable, Equatable {
        public let key: KeyValueReply
        public let value: KeyValueReply

        public init(key: KeyValueReply, value: KeyValueReply) {
            self.key = key
            self.value = value
        }
    }

    case null
    /// A short answer such as `OK`, which is no value.
    case status(String)
    case error(String)
    case integer(Int64)
    case double(Double)
    case bool(Bool)
    case bytes(KeyValueBytes)
    case list([KeyValueReply])
    case set([KeyValueReply])
    case map([Pair])

    /// What a single value is as bytes; nil for a list, an error and a
    /// missing value.
    public var bytes: KeyValueBytes? {
        switch self {
        case .bytes(let bytes): bytes
        case .status(let text): KeyValueBytes(text)
        case .integer(let number): KeyValueBytes(String(number))
        case .double(let number): KeyValueBytes(String(number))
        case .bool(let flag): KeyValueBytes(flag ? "1" : "0")
        case .null, .error, .list, .set, .map: nil
        }
    }

    public var text: String? { bytes?.text }

    public var number: Double? {
        switch self {
        case .integer(let number): Double(number)
        case .double(let number): number
        default: text.flatMap(Double.init)
        }
    }

    public var integer: Int? {
        if case .integer(let number) = self { return Int(number) }
        return text.flatMap(Int.init)
    }

    /// The elements of a list or set, and the keys and values of a map in
    /// turn, which is how the same reply reads in the older protocol.
    public var items: [KeyValueReply] {
        switch self {
        case .list(let items), .set(let items): items
        case .map(let pairs): pairs.flatMap { [$0.key, $0.value] }
        default: []
        }
    }
}

/// An error the server answered with, in its own words.
public struct KeyValueServerError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }

    public init(message: String) { self.message = message }
}

public enum KeyValueConnectionError: LocalizedError, Equatable {
    case lost
    /// The server did not answer in time. The client has closed the
    /// connection, and whether the command ran is not known.
    case noAnswer

    public var errorDescription: String? {
        switch self {
        case .lost: "Connection lost."
        case .noAnswer: "The server did not answer in time."
        }
    }
}
