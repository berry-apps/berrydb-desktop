import Foundation

/// A BSON value `BerryDocument` has no plain case for. Reading one as the
/// nearest plain case would write it back as another type.
public enum BSONValue: Sendable, Hashable {
    /// A 64-bit integer small enough for 32 bits. Larger ones are
    /// `BerryDocument.int`, which is written with the width it needs.
    case int64(Int64)
    case decimal128(Decimal128)
    /// Bytes of any subtype but the generic one, which is
    /// `BerryDocument.binary`.
    case binary(subtype: UInt8, Data)
    /// A time in milliseconds since 1970 too far away for `Date`, a
    /// floating-point number, to hold exactly.
    case distantDate(milliseconds: Int64)
    case regularExpression(pattern: String, options: String)
    case timestamp(seconds: UInt32, increment: UInt32)
    case code(String, scope: BerryDocument?)
    case symbol(String)
    /// `id` is the ObjectId in hexadecimal.
    case dbPointer(namespace: String, id: String)
    case undefined
    case minKey
    case maxKey

    /// One line for a grid cell.
    public var displayText: String {
        switch self {
        case .int64(let value): return String(value)
        case .decimal128(let value): return value.description
        case .regularExpression(let pattern, let options): return "/\(pattern)/\(options)"
        case .code(let text, scope: nil), .symbol(let text): return text
        case .binary(let subtype, let bytes):
            return BerryDocument.uuid(subtype: subtype, bytes)?.uuidString.lowercased() ?? Self.hexPreview(bytes)
        case .distantDate, .timestamp, .code, .dbPointer, .undefined, .minKey, .maxKey:
            return ExtendedJSON.text(.bson(self))
        }
    }

    public static func hexPreview(_ bytes: Data) -> String {
        "0x" + bytes.prefix(8).map { String(format: "%02x", $0) }.joined() + (bytes.count > 8 ? "…" : "")
    }
}

extension BerryDocument {
    /// The integer of either width.
    public var integer: Int64? {
        switch self {
        case .int(let value), .bson(.int64(let value)): return value
        default: return nil
        }
    }

    /// A 64-bit integer, whatever its size.
    public static func int64(_ value: Int64) -> BerryDocument {
        Int32(exactly: value) == nil ? .int(value) : .bson(.int64(value))
    }

    public static func date(milliseconds: Int64) -> BerryDocument {
        let date = Date(timeIntervalSince1970: Double(milliseconds) / 1000)
        return date.wholeMilliseconds == milliseconds ? .date(date) : .bson(.distantDate(milliseconds: milliseconds))
    }

    /// Bytes of a BSON binary field. A float32 vector, subtype 9 with the
    /// element type 0x27 and no padding, becomes `.vector`
    /// (https://github.com/mongodb/specifications/blob/master/source/bson-binary-vector/bson-binary-vector.md).
    public static func binary(subtype: UInt8, _ bytes: Data) -> BerryDocument {
        if subtype == 0 { return .binary(bytes) }
        let header = [UInt8](bytes.prefix(2))
        guard subtype == vectorSubtype, bytes.count > 2, bytes.count % 4 == 2, header == [float32Element, 0] else {
            return .bson(.binary(subtype: subtype, bytes))
        }
        return .vector(bytes.dropFirst(2).withUnsafeBytes { raw in
            (0..<raw.count / 4).map { index in
                Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
            }
        })
    }

    /// The subtype and bytes a binary value is stored as; nil for any other
    /// value.
    public var binaryParts: (subtype: UInt8, bytes: Data)? {
        switch self {
        case .binary(let bytes): return (0, bytes)
        case .bson(.binary(let subtype, let bytes)): return (subtype, bytes)
        case .vector(let floats):
            var bytes = Data([Self.float32Element, 0])
            for float in floats { withUnsafeBytes(of: float.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
            return (Self.vectorSubtype, bytes)
        default: return nil
        }
    }

    private static let vectorSubtype: UInt8 = 9
    private static let float32Element: UInt8 = 0x27

    static func uuid(subtype: UInt8, _ bytes: Data) -> UUID? {
        guard subtype == 4, bytes.count == 16 else { return nil }
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

extension Date {
    /// Milliseconds since 1970, the precision of a BSON date.
    public var wholeMilliseconds: Int64 {
        let milliseconds = (timeIntervalSince1970 * 1000).rounded()
        return Int64(exactly: milliseconds) ?? (milliseconds < 0 ? .min : .max)
    }
}
