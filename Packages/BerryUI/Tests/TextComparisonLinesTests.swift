import Foundation
import Testing

@testable import BerryUI

@Suite("Comparison of long texts")
struct TextComparisonLinesTests {
    private func different(_ pieces: [TextComparison.Piece]) -> [String] { pieces.filter { $0.isDifferent }.map(\.text) }
    private func leftOut(_ pieces: [TextComparison.Piece]) -> [Int] { pieces.map(\.linesLeftOut).filter { $0 > 0 } }
    private func text(_ lines: [String], _ end: String = "\n") -> String { lines.joined(separator: end) }

    @Test(arguments: ["\n", "\r\n"])
    func onlyLinesThatDifferAreMarked(end: String) throws {
        let old = (0..<100).map { "SET @a\($0) = \($0);" }
        var new = old
        new[50] = "SET @a50 = 0;"
        let compared = try TextComparison.ofLines(text(old, end), text(new, end))
        #expect(different(compared.before) == ["SET @a50 = 50;\n"] && different(compared.after) == ["SET @a50 = 0;\n"])
        // Three lines stay on each side of the change.
        #expect(leftOut(compared.before) == [47, 46] && leftOut(compared.after) == [47, 46])
        #expect(compared.before[1].text == text(Array(old[47..<50])) + "\n")
        #expect(!compared.isCoarse && !compared.isCut && compared.showsDifference)
    }

    /// The other text has nothing at that place, and shows where it is.
    @Test func aNewLineShowsItsPlaceOnBothSides() throws {
        let old = (0..<40).map { "line \($0)" }
        var new = old
        new.insert("CALL audit();", at: 20)
        let compared = try TextComparison.ofLines(text(old), text(new))
        #expect(different(compared.before).isEmpty && different(compared.after) == ["CALL audit();\n"])
        #expect(leftOut(compared.before) == [17, 17] && leftOut(compared.after) == [17, 17])
        #expect(compared.before.map(\.text).joined().contains("line 19\nline 20\n"))
    }

    @Test func aTextOfOneLineIsComparedByWord() throws {
        let compared = try TextComparison.ofLines("BEGIN UPDATE a SET b = 1; END", "BEGIN UPDATE a SET b = 2; END")
        #expect(different(compared.before) == ["1"] && different(compared.after) == ["2"])
    }

    @Test func spacingAloneShowsNoDifference() throws {
        let compared = try TextComparison.ofLines("BEGIN\n  x;\nEND", "BEGIN\n    x;\n\nEND")
        #expect(!compared.showsDifference)
    }

    /// Two changes far apart in a long body stay two changes.
    @Test func aLongBodyIsSplitAtLinesThatAreThereOnce() throws {
        let old = (0..<20_000).map { $0.isMultiple(of: 3) ? "END IF;" : "step \($0)" }
        var new = old
        new[10] = "first"
        new[19_000] = "second"
        let compared = try TextComparison.ofLines(text(old), text(new))
        #expect(different(compared.after) == ["first\n", "second\n"])
        #expect(!compared.isCoarse && !compared.isCut)
    }

    /// Nothing splits these, so the part is marked as a whole.
    @Test func thePartThatIsTooLargeIsMarkedWhole() throws {
        let old = (0..<3_000).map { "a \($0 % 7)" }, new = (0..<3_000).map { "b \($0 % 5)" }
        let compared = try TextComparison.ofLines(text(["same"] + old), text(["same"] + new))
        #expect(compared.isCoarse && compared.isCut)
        #expect(compared.before.first == .init(text: "same\n", isDifferent: false))
        // No more is laid out than the limits say.
        #expect(compared.after.map(\.text).joined().count(where: \.isNewline) == TextComparison.Limits().lines)
        var limits = TextComparison.Limits()
        limits.all = 3
        #expect(try TextComparison.ofLines("a\nb\nc", "d\ne\nf", limits: limits).isCoarse)
    }

    /// What a comparison takes grows with all lines that differ, not with one
    /// side times the other.
    @Test func aFewLinesBesideManyAreMarkedWhole() throws {
        #expect(TextComparison.Limits.cost(3, 20_000) > TextComparison.Limits().part)
        #expect(TextComparison.Limits.cost(1_000, 1_000) == TextComparison.Limits().part)
        #expect(TextComparison.Limits.cost(0, 20_000) == 0)
        var limits = TextComparison.Limits()
        limits.part = 200
        let few = ["BEGIN", "NULL;", "END"], many = (0..<50).map { "step \($0)" }
        let whole = try TextComparison.ofLines(text(few), text(many), limits: limits)
        #expect(whole.isCoarse && different(whole.before) == [text(few) + "\n"] && different(whole.after) == [text(many) + "\n"])
        #expect(try TextComparison.ofLines(text(many), text(few), limits: limits).isCoarse)
        // Lines that are only added are no comparison.
        let added = try TextComparison.ofLines(text(["BEGIN", "END"]), text(["BEGIN"] + many + ["END"]), limits: limits)
        #expect(!added.isCoarse && different(added.before).isEmpty && different(added.after) == [text(many) + "\n"])
    }

    /// Bodies of one line are common on MySQL. Of a long one all is marked.
    @Test func aLongTextOfOneLineSaysThatItIsMarkedWhole() throws {
        let old = "BEGIN " + String(repeating: "SET a = 1; ", count: 400) + "END"
        let compared = try TextComparison.ofLines(old, old + ";")
        #expect(compared.isCoarse && different(compared.before) == [old + "\n"])
        #expect(try !TextComparison.ofLines("BEGIN a END", "BEGIN b END").isCoarse)
        #expect(try !TextComparison.ofLines(old, old).isCoarse)
    }

    @Test func aVeryLongLineIsCut() throws {
        let compared = try TextComparison.ofLines(String(repeating: "x", count: 100_000), "y")
        #expect(compared.isCut && compared.before.map(\.text.count) == [TextComparison.Limits().characters])
        #expect(compared.after.map(\.text) == ["y"])
    }

    /// The lines of a text that ends at the limit are all there.
    @Test func oneTextIsShownFromItsStart() {
        var limits = TextComparison.Limits()
        limits.lines = 3
        let whole = TextComparison.start(of: "a\r\nb\r\nc", limits: limits), cut = TextComparison.start(of: "a\nb\nc\nd", limits: limits)
        #expect(whole.before == [.init(text: "a\nb\nc\n", isDifferent: false)] && !whole.isCut && whole.after.isEmpty)
        #expect(cut.before == whole.before && cut.isCut)
        #expect(!whole.showsDifference)
    }

    @Test func aCancelledComparisonEnds() async {
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TextComparison.ofLines("a\nb", "a\nc")
        }
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}
