import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Binary values as text")
struct BinaryTextTests {
    @Test func everyByteReadsBack() {
        let all = Data((0...255).map { UInt8($0) })
        // Longer than one block of the append, and a slice that does not
        // start at index 0.
        let long = Data((0..<70_001).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        for data in [Data(), Data([0]), all, long, long.dropFirst(3)] {
            let text = BinaryText.text(data)
            #expect(text.utf8.count == 2 + 2 * data.count)
            #expect(BinaryText.read(text) == .bytes(Data(data)))
            var output = Data("a,".utf8)
            BinaryText.append(data, to: &output)
            #expect(output == Data(("a," + text).utf8))
        }
        #expect(BinaryText.text(Data([0x01, 0xAB])) == "0x01ab")
    }

    @Test func readsBothSpellingsAndNothingElse() {
        for text in ["0x01ab", "0X01AB", #"\x01ab"#] { #expect(BinaryText.read(text) == .bytes(Data([0x01, 0xAB])), "\(text)") }
        for text in ["0x1", "0xzz", "0x01 ab", "0x… (65 bytes)", "0x01é", #"\x1"#] {
            #expect(BinaryText.read(text) == .incomplete, "\(text)")
        }
        for text in ["", "0", "x", "01ab", "hello", "é0x", "1x00", "'0x00"] { #expect(BinaryText.read(text) == .other, "\(text)") }
    }

    /// The type decides, as the catalogs of the servers name it.
    @Test func onlyABinaryColumnTakesBytes() {
        for type in ["bytea", "varbinary(300)", "binary(16)", "VARBINARY", "image", "BLOB", "blob(10)", "longblob"] {
            #expect(ColumnText(catalogType: type).imported("0x41") == .bytes(Data([0x41])), "\(type)")
            #expect(ColumnText(catalogType: type).imported("0x4") == nil, "\(type)")
            #expect(ColumnText(catalogType: type).imported("A") == .text("A"), "\(type)")
        }
        for type in [nil, "", "text", "varchar(20)", "bytea[]", "jsonb"] {
            #expect(ColumnText(catalogType: type).imported("0x4") == .text("0x4"), "\(type ?? "nil")")
        }
    }

    @Test func fullTextHoldsWhatIsShownShortened() {
        let short = BerryValue.bytes(Data(count: 64)), long = BerryValue.bytes(Data(count: 65))
        let undecoded = BerryValue.unknown(raw: Data([1, 2]), typeName: "interval")
        #expect(short.displayString == short.fullText)
        #expect(long.displayString == "0x" + String(repeating: "00", count: 64) + "… (65 bytes)")
        #expect(long.fullText == "0x" + String(repeating: "00", count: 65))
        #expect(undecoded.displayString == "<interval: 2 bytes>")
        #expect(undecoded.fullText == "0x0102")
        #expect([short, long, undecoded, .null, .text("0x")].map(\.isShownShortened) == [false, true, true, false, false])
        #expect(BerryValue.null.fullText == nil)
        #expect(BerryValue.text("a").fullText == "a")
    }

    /// The fraction is counted forward from the second, also before 1970, and
    /// rounded to what a `Date` can hold that far from today.
    @Test func timestampsAreRoundedNotCut() {
        for (instant, text) in [
            (-0.25, "1969-12-31T23:59:59.750"), (1_710_113_400.007, "2024-03-10T23:30:00.007"),
            (253_402_300_799.999, "9999-12-31T23:59:59.999"),
        ] {
            let date = Date(timeIntervalSince1970: instant)
            let onTheWall = BerryValue.timestamp(date, hasTimezone: false), moment = BerryValue.timestamp(date, hasTimezone: true)
            #expect(onTheWall.displayString == text && onTheWall.fullText == text)
            #expect(moment.displayString == text + "Z" && moment.fullText == text + "Z")
        }
    }
}
