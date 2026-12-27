import Foundation

/// Tree-shaped value for schema-less data (Mongo documents, Qdrant point
/// payloads) — deliberately separate from `BerryValue` (BerryDriverKit),
/// which is shaped for tabular cells, not nested documents
/// No information-losing coercion: unrecognized
/// shapes stay representable rather than being flattened or dropped.
public indirect enum BerryDocument: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case binary(Data)
    /// Mongo ObjectId (hex string) — kept distinct from a plain string so the
    /// grid/cell viewer can render it recognizably.
    case objectID(String)
    case date(Date)
    /// Qdrant point vector, or a Mongo field that happens to hold one.
    case vector([Float])
    case array([BerryDocument])
    /// Ordered key/value pairs — preserves field order for display, unlike
    /// `[String: BerryDocument]`.
    case object([(String, BerryDocument)])
    /// A MongoDB value of a type that has no case above.
    case bson(BSONValue)

    /// Calls itself for a value that holds others, and for no other value: a
    /// document of 200 levels has to fit on the stack of a task, also where
    /// each level is the scope of a script.
    public static func == (lhs: BerryDocument, rhs: BerryDocument) -> Bool {
        switch (lhs, rhs) {
        case let (.object(a), .object(b)):
            guard a.count == b.count else { return false }
            for index in a.indices {
                guard a[index].0 == b[index].0, a[index].1 == b[index].1 else { return false }
            }
            return true
        case let (.array(a), .array(b)):
            return a.count == b.count && isSame(a, b)
        case let (.bson(.code(a, scope: inA?)), .bson(.code(b, scope: inB?))):
            guard a == b else { return false }
            return inA == inB
        default:
            return isSameValue(lhs, rhs)
        }
    }

    /// Two lists of one length. Not inlined, and neither is the next one: that
    /// would add their variables to every level above.
    @inline(never)
    private static func isSame(_ a: [BerryDocument], _ b: [BerryDocument]) -> Bool {
        for index in a.indices where a[index] != b[index] { return false }
        return true
    }

    @inline(never)
    private static func isSameValue(_ lhs: BerryDocument, _ rhs: BerryDocument) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case let (.bool(a), .bool(b)): return a == b
        case let (.int(a), .int(b)): return a == b
        // Two documents that both hold NaN are the same document.
        case let (.double(a), .double(b)): return a == b || (a.isNaN && b.isNaN)
        case let (.string(a), .string(b)): return a == b
        case let (.binary(a), .binary(b)): return a == b
        case let (.objectID(a), .objectID(b)): return a == b
        case let (.date(a), .date(b)): return a == b
        case let (.vector(a), .vector(b)): return a == b
        case let (.bson(a), .bson(b)): return a == b
        default: return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .bool(let v): hasher.combine(1); hasher.combine(v)
        case .int(let v): hasher.combine(2); hasher.combine(v)
        case .double(let v): hasher.combine(3); hasher.combine(v.isNaN ? .nan : v)
        case .string(let v): hasher.combine(4); hasher.combine(v)
        case .binary(let v): hasher.combine(5); hasher.combine(v)
        case .objectID(let v): hasher.combine(6); hasher.combine(v)
        case .date(let v): hasher.combine(7); hasher.combine(v)
        case .vector(let v): hasher.combine(8); hasher.combine(v)
        case .array(let v): hasher.combine(9); hasher.combine(v)
        case .object(let v):
            hasher.combine(10)
            for (k, val) in v { hasher.combine(k); hasher.combine(val) }
        case .bson(let v): hasher.combine(11); hasher.combine(v)
        }
    }

    /// Field lookup for `.object` — nil for every other case (including
    /// missing keys), so callers can chain without pattern-matching each time.
    public subscript(field: String) -> BerryDocument? {
        guard case .object(let fields) = self else { return nil }
        return fields.first { $0.0 == field }?.1
    }

    /// The fields of `.object`; empty for every other case.
    public var fields: [(String, BerryDocument)] {
        if case .object(let fields) = self { fields } else { [] }
    }

    /// An `_id` for a new MongoDB document: the time in seconds and eight
    /// random bytes. The format has five random bytes that stay the same for
    /// a process and a counter in their place
    /// (https://www.mongodb.com/docs/manual/reference/bson-types/#objectid),
    /// which tell apart ids made in one second just as well.
    public static func newObjectID() -> BerryDocument {
        let seconds = UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970))
        let bytes = withUnsafeBytes(of: seconds.bigEndian, Array.init) + (0..<8).map { _ in UInt8.random(in: 0...255) }
        return .objectID(bytes.map { String(format: "%02x", $0) }.joined())
    }
}

extension BerryDocument {
    /// Plain-JSON round-trip (no Mongo/Qdrant extensions) — the common case
    /// for Qdrant payloads and REST bodies. Extended types (`.objectID`,
    /// `.vector`, `.binary`, `.date`, `.bson`) degrade to their JSON-safe
    /// representation and fields lose their order; `ExtendedJSON` is the text
    /// form that keeps both.
    public init(jsonObject: Any) {
        switch jsonObject {
        case is NSNull:
            self = .null
        case let v as NSNumber:
            // `JSONSerialization` bridges BOTH JSON booleans and JSON numbers
            // to `NSNumber` — for a literal `0`/`1`, Swift's `as? Bool` and
            // `as? Int` both succeed (a well-known NSNumber/Bool bridging
            // ambiguity), so checking `as? Bool` first — the naive order —
            // silently mistypes an integer `0`/`1` field (e.g. Mongo's
            // `$sort` direction) as a boolean. `objCType` is the reliable
            // signal: real JSON `true`/`false` decode as an ObjC `BOOL`
            // (`"c"`); real JSON numbers never do.
            if String(cString: v.objCType) == "c" {
                self = .bool(v.boolValue)
            } else if let i = v as? Int64 {
                self = .int(i)
            } else {
                self = .double(v.doubleValue)
            }
        case let v as String:
            self = .string(v)
        case let v as [Any]:
            self = .array(v.map { BerryDocument(jsonObject: $0) })
        case let v as [String: Any]:
            self = .object(v.map { ($0.key, BerryDocument(jsonObject: $0.value)) })
        default:
            self = .null
        }
    }

    /// Inverse of `init(jsonObject:)` — `Foundation.JSONSerialization`-compatible.
    ///
    /// JSON has no number for an infinity or NaN, and `JSONSerialization`
    /// raises an exception that Swift cannot catch. They are given as text.
    public var jsonObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .int(let v): return v
        case .double(let v): return v.isFinite ? v : DocumentValueType.text(of: self)
        case .string(let v): return v
        case .binary(let v): return v.base64EncodedString()
        case .objectID(let v): return v
        case .date(let v): return ISO8601DateFormatter().string(from: v)
        case .bson(.int64(let v)): return v
        case .bson(let v): return v.displayText
        case .vector(let v):
            return v.allSatisfy(\.isFinite) ? v.map { Double($0) } : v.map { BerryDocument.double(Double($0)).jsonObject }
        case .array(let v): return v.map(\.jsonObject)
        // Not uniqueKeysWithValues: `.object` deliberately tolerates
        // duplicate keys (ordered pairs, not a Dictionary) since BSON
        // permits them on the wire — collapsing here must not trap. Last
        // value wins, matching how a real Dictionary literal with repeated
        // keys would resolve.
        case .object(let v): return Dictionary(v.map { ($0.0, $0.1.jsonObject) }, uniquingKeysWith: { _, last in last })
        }
    }
}
