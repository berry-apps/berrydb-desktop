import Foundation
import Testing

@testable import BerryUI

@Suite("Where each line of the editor starts")
struct LineStartIndexTests {
    /// The starts as Foundation finds them. TextKit lays out one fragment
    /// for each of these paragraphs, and each of them gets one number.
    private func starts(in text: NSString) -> [Int] {
        var starts = [0]
        var location = 0
        while location < text.length {
            var end = 0, contentsEnd = 0
            text.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            if end > contentsEnd { starts.append(end) }
            location = end
        }
        return starts
    }

    private func starts(in index: LineStartIndex) -> [Int] {
        (1...index.lineCount).map { index.start(ofLine: $0) }
    }

    @Test(arguments: ["", "a", "\n", "a\n", "a\n\nb", "a\r\nb\rc\r\n", "\r\r\n\n", "a\u{2029}b\u{2028}c\u{85}d", "é😀\n漢字"])
    func countsTheParagraphsOfFoundation(_ text: String) {
        #expect(starts(in: LineStartIndex(text as NSString)) == starts(in: text as NSString))
    }

    @Test func findsTheLineOfALocation() {
        let index = LineStartIndex("ab\n\ncd")
        #expect([0, 2, 3, 4, 6, 99].map { index.line(at: $0) } == [1, 1, 2, 3, 3, 3])
    }

    @Test func aLineReachesOverItsLineBreak() {
        let index = LineStartIndex("ab\n\ncd")
        #expect(index.range(ofLines: 1...1) == NSRange(location: 0, length: 3))
        #expect(index.range(ofLines: 2...3) == NSRange(location: 3, length: 3))
        #expect(index.range(ofLines: 2...99) == NSRange(location: 3, length: 3))
    }

    /// Pieces that build and break pairs of carriage return and line feed.
    @Test func staysRightThroughAThousandEdits() {
        var random = SeededGenerator(state: 0x5EED)
        let pieces = ["", "x", "\n", "\r", "\r\n", "\n\r", "\u{2029}", "\u{2028}", "é😀", "select 1;\nselect 2;\n", "\n\n\n"]
        let text = NSMutableString(string: "select 1;\r\nselect 2;\n")
        var index = LineStartIndex(text)
        for step in 0..<1_000 {
            let location = Int.random(in: 0...text.length, using: &random)
            let length = Int.random(in: 0...min(text.length - location, step % 50 == 0 ? 400 : 3), using: &random)
            let piece = pieces.randomElement(using: &random)! as NSString
            text.replaceCharacters(in: NSRange(location: location, length: length), with: piece as String)
            index.textChanged(
                in: NSRange(location: location, length: piece.length), changeInLength: piece.length - length, of: text
            )
            guard starts(in: index) == starts(in: text) else {
                Issue.record("wrong after step \(step), \(length) characters at \(location) replaced with \(piece.debugDescription)")
                return
            }
        }
        #expect(index.lineCount > 100)
    }

    @Test func readsFiftyThousandLinesAtOnce() {
        let text = String(repeating: "SELECT id, name FROM orders WHERE id = 1;\n", count: 50_000) as NSString
        var index = LineStartIndex()
        let time = ContinuousClock().measure { index = LineStartIndex(text) }
        print("line starts of 50,000 lines:", time)
        #expect(index.lineCount == 50_001)
        #expect(time < .milliseconds(90))
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
