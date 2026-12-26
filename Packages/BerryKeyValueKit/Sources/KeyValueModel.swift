import Foundation

/// Redis/Valkey's type tags (`TYPE` command) — schemaless key space, so this
/// is the closest thing to a "kind" a key has.
public enum KeyValueType: Sendable, Hashable {
    case string, hash, list, set, sortedSet, stream, none
    /// A type that a module of the server adds, by the name it has there.
    case other(String)
    /// The server refused to say it for this key.
    case unknown

    public var name: String {
        switch self {
        case .string: "string"
        case .hash: "hash"
        case .list: "list"
        case .set: "set"
        case .sortedSet: "sortedSet"
        case .stream: "stream"
        case .none: "none"
        case .other(let name): name
        case .unknown: "?"
        }
    }
}

/// One `SCAN` result row — key + its type, so the browser can pick a value
/// viewer before fetching the value itself.
public struct KeyValueEntry: Sendable, Equatable {
    public let key: KeyValueBytes
    public let type: KeyValueType

    public init(key: KeyValueBytes, type: KeyValueType) {
        self.key = key
        self.type = type
    }
}

/// One page of a cursor-paginated `SCAN` (never `KEYS`).
public struct KeyValueScanPage: Sendable, Equatable {
    public let entries: [KeyValueEntry]
    /// `nil` cursor means the scan is complete — matches Redis's own SCAN
    /// convention (cursor "0" signals completion; the driver translates that
    /// to nil so callers never special-case the sentinel string).
    public let nextCursor: String?

    public init(entries: [KeyValueEntry], nextCursor: String?) {
        self.entries = entries
        self.nextCursor = nextCursor
    }
}

/// One member of a sorted set (`ZRANGE ... WITHSCORES`).
public struct SortedSetMember: Sendable, Equatable {
    public let member: KeyValueBytes
    public let score: Double

    public init(member: KeyValueBytes, score: Double) {
        self.member = member
        self.score = score
    }
}

/// One field of a hash or of a stream entry. A list of them, not a
/// dictionary: a stream entry can hold a field twice.
public struct KeyValueField: Sendable, Equatable {
    public let name: KeyValueBytes
    public let value: KeyValueBytes

    public init(name: KeyValueBytes, value: KeyValueBytes) {
        self.name = name
        self.value = value
    }
}

/// One stream entry (`XRANGE`) — an append-only log record.
public struct KeyValueStreamEntry: Sendable, Equatable {
    public let id: String
    public let fields: [KeyValueField]

    public init(id: String, fields: [KeyValueField]) {
        self.id = id
        self.fields = fields
    }
}

/// A key's value, typed per Redis/Valkey's own data model — deliberately
/// separate from `BerryValue` (BerryDriverKit), which is built for SQL cells,
/// not Redis's small closed set of container types.
public enum KeyValueValue: Sendable, Equatable {
    /// The key does not exist (`GET` returned nil / `TYPE` returned "none").
    case none
    case string(KeyValueBytes)
    case hash([KeyValueField])
    case list([KeyValueBytes])
    case set([KeyValueBytes])
    case sortedSet([SortedSetMember])
    case stream([KeyValueStreamEntry])
    /// The key is there, and its value has a type that only a module reads.
    case other(type: String)
}

/// One part of a key's value. A collection comes in parts, and so does a
/// string too long to be loaded without asking.
public struct KeyValuePage: Sendable, Equatable {
    public let value: KeyValueValue
    /// All members of the collection, or all bytes of the string.
    public let total: Int?
    /// Asks for the next part; nil when this is the last one. What follows the
    /// first part of a string is the whole string, read at once, since parts
    /// read at different times need not fit together.
    public let next: String?
    /// Until the key expires; nil when it does not.
    public let timeLeft: TimeInterval?

    public init(value: KeyValueValue, total: Int? = nil, next: String? = nil, timeLeft: TimeInterval? = nil) {
        self.value = value
        self.total = total
        self.next = next
        self.timeLeft = timeLeft
    }
}

/// A single write, always previewed before it runs (mirrors
/// `DataSourceChangeSet`), one field, member or element at a time.
///
/// A case that carries `expected` changes what was read before. The write is
/// refused with `KeyValueWriteError.valueChanged` when the server holds
/// something else by then.
public enum KeyValueChangeSet: Sendable, Equatable {
    /// A new string. Refused with `KeyValueWriteError.keyExists` where a key
    /// of that name exists, whatever its type.
    case create(key: KeyValueBytes, value: KeyValueBytes, ttl: TimeInterval?)
    /// Keeps the time the key has left.
    case stringReplace(key: KeyValueBytes, value: KeyValueBytes, expected: KeyValueBytes)
    case delete(key: KeyValueBytes)
    /// Refused with `KeyValueWriteError.keyMissing` where the key is gone, as
    /// are the next two.
    case expire(key: KeyValueBytes, ttl: TimeInterval)
    case expireAt(key: KeyValueBytes, date: Date)
    case persist(key: KeyValueBytes)
    /// A new field. Refused with `KeyValueWriteError.memberExists` where the
    /// hash has one of that name, which need not be among the loaded ones.
    /// This and the other cases that add something are refused with
    /// `KeyValueWriteError.keyMissing` where the key is gone.
    case hashFieldSet(key: KeyValueBytes, field: KeyValueBytes, value: KeyValueBytes)
    /// Keeps the time the field has left, where the server knows one.
    case hashFieldReplace(key: KeyValueBytes, field: KeyValueBytes, value: KeyValueBytes, expected: KeyValueBytes)
    case hashFieldDelete(key: KeyValueBytes, field: KeyValueBytes)
    case listPush(key: KeyValueBytes, value: KeyValueBytes, end: ListEnd)
    /// Removes the element at `index`, which must still be `value`;
    /// otherwise refused with `KeyValueWriteError.listChanged`.
    case listRemove(key: KeyValueBytes, index: Int, value: KeyValueBytes)
    case setAdd(key: KeyValueBytes, member: KeyValueBytes)
    case setRemove(key: KeyValueBytes, member: KeyValueBytes)
    /// A new member, as `hashFieldSet` is a new field.
    case sortedSetAdd(key: KeyValueBytes, member: KeyValueBytes, score: Double)
    case sortedSetScore(key: KeyValueBytes, member: KeyValueBytes, score: Double, expected: Double)
    case sortedSetRemove(key: KeyValueBytes, member: KeyValueBytes)
    /// `XADD key * field value`: a single field and value per append.
    case streamAdd(key: KeyValueBytes, field: KeyValueBytes, value: KeyValueBytes)
}

/// Which end of a list to push a new element onto (`LPUSH`/`RPUSH`).
public enum ListEnd: String, Sendable, Equatable {
    case head, tail
}

/// Why a write that would have changed something else was not made.
public enum KeyValueWriteError: Error, Equatable {
    case keyExists(KeyValueBytes)
    case memberExists(KeyValueBytes)
    case keyMissing
    case listChanged
    /// What the server holds now; nil when it is gone or of another type.
    case valueChanged(now: KeyValueBytes?)
}
