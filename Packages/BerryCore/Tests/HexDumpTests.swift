import Foundation
import Testing

@testable import BerryCore

@Suite("HexDump & pretty JSON")
struct HexDumpTests {
    @Test func formatsClassicHexLines() {
        let dump = HexDump.format(Data("Hello, Berry!".utf8))
        let lines = dump.split(separator: "\n")
        #expect(lines.count == 1)
        #expect(lines[0].hasPrefix("00000000  48 65 6c 6c 6f"))
        #expect(lines[0].hasSuffix("|Hello, Berry!|"))
    }

    @Test func nonPrintableBytesBecomeDots() {
        let dump = HexDump.format(Data([0x00, 0x41, 0xFF]))
        #expect(dump.contains("|.A.|"))
    }

    @Test func truncatesHugeBlobs() {
        let dump = HexDump.format(Data(repeating: 0xAB, count: 100), maxBytes: 32)
        #expect(dump.contains("more bytes"))
    }
}
