import BerryDriverKit
import Testing

@testable import BerryUI

@MainActor
@Suite("TableTabState")
struct TableTabStateTests {
    @Test func decimalCellRejectsNonNumericText() {
        let original = BerryValue.decimal("10.50")
        for text in ["1--", "1;", "abc", "1,5", "", " 1", "\u{0663}"] {
            #expect(GridEditStaging.parse(text: text, like: original) == nil, "\(text)")
        }
        for text in ["12.75", "-3", ".5", "1e3"] {
            #expect(GridEditStaging.parse(text: text, like: original) == .decimal(text), "\(text)")
        }
    }

    @Test func doubleCellRejectsNonFiniteNumber() {
        let original = BerryValue.double(1.5)
        for text in ["inf", "-Infinity", "nan", "1e999"] {
            #expect(GridEditStaging.parse(text: text, like: original) == nil, "\(text)")
        }
        #expect(GridEditStaging.parse(text: "2.25", like: original) == .double(2.25))
    }

    /// New rows have no original type, so a word `Double` happens to accept
    /// must stay text rather than become a non-finite double.
    @Test func nullCellKeepsNonFiniteWordsAsText() {
        for text in ["nan", "Infinity", "inf", "1e999"] {
            #expect(GridEditStaging.parse(text: text, like: .null) == .text(text), "\(text)")
        }
        #expect(GridEditStaging.parse(text: "7", like: .null) == .int(7))
        #expect(GridEditStaging.parse(text: "7.5", like: .null) == .double(7.5))
    }
}
