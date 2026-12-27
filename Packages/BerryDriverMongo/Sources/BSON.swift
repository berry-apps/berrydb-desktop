import BerryDataSourceKit
import Foundation

/// Pure BSON binary <-> `BerryDocument` codec — no networking
/// Hand-rolled per the BSON
/// spec (bsonspec.org); encode/decode verified against MongoDB's own
/// `bson-corpus` conformance vectors (`BSONTests`) rather than derived by
/// hand, same "verify against a real vector" discipline as `SigV4Signer`
///
///
/// Every type decodes to a value that encodes to the same bytes: a document
/// read from the server is written back by an edit of one of its fields or by
/// the restore of a backup. Types with no plain `BerryDocument` case are a
/// `BSONValue`.
enum BSON {
    private enum TypeByte {
        static let double: UInt8 = 0x01
        static let string: UInt8 = 0x02
        static let document: UInt8 = 0x03
        static let array: UInt8 = 0x04
        static let binary: UInt8 = 0x05
        static let undefinedDeprecated: UInt8 = 0x06
        static let objectID: UInt8 = 0x07
        static let bool: UInt8 = 0x08
        static let datetime: UInt8 = 0x09
        static let null: UInt8 = 0x0A
        static let regex: UInt8 = 0x0B
        static let dbPointerDeprecated: UInt8 = 0x0C
        static let jsCode: UInt8 = 0x0D
        static let symbolDeprecated: UInt8 = 0x0E
        static let jsCodeWithScope: UInt8 = 0x0F
        static let int32: UInt8 = 0x10
        static let timestamp: UInt8 = 0x11
        static let int64: UInt8 = 0x12
        static let decimal128: UInt8 = 0x13
        static let minKey: UInt8 = 0xFF
        static let maxKey: UInt8 = 0x7F
    }

    enum BSONError: Error, LocalizedError {
        case truncated(String)
        case tooDeep

        var errorDescription: String? {
            switch self {
            case .truncated(let where_):
                return "Truncated or malformed BSON while reading \(where_)"
            case .tooDeep:
                return "The document is nested in more than \(maximumDepth) levels"
            }
        }
    }

    // MARK: - Encode

    /// `doc` MUST be `.object` — BSON documents are always field lists; a
    /// non-object top level encodes as an empty document (defensive, should
    /// never happen given how callers build command bodies).
    static func encode(_ doc: BerryDocument) -> Data {
        guard case .object(let fields) = doc else { return encodeDocument([]) }
        return encodeDocument(fields)
    }

    static func encodeDocument(_ fields: [(String, BerryDocument)]) -> Data {
        var body = Data()
        for (name, value) in fields {
            encodeElement(name: name, value: value, into: &body)
        }
        body.append(0)
        var out = Data(capacity: body.count + 4)
        out.append(int32LE(Int32(body.count + 4)))
        out.append(body)
        return out
    }

    /// Calls itself for a value that holds others, and for no other value, as
    /// `decodeDocumentFields` does.
    private static func encodeElement(name: String, value: BerryDocument, into data: inout Data) {
        switch value {
        case .array(let items):
            data.append(TypeByte.array)
            appendCString(name, &data)
            data.append(encodeDocument(items.enumerated().map { (String($0.offset), $0.element) }))
        case .object(let fields):
            data.append(TypeByte.document)
            appendCString(name, &data)
            data.append(encodeDocument(fields))
        case .bson(.code(let code, let scope?)):
            data.append(TypeByte.jsCodeWithScope)
            appendCString(name, &data)
            let scope = encode(scope)
            data.append(int32LE(Int32(code.utf8.count + scope.count + 9)))
            appendBSONString(code, &data)
            data.append(scope)
        default:
            encodeValue(name: name, value: value, into: &data)
        }
    }

