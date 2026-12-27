import BerryDataSourceKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Hex fixtures below are transcribed verbatim from MongoDB's own
/// `bson-corpus` conformance test suite
/// (https://github.com/mongodb/specifications/tree/master/source/bson-corpus)
/// — not hand-derived — same "verify against a real vector" discipline
/// `SigV4SignerTests` used for AWS SigV4.
@Suite("BSON encode/decode")
struct BSONTests {
    private func hexData(_ hex: String) -> Data {
        var bytes = [UInt8]()
        var chars = Substring(hex)
        while chars.count >= 2 {
            bytes.append(UInt8(chars.prefix(2), radix: 16)!)
            chars = chars.dropFirst(2)
        }
        return Data(bytes)
    }

    private func hexString(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - bson-corpus: string (test_key "a")

    @Test func decodesEmptyString() throws {
        let doc = try BSON.decode(hexData("0D000000026100010000000000"))
        #expect(doc["a"] == .string(""))
    }

    @Test func stringRoundTrips() throws {
        let bytes = hexData("0E00000002610002000000620000")
        let doc = try BSON.decode(bytes)
        #expect(doc["a"] == .string("b"))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: int32 (test_key "i")

    @Test func int32RoundTripsAtBoundaries() throws {
        let cases: [(String, Int64)] = [
            ("0C0000001069000000008000", -2_147_483_648),
            ("0C000000106900FFFFFF7F00", 2_147_483_647),
            ("0C000000106900FFFFFFFF00", -1),
            ("0C0000001069000000000000", 0),
        ]
        for (hex, expected) in cases {
            let bytes = hexData(hex)
            let doc = try BSON.decode(bytes)
            #expect(doc["i"] == .int(expected))
            #expect(hexString(BSON.encode(doc)) == hexString(bytes))
        }
    }

    // MARK: - bson-corpus: int64 (test_key "a") — values that do NOT fit int32

    @Test func int64RoundTripsAtBoundaries() throws {
        let cases: [(String, Int64)] = [
            ("10000000126100000000000000008000", Int64.min),
            ("10000000126100FFFFFFFFFFFFFF7F00", Int64.max),
        ]
        for (hex, expected) in cases {
            let bytes = hexData(hex)
            let doc = try BSON.decode(bytes)
            #expect(doc["a"] == .int(expected))
            #expect(hexString(BSON.encode(doc)) == hexString(bytes))
        }
    }

    // MARK: - bson-corpus: double (test_key "d")

    @Test func doubleRoundTrips() throws {
        let bytes = hexData("10000000016400000000000000F03F00")
        let doc = try BSON.decode(bytes)
        #expect(doc["d"] == .double(1.0))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: boolean (test_key "b")

    @Test func boolRoundTrips() throws {
        let trueBytes = hexData("090000000862000100")
        let falseBytes = hexData("090000000862000000")
        #expect(try BSON.decode(trueBytes)["b"] == .bool(true))
        #expect(try BSON.decode(falseBytes)["b"] == .bool(false))
        #expect(hexString(BSON.encode(try BSON.decode(trueBytes))) == hexString(trueBytes))
        #expect(hexString(BSON.encode(try BSON.decode(falseBytes))) == hexString(falseBytes))
    }

    // MARK: - bson-corpus: null (test_key "a")

    @Test func nullRoundTrips() throws {
        let bytes = hexData("080000000A610000")
        let doc = try BSON.decode(bytes)
        #expect(doc["a"] == .null)
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: ObjectId (test_key "a")

    @Test func objectIDRoundTrips() throws {
        let bytes = hexData("1400000007610056E1FC72E0C917E9C471416100")
        let doc = try BSON.decode(bytes)
        #expect(doc["a"] == .objectID("56e1fc72e0c917e9c4714161"))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: datetime (test_key "a")

    @Test func datetimeEpochRoundTrips() throws {
        let bytes = hexData("10000000096100000000000000000000")
        let doc = try BSON.decode(bytes)
        #expect(doc["a"] == .date(Date(timeIntervalSince1970: 0)))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: array (test_key "a") — [10]

    @Test func arrayRoundTrips() throws {
        let bytes = hexData("140000000461000C0000001030000A0000000000")
        let doc = try BSON.decode(bytes)
        #expect(doc["a"] == .array([.int(10)]))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: binary subtype 0x00 (test_key "x") — [0xFF, 0xFF]

    @Test func binarySubtype0RoundTrips() throws {
        let bytes = hexData("0F0000000578000200000000FFFF00")
        let doc = try BSON.decode(bytes)
        #expect(doc["x"] == .binary(Data([0xFF, 0xFF])))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - bson-corpus: document (test_key "x") — nested {"a": "b"}

    @Test func emptySubdocumentRoundTrips() throws {
        let bytes = hexData("0D000000037800050000000000")
        let doc = try BSON.decode(bytes)
        #expect(doc["x"] == .object([]))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    @Test func nestedSubdocumentRoundTrips() throws {
        let bytes = hexData("160000000378000E0000000261000200000062000000")
        let doc = try BSON.decode(bytes)
        #expect(doc["x"] == .object([("a", .string("b"))]))
        #expect(hexString(BSON.encode(doc)) == hexString(bytes))
    }

    // MARK: - Round trip across every BerryDocument case in one document (not from corpus)

    @Test func compositeDocumentRoundTrips() throws {
        let original = BerryDocument.object([
            ("n", .null),
            ("b", .bool(true)),
            ("i32", .int(42)),
            ("i64", .int(9_000_000_000)),
            ("d", .double(3.5)),
            ("s", .string("hello")),
            ("bin", .binary(Data([1, 2, 3]))),
            ("oid", .objectID("56e1fc72e0c917e9c4714161")),
            ("dt", .date(Date(timeIntervalSince1970: 1_000))),
            ("arr", .array([.int(1), .string("two"), .bool(false)])),
            ("obj", .object([("nested", .string("value"))])),
        ])
        let decoded = try BSON.decode(BSON.encode(original))
        #expect(decoded == original)
    }

    // MARK: - bson-corpus: every other type

    /// A value the driver reads is written back byte for byte, whichever
    /// type it has: a decoded document can end up in an update or in a
    /// restored backup. One vector per type from the corpus files named on
    /// the left, with the empty and the extreme values of some.
    static let corpus: [(String, String)] = [
        ("int64: 1", "10000000126100010000000000000000"),
        ("int64: 0", "10000000126100000000000000000000"),
        ("decimal128: 0.1", "1800000013640001000000000000000000000000003E3000"),
        ("decimal128: NaN", "180000001364000000000000000000000000000000007C00"),
        ("binary: subtype 0x01", "0F0000000578000200000001FFFF00"),
        ("binary: subtype 0x02", "13000000057800060000000202000000FFFF00"),
        ("binary: subtype 0x04, a UUID", "1D000000057800100000000473FFD26444B34C6990E8E7D1DFC035D400"),
        ("binary: subtype 0x80", "0F0000000578000200000080FFFF00"),
        ("binary: subtype 0x09, a float32 vector", "170000000578000A0000000927000000FE420000E04000"),
        ("binary: subtype 0x09, an empty vector", "0F0000000578000200000009270000"),
        ("binary: subtype 0x09, an int8 vector", "11000000057800040000000903007F0700"),
        ("datetime: with milliseconds", "10000000096100C5D8D6CC3B01000000"),
        ("datetime: the last one 64 bits hold", "10000000096100FFFFFFFFFFFFFF7F00"),
        ("datetime: before 1970", "10000000096100C33CE7B9BDFFFFFF00"),
        ("datetime: year 10000", "1000000009610000DC1FD277E6000000"),
        ("regex: options", "0F0000000B610061626300696D0000"),
        ("timestamp", "100000001161002A00000015CD5B0700"),
        ("timestamp: all bits set", "10000000116100FFFFFFFFFFFFFFFF00"),
        ("code: holding a null character", "190000000D61000D0000006162006261620062616261620000"),
        ("code_w_scope", "210000000F6100190000000500000061626364000C000000107800010000000000"),
        ("symbol", "0E0000000E610002000000620000"),
        ("dbpointer", "1A0000000C610002000000620056E1FC72E0C917E9C471416100"),
        ("undefined", "0800000006610000"),
        ("minkey", "08000000FF610000"),
        ("maxkey", "080000007F610000"),
    ]

    @Test(arguments: corpus) func everyTypeIsWrittenBackAsItWasRead(name: String, hex: String) throws {
        #expect(hexString(BSON.encode(try BSON.decode(hexData(hex)))) == hex, "\(name)")
    }

    /// A document of every type survives as text too, which is what an edit
    /// and a backup go through.
    @Test(arguments: corpus) func everyTypeSurvivesAsExtendedJSON(name: String, hex: String) throws {
        let document = try BSON.decode(hexData(hex))
        #expect(hexString(BSON.encode(try ExtendedJSON.parse(ExtendedJSON.text(document)))) == hex, "\(name)")
    }

    // MARK: - Malformed input

    @Test func decodeThrowsOnTruncatedInput() {
        #expect(throws: (any Error).self) {
            _ = try BSON.decode(Data([0x10, 0x00, 0x00, 0x00]))
        }
    }
    // MARK: - Nesting

    enum Container: CaseIterable {
        case document, array, codeWithScope
    }

    /// A document of `levels` levels, each but the innermost with one
    /// element.
    private static func nested(_ levels: Int, in container: Container) -> BerryDocument {
        var document = BerryDocument.object([])
        for _ in 1..<levels {
            switch container {
            case .document: document = .object([("0", document)])
            case .array: document = .array([document])
            case .codeWithScope: document = .object([("0", .bson(.code("", scope: document)))])
            }
        }
        // The outermost level of a BSON document is a document.
        guard case .array(let items) = document else { return document }
        return .object([("0", items[0])])
    }

    /// Runs `work` on a thread with a stack of 8 MB and tells how much of it
    /// was used, so that a value nested too deep for the stack of a task
    /// fails a test and does not end the process.
    private static func measuringStack<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async throws -> (value: Value, used: Int) {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try measured(work) }) }
            thread.stackSize = 8 << 20
            thread.start()
        }
    }

    /// Fills the unused part of the stack with a pattern and looks how far
    /// down `work` changed it. What it uses of the first `margin` bytes, which
    /// the calls made here need themselves, counts as all of them.
    @inline(never)
    private static func measured<Value>(_ work: () throws -> Value) throws -> (value: Value, used: Int) {
        let margin = 16 << 10, pattern: UInt8 = 0xA5
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let lowest = top - UInt(pthread_get_stacksize_np(thread)) + UInt(margin)
        var marker: UInt8 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let size = Int(here - lowest)
        let unused = UnsafeMutableRawBufferPointer(start: UnsafeMutableRawPointer(bitPattern: lowest), count: size - margin)
        _ = unused.initializeMemory(as: UInt8.self, repeating: pattern)
        let value = try work()
        let untouched = unused.firstIndex { $0 != pattern } ?? unused.count
        return (value, size - untouched)
    }

    /// Three quarters of the 512 KB of a task's thread. The rest is for the
    /// calls that lead to the reader.
    private static let stackBudget = 384 << 10

    @Test(arguments: Container.allCases) func theDeepestDocumentOfAServerIsRead(container: Container) async throws {
        let (isSame, used) = try await Self.measuringStack {
            let bytes = BSON.encode(Self.nested(BSON.maximumDepth, in: container))
            let document = try BSON.decode(bytes), again = try BSON.decode(bytes)
            return document == again && BSON.encode(document) == bytes
        }
        #expect(isSame)
        #expect(used <= Self.stackBudget, "\(used) bytes of stack")
    }

    @Test(arguments: Container.allCases) func oneLevelMoreIsRefused(container: Container) async throws {
        let (refusal, _) = try await Self.measuringStack { () -> String? in
            let bytes = BSON.encode(Self.nested(BSON.maximumDepth + 1, in: container))
            do {
                _ = try BSON.decode(bytes)
                return nil
            } catch let error as BSON.BSONError {
                return error.errorDescription
            }
        }
        #expect(refusal?.contains("200") == true)
    }

    /// 100 levels are what MongoDB documents for a stored document.
    @Test func aStoredDocumentOfTheDocumentedDepthIsReadFromAReply() async throws {
        let (isSame, _) = try await Self.measuringStack {
            let stored = Self.nested(100, in: .document)
            let cursor = BerryDocument.object([("firstBatch", .array([stored])), ("id", .int(0))])
            let reply = BerryDocument.object([("cursor", cursor), ("ok", .double(1))])
            return try BSON.decode(BSON.encode(reply)) == reply
        }
        #expect(isSame)
    }

    // MARK: - Lengths

    /// 16 MiB is the longest document a server stores
    /// (https://www.mongodb.com/docs/manual/reference/limits/#mongodb-limit-BSON-Document-Size).
    @Test func theLongestStoredDocumentIsRead() throws {
        // The length, the type, the name, the value's length, its subtype and
        // the end of the document take 13 bytes.
        let value = BerryDocument.binary(Data(repeating: 7, count: 16 * 1024 * 1024 - 13))
        let bytes = BSON.encode(.object([("a", value)]))
        #expect(bytes.count == 16 * 1024 * 1024)
        let isWhole = try BSON.decode(bytes)["a"] == value
        #expect(isWhole)
    }

    /// The inner document says 9 bytes and its string goes on into the outer
    /// one.
    @Test func anElementLongerThanItsDocumentIsRefused() {
        let inner = "09000000" + "026100" + "03000000" + "6262" + "00"
        let hex = "17000000" + "036400" + inner + "00" + "00"
        #expect(throws: BSON.BSONError.self) { try BSON.decode(hexData(hex)) }
    }
}
