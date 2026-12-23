import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

@Suite("Plan summary in words")
struct PlanSummaryTextTests {
    private static func bundle(_ language: String) throws -> Bundle {
        let url = try #require(berryModuleBundle.url(forResource: language, withExtension: "lproj"))
        return try #require(Bundle(url: url))
    }

    private func text(_ summary: PlanSummary, _ language: String = "en") throws -> [String] {
        let text = try PlanSummaryText(summary, engine: "SQLite", bundle: Self.bundle(language))
        return [text.headline] + text.notes
    }

    private static func everyRow(
        _ names: [String], unmatched: [String] = [], early: Bool = false, others: Int = 0
    ) -> PlanSummary {
        .readsEveryRow(.init(names: names, unmatched: unmatched, mayStopEarly: early, othersSearched: others))
    }

    private static func index(
        others: Int = 0, _ table: PlanSummary.TableRead = .none, early: Bool = false
    ) -> PlanSummary {
        .readsWholeIndex(.init(index: "i", table: "orders", others: others, tableRead: table, mayStopEarly: early))
    }

    private static func searched(range: Bool = false, virtual: Bool = false, triggers: Bool = false) -> PlanSummary {
        .searchesEveryTable(.init(hasRange: range, hasVirtualTable: virtual, hidesTriggers: triggers))
    }

    private static let sentences: [(PlanSummary, [String])] = [
        (.buildsTemporaryIndex(on: "customers", columns: ["city", "name"]),
         ["SQLite builds a temporary index on customers every time this runs.", "A permanent index on city, name may avoid that."]),
        (.buildsTemporaryIndex(on: "o", columns: []), ["SQLite builds a temporary index on o every time this runs."]),
        (everyRow(["customers"]), ["Reads every row of customers."]),
        (everyRow(["a", "b"], others: 1), ["Reads every row of a and b.", "The other table is searched by index."]),
        (everyRow(["a", "b", "c"], others: 2), ["Reads every row of a, b and c.", "The other 2 tables are searched by index."]),
        (everyRow(["a", "b", "c", "d"]), ["Reads every row of 4 tables."]),
        (everyRow(["a", "b", "c", "o"], unmatched: ["o"]),
         ["Reads every row in 4 places.", "BerryDB could not tell which table o stands for."]),
        (everyRow(["a"], early: true), ["Can read every row of a.", "It may stop sooner, for example at a LIMIT."]),
        (everyRow(["a", "o"], unmatched: ["a", "o"], early: true),
         ["Can read every row of a and o.", "It may stop sooner, for example at a LIMIT.",
          "BerryDB could not tell which tables these names stand for: a, o."]),
        (index(), ["Reads every entry of index i, not orders itself."]),
        (index(.throughIndex), ["Reads every entry of index i and the rows of orders it points to."]),
        (index(.elsewhere), ["Reads every entry of index i on orders."]),
        (index(others: 1), ["Reads every entry of 2 indexes."]),
        (index(early: true), ["Can read every entry of index i, not orders itself.", "It may stop sooner, for example at a LIMIT."]),
        (.searchesForExtreme(in: "customers"),
         ["Finds the smallest or largest value in customers.", "This plan does not say how many rows that reads."]),
        (.unknownStep("JUGGLE a"), ["This plan has a step BerryDB does not know: JUGGLE a"]),
        (.readsNoTable(hidesTriggers: false), ["This plan reads no ordinary table."]),
        (.readsNoTable(hidesTriggers: true), ["This plan reads no ordinary table.", "Triggers are not part of this plan."]),
        (searched(), ["No table is read in full."]),
        (searched(virtual: true), ["No ordinary table is read in full."]),
        (searched(triggers: true), ["This plan reads no table in full.", "Triggers are not part of this plan."]),
        (searched(range: true), ["Every table is searched by index.", "A range can still cover many rows."]),
        (searched(range: true, virtual: true), ["Every ordinary table is searched by index.", "A range can still cover many rows."]),
    ]

    @Test func english() throws {
        for (summary, expected) in Self.sentences {
            #expect(try text(summary) == expected)
        }
    }

    @Test func vietnamese() throws {
        #expect(try text(Self.everyRow(["customers"], others: 2), "vi")
            == ["Đọc mọi dòng của customers.", "2 bảng còn lại được tìm bằng index."])
        #expect(try text(Self.index(.throughIndex), "vi") == ["Đọc mọi mục của index i và các dòng của orders mà index trỏ tới."])
        // Every combination has a sentence of its own, and none is left in
        // English or without its names.
        for (summary, english) in Self.sentences + Self.more.map({ ($0, []) }) {
            let translated = try text(summary, "vi")
            #expect(english.isEmpty || translated.count == english.count)
            for sentence in try text(summary) { #expect(!translated.contains(sentence)) }
            #expect(!translated.contains { $0.contains("%") })
        }
    }

    /// The combinations the list above leaves out.
    private static let more: [PlanSummary] = [
        everyRow(["a", "b", "c"], early: true), everyRow(["a", "b", "c", "d"], early: true),
        everyRow(["a", "b", "c", "d"], unmatched: ["d"], early: true), index(others: 2, early: true),
        index(.throughIndex, early: true), index(.elsewhere, early: true),
    ]
}