    /// Not inlined, which would add its variables to every level above.
    @inline(never)
    private static func encodeValue(name: String, value: BerryDocument, into data: inout Data) {
        switch value {
        case .null:
            data.append(TypeByte.null)
            appendCString(name, &data)
        case .bool(let b):
            data.append(TypeByte.bool)
            appendCString(name, &data)
            data.append(b ? 1 : 0)
        case .int(let i):
            if let i32 = Int32(exactly: i) {
                data.append(TypeByte.int32)
                appendCString(name, &data)
                data.append(int32LE(i32))
            } else {
                data.append(TypeByte.int64)
                appendCString(name, &data)
                data.append(int64LE(i))
            }
        case .double(let d):
            data.append(TypeByte.double)
            appendCString(name, &data)
            data.append(uint64LE(d.bitPattern))
        case .string(let s):
            data.append(TypeByte.string)
            appendCString(name, &data)
            appendBSONString(s, &data)
        case .binary(let bytes):
            encodeBinary(name: name, subtype: 0, bytes, into: &data)
        case .objectID(let hex):
            data.append(TypeByte.objectID)
            appendCString(name, &data)
            data.append(objectIDBytes(hex))
        case .date(let date):
            data.append(TypeByte.datetime)
            appendCString(name, &data)
            data.append(int64LE(date.wholeMilliseconds))
        case .vector:
            guard let (subtype, bytes) = value.binaryParts else { return }
            encodeBinary(name: name, subtype: subtype, bytes, into: &data)
        case .bson(let value):
            encodeValue(name: name, value: value, into: &data)
        case .array, .object:
            break // written by `encodeElement`
        }
    }

    private static func encodeValue(name: String, value: BSONValue, into data: inout Data) {
        func header(_ type: UInt8) {
            data.append(type)
            appendCString(name, &data)
        }
        switch value {
        case .int64(let value):
            header(TypeByte.int64)
            data.append(int64LE(value))
        case .decimal128(let value):
            header(TypeByte.decimal128)
            data.append(uint64LE(value.low))
            data.append(uint64LE(value.high))
        case .binary(let subtype, let bytes):
            encodeBinary(name: name, subtype: subtype, bytes, into: &data)
        case .distantDate(let milliseconds):
            header(TypeByte.datetime)
            data.append(int64LE(milliseconds))
        case .regularExpression(let pattern, let options):
            header(TypeByte.regex)
            appendCString(pattern, &data)
            appendCString(options, &data)
        case .timestamp(let seconds, let increment):
            header(TypeByte.timestamp)
            data.append(uint32LE(increment))
            data.append(uint32LE(seconds))
        case .code(let code, _): // one with a scope is written by `encodeElement`
            header(TypeByte.jsCode)
            appendBSONString(code, &data)
        case .symbol(let text):
            header(TypeByte.symbolDeprecated)
            appendBSONString(text, &data)
        case .dbPointer(let namespace, let id):
            header(TypeByte.dbPointerDeprecated)
            appendBSONString(namespace, &data)
            data.append(objectIDBytes(id))
        case .undefined: header(TypeByte.undefinedDeprecated)
        case .minKey: header(TypeByte.minKey)
        case .maxKey: header(TypeByte.maxKey)
        }
    }

    /// The old generic subtype, 2, repeats the length inside the payload
    /// (https://bsonspec.org/spec.html); `decodeValue` strips it, so that the
    /// bytes are the same ones Extended JSON holds.
    private static func encodeBinary(name: String, subtype: UInt8, _ bytes: Data, into data: inout Data) {
        data.append(TypeByte.binary)
        appendCString(name, &data)
        let isOldGeneric = subtype == oldGenericSubtype
        data.append(int32LE(Int32(bytes.count + (isOldGeneric ? 4 : 0))))
        data.append(subtype)
        if isOldGeneric { data.append(int32LE(Int32(bytes.count))) }
        data.append(bytes)
    }

    private static let oldGenericSubtype: UInt8 = 2

    private static func appendCString(_ s: String, _ data: inout Data) {
        data.append(contentsOf: Array(s.utf8))
        data.append(0)
    }

    private static func appendBSONString(_ s: String, _ data: inout Data) {
        let bytes = Array(s.utf8)
        data.append(int32LE(Int32(bytes.count + 1)))
        data.append(contentsOf: bytes)
        data.append(0)
    }

