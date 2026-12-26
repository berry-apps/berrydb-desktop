import Foundation
import Testing

@testable import BerryKeyValueKit

@Suite("Key-value bytes")
struct KeyValueBytesTests {
    @Test func aByteOrderMarkStays() {
        let bytes = KeyValueBytes(Data([0xEF, 0xBB, 0xBF, 0x61]))
        #expect(bytes.text.map { Data($0.utf8) } == bytes.data)
    }

    @Test(arguments: [
        (Data("user:1".utf8), "user:1", "user:1"),
        (Data("xin chào".utf8), "xin chào", #""xin chào""#),
        (Data(), "", #""""#),
        (Data("a\nb\t".utf8), #"a\nb\t"#, #""a\nb\t""#),
        (Data(#"say "hi"\"#.utf8), #"say "hi"\"#, #""say \"hi\"\\""#),
        (Data([0x61, 0xFF, 0x00]), #"a\xff\x00"#, #""a\xff\x00""#),
    ])
    func labelsAndArguments(_ data: Data, _ display: String, _ quoted: String) {
        #expect(KeyValueBytes(data).display == display)
        #expect(KeyValueBytes(data).quoted == quoted)
    }

    /// The two names decode to the same text.
    @Test func namesThatReadAlikeStayApart() {
        let first = KeyValueBytes(Data([0xFF])), second = KeyValueBytes(Data([0xFE]))
        #expect(first != second)
        #expect(first.display != second.display)
        #expect(first.text == nil)
    }

    @Test func aCutTextIsStillAText() {
        let text = Data("aé🙂".utf8)
        for length in 1...text.count {
            let part = KeyValueBytes.withoutCutCharacter(text.prefix(length))
            #expect(String(validating: part, as: UTF8.self) != nil, "cut at \(length)")
        }
        #expect(KeyValueBytes.withoutCutCharacter(Data([0xFF, 0x61])) == Data([0xFF, 0x61]))
    }

    @Test func aReplyReadsAsPlainNumbersAndText() {
        #expect(KeyValueReply.bytes("12").integer == 12)
        #expect(KeyValueReply.bytes("1.5").number == 1.5)
        #expect(KeyValueReply.integer(3).text == "3")
        #expect(KeyValueReply.null.bytes == nil)
        #expect(KeyValueReply.map([.init(key: .bytes("a"), value: .integer(1))]).items == [.bytes("a"), .integer(1)])
    }

    @Test func theyAreSortedByTheirBytes() {
        let sorted: [KeyValueBytes] = ["", "Z", "a", "a:b", "ab", "é", KeyValueBytes(Data([0xFF]))]
        #expect(sorted.reversed().sorted() == sorted)
    }
}
