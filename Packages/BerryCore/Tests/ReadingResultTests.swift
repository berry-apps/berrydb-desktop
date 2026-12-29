import BerryCore
import BerryDriverKit
import Testing

struct ReadingResultTests {
    /// The values of a row are data of persons, and whatever is printed can
    /// end in a log.
    @Test func aResultPrintsNoValue() {
        let values = RowValues(counts: [(value: .text("mary@example.com"), rows: 2)], isComplete: true)
        let result = ReadingResult(
            numbers: [.init(measure: .rows, value: 2, evidence: Evidence(count: .exact, source: .query, rowsRead: 2))],
            values: ["email": values], rowsRead: 2, isOver: true
        )
        var dumped = ""
        dump(result, to: &dumped)
        for text in [dumped, "\(result)", String(reflecting: result), "\(values)", String(reflecting: values)] {
            #expect(!text.contains("mary"), "\(text)")
        }
    }

    @Test func aNumberThatWasNotAskedForIsMissing() {
        let result = ReadingResult(
            numbers: [.init(measure: .rows, value: nil, evidence: Evidence(count: .notCounted, reason: .stopped))], rowsRead: 0, isOver: true
        )
        #expect(result.number(.rows)?.evidence.reason == .stopped)
        #expect(result.number(.filled("id")) == nil)
    }
}