    /// Malformed/short hex (not a real 24-char ObjectId hex string) zero-pads
    /// rather than throwing — best-effort, matches `BerryDocument`'s
    /// no-information-losing-but-no-hard-crash-either philosophy for edge
    /// inputs the UI wouldn't normally construct.
    private static func objectIDBytes(_ hex: String) -> Data {
        var bytes = [UInt8]()
        bytes.reserveCapacity(12)
        let chars = Array(hex)
        var i = 0
        while i + 2 <= chars.count, bytes.count < 12 {
            if let b = UInt8(String(chars[i..<i + 2]), radix: 16) { bytes.append(b) }
            i += 2
        }
        while bytes.count < 12 { bytes.append(0) }
        return Data(bytes)
    }

    static func int32LE(_ v: Int32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func uint32LE(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func int64LE(_ v: Int64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func uint64LE(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    // MARK: - Decode

    /// The documented limit of a stored document is 100 levels
    /// (https://www.mongodb.com/docs/manual/reference/limits/#mongodb-limit-Nested-Depth-for-BSON-Documents).
    /// A reply puts a few more around it, and the server itself reads up to
    /// 200 (`kDefaultMaxAllowableDepth` in
    /// https://github.com/mongodb/mongo/blob/v8.0/src/mongo/bson/bson_depth.h).
    static let maximumDepth = 200

    static func decode(_ data: Data) throws -> BerryDocument {
        let bytes = [UInt8](data)
        var offset = 0
        return try decodeDocument(bytes, at: &offset)
    }

    /// Decodes one BSON document starting at `offset`, advancing `offset`
    /// past it — used both by `decode(_:)` and by `MongoOpMsg` to pull a
    /// document out of a larger OP_MSG section without knowing its length in
    /// advance (BSON documents are self-length-prefixed).
    static func decodeDocument(_ bytes: [UInt8], at offset: inout Int) throws -> BerryDocument {
        .object(try decodeDocumentFields(bytes, &offset, depth: 1))
    }

    /// Calls itself for a value that holds others, and for no other value:
    /// 200 levels have to fit on the stack of a task, which has 512 KB.
    private static func decodeDocumentFields(
        _ bytes: [UInt8], _ offset: inout Int, depth: Int
    ) throws -> [(String, BerryDocument)] {
        guard depth <= maximumDepth else { throw BSONError.tooDeep }
        let start = offset
        let length = try readInt32(bytes, &offset)
        guard length >= 5, start + Int(length) <= bytes.count else {
            throw BSONError.truncated("document length")
        }
        let end = start + Int(length)
        var fields: [(String, BerryDocument)] = []
        while offset < end - 1 {
            let type = bytes[offset]
            offset += 1
            let name = try readCString(bytes, &offset)
            let value: BerryDocument
            switch type {
            case TypeByte.document:
                value = .object(try decodeDocumentFields(bytes, &offset, depth: depth + 1))
            case TypeByte.array:
                value = .array(try decodeDocumentFields(bytes, &offset, depth: depth + 1).map(\.1))
            case TypeByte.jsCodeWithScope:
                _ = try readInt32(bytes, &offset) // the length of the two parts that follow
                let code = try readBSONString(bytes, &offset)
                let scope = try decodeDocumentFields(bytes, &offset, depth: depth + 1)
                value = .bson(.code(code, scope: .object(scope)))
            default:
                value = try decodeValue(type: type, bytes, &offset)
            }
            // The last byte of the document is its end.
            guard offset < end else { throw BSONError.truncated("element") }
            fields.append((name, value))
        }
        offset = end // trust the length field; skips the trailing 0x00 terminator
        return fields
    }

    /// Not inlined, which would add its variables to every level above.
    @inline(never)
    private static func decodeValue(type: UInt8, _ bytes: [UInt8], _ offset: inout Int) throws -> BerryDocument {
        switch type {
        case TypeByte.double:
            return .double(Double(bitPattern: try readUInt64(bytes, &offset)))
        case TypeByte.string:
            return .string(try readBSONString(bytes, &offset))
        case TypeByte.binary:
            let len = try readInt32(bytes, &offset)
            guard len >= 0, offset + Int(len) + 1 <= bytes.count else { throw BSONError.truncated("binary") }
            let subtype = bytes[offset]
            offset += 1
            let payload = Data(bytes[offset..<offset + Int(len)])
            offset += Int(len)
            return .binary(subtype: subtype, subtype == oldGenericSubtype ? Data(payload.dropFirst(4)) : payload)
        case TypeByte.undefinedDeprecated:
            return .bson(.undefined)
        case TypeByte.objectID:
            return .objectID(try readObjectID(bytes, &offset))
        case TypeByte.bool:
            guard offset < bytes.count else { throw BSONError.truncated("bool") }
            let b = bytes[offset]
            offset += 1
            return .bool(b != 0)
        case TypeByte.datetime:
            return .date(milliseconds: try readInt64(bytes, &offset))
        case TypeByte.null:
            return .null
        case TypeByte.regex:
            let pattern = try readCString(bytes, &offset)
            let options = try readCString(bytes, &offset)
            return .bson(.regularExpression(pattern: pattern, options: options))
        case TypeByte.dbPointerDeprecated:
            let namespace = try readBSONString(bytes, &offset)
            return .bson(.dbPointer(namespace: namespace, id: try readObjectID(bytes, &offset)))
        case TypeByte.jsCode:
            return .bson(.code(try readBSONString(bytes, &offset), scope: nil))
        case TypeByte.symbolDeprecated:
            return .bson(.symbol(try readBSONString(bytes, &offset)))
        case TypeByte.int32:
            return .int(Int64(try readInt32(bytes, &offset)))
        case TypeByte.timestamp:
            let increment = try readUInt32(bytes, &offset)
            return .bson(.timestamp(seconds: try readUInt32(bytes, &offset), increment: increment))
        case TypeByte.int64:
            return .int64(try readInt64(bytes, &offset))
        case TypeByte.decimal128:
            let low = try readUInt64(bytes, &offset)
            return .bson(.decimal128(Decimal128(high: try readUInt64(bytes, &offset), low: low)))
        case TypeByte.minKey:
            return .bson(.minKey)
        case TypeByte.maxKey:
            return .bson(.maxKey)
        default:
            throw BSONError.truncated("unsupported BSON type 0x\(String(format: "%02x", type))")
        }
    }

    private static func readObjectID(_ bytes: [UInt8], _ offset: inout Int) throws -> String {
        guard offset + 12 <= bytes.count else { throw BSONError.truncated("objectId") }
        defer { offset += 12 }
        return bytes[offset..<offset + 12].map { String(format: "%02x", $0) }.joined()
    }

    static func readCString(_ bytes: [UInt8], _ offset: inout Int) throws -> String {
        var end = offset
        while end < bytes.count, bytes[end] != 0 { end += 1 }
        guard end < bytes.count else { throw BSONError.truncated("cstring") }
        let s = String(decoding: bytes[offset..<end], as: UTF8.self)
        offset = end + 1
        return s
    }

    private static func readBSONString(_ bytes: [UInt8], _ offset: inout Int) throws -> String {
        let length = try readInt32(bytes, &offset)
        guard length >= 1, offset + Int(length) <= bytes.count else { throw BSONError.truncated("string") }
        let s = String(decoding: bytes[offset..<offset + Int(length) - 1], as: UTF8.self)
        offset += Int(length)
        return s
    }

    static func readInt32(_ bytes: [UInt8], _ offset: inout Int) throws -> Int32 {
        Int32(bitPattern: try readUInt32(bytes, &offset))
    }

    static func readUInt32(_ bytes: [UInt8], _ offset: inout Int) throws -> UInt32 {
        guard offset + 4 <= bytes.count else { throw BSONError.truncated("int32") }
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(bytes[offset + i]) << (8 * i) }
        offset += 4
        return v
    }

    static func readInt64(_ bytes: [UInt8], _ offset: inout Int) throws -> Int64 {
        Int64(bitPattern: try readUInt64(bytes, &offset))
    }

    static func readUInt64(_ bytes: [UInt8], _ offset: inout Int) throws -> UInt64 {
        guard offset + 8 <= bytes.count else { throw BSONError.truncated("int64") }
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(bytes[offset + i]) << (8 * i) }
        offset += 8
        return v
    }
}
