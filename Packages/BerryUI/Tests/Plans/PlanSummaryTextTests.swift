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
        _ names: [String], repeats: Bool = false, early: Bool = false, others: Int = 0, indexes: [String] = []
    ) -> PlanSummary.Finding {
        .readsEveryRow(.init(
            names: names, mayRepeatNames: repeats, mayStopEarly: early, othersSearched: others, wholeIndexes: indexes
        ))
    }

    private static func index(
        others: Int = 0, _ table: PlanSummary.TableRead = .none, early: Bool = false
    ) -> PlanSummary.Finding {
        .readsWholeIndex(.init(index: "i", table: "orders", others: others, tableRead: table, mayStopEarly: early))
    }

    private static func searched(range: Bool = false, virtual: Bool = false) -> PlanSummary.Finding {
        .searchesEveryTable(.init(hasRange: range, hasVirtualTable: virtual))
    }

    private static func again(
        _ what: PlanSummary.ReadAgain.What, _ row: String? = nil, early: Bool = false
    ) -> PlanSummary.Finding {
        .readsAgain(.init(what: what, forEachRowOf: row, mayStopEarly: early))
    }

    private static let findings: [(PlanSummary.Finding, [String])] = [
        (again(.tables(["reviews"]), "customers"), ["Reads every row of reviews again for each row it takes from customers."]),
        (again(.tables(["reviews"]), "customers", early: true),
         ["Can read every row of reviews again for each row it takes from customers."]),
        (again(.tables(["reviews"])), ["Reads every row of reviews again and again while it goes through other tables."]),
        (again(.tables(["a", "b"]), "c"), ["For each row it takes from c, reads every row of these tables again: a, b."]),
        (again(.tables(["a", "b"])), ["Reads every row of these tables again and again: a, b."]),
        (again(.index("i"), "c"), ["Reads every entry of index i again for each row it takes from c."]),
        (again(.index("i")), ["Reads every entry of index i again and again while it goes through other tables."]),
        (.buildsTemporaryIndex(on: "customers", columns: ["city", "name"]),
         ["SQLite builds a temporary index on customers every time this runs.", "A permanent index on city, name may avoid that."]),
        (.buildsTemporaryIndex(on: "o", columns: []), ["SQLite builds a temporary index on o every time this runs."]),
        (everyRow(["customers"]), ["Reads every row of customers."]),
        (everyRow(["a", "b"], others: 1), ["Reads every row of a and b.", "The other table is searched by index."]),
        (everyRow(["a", "b", "c"], others: 2), ["Reads every row of a, b and c.", "The other 2 tables are searched by index."]),
        (everyRow(["a", "b", "c", "d"]), ["Reads every row of 4 tables."]),
        (everyRow(["a", "b", "c", "o"], repeats: true), ["Reads every row in 4 places."]),
        (everyRow(["a"], early: true), ["Can read every row of a."]),
        (everyRow(["a"], indexes: ["i"]), ["Reads every row of a.", "It also reads every entry of index i."]),
        (everyRow(["a"], indexes: ["i", "j"]), ["Reads every row of a.", "It also reads every entry of 2 indexes."]),
        (index(), ["Reads every entry of index i, not orders itself."]),
        (index(.throughIndex), ["Reads every entry of index i and the rows of orders it points to."]),
        (index(.elsewhere), ["Reads every entry of index i on orders."]),
        (index(others: 1), ["Reads every entry of 2 indexes."]),
        (.searchesForExtreme(in: "customers"),
         ["Finds the smallest or largest value in customers.", "This plan does not say how many rows that reads."]),
        (.readsUnknownPart(of: "orders"), ["Reads rows of orders.", "This plan does not say how many rows that reads."]),
        (.unknownStep("JUGGLE a"), ["This plan has a step BerryDB does not know: JUGGLE a"]),
        (.readsNoTable, ["This plan reads no ordinary table."]),
        (searched(), ["No table is read from start to end."]),
        (searched(virtual: true), ["No ordinary table is read from start to end."]),
        (searched(range: true), ["Every table is searched by index.", "A range can still cover many rows."]),
        (searched(range: true, virtual: true), ["Every ordinary table is searched by index.", "A range can still cover many rows."]),
    ]

    private static let sentences = findings.map { (PlanSummary(finding: $0), $1) } + [
        (PlanSummary(finding: index(), earlyEnd: .limit), [
            "Reads every entry of index i, not orders itself.", "A plan does not show whether LIMIT ends this early.",
        ]),
        (PlanSummary(finding: searched(), earlyEnd: .other, unmatched: ["o"], hidesTriggers: true), [
            "No table is read from start to end.", "A plan does not show whether this ends early.",
            "BerryDB could not tell which table o stands for.", "Triggers are not part of this plan.",
        ]),
        (PlanSummary(finding: searched(), unmatched: ["a", "o"]), [
            "No table is read from start to end.", "BerryDB could not tell which tables these names stand for: a, o.",
        ]),
    ]

    @Test func adviceIsNoPartOfTheNotes() throws {
        for language in ["en", "vi"] {
            func advice(_ advice: PlanSummary.Advice?) throws -> String? {
                let summary = PlanSummary(finding: Self.everyRow(["orders"]), advice: advice)
                let text = try PlanSummaryText(summary, engine: "SQLite", bundle: Self.bundle(language))
                #expect(text.notes.isEmpty)
                return text.advice
            }
            #expect(try advice(nil) == nil)
            let general = try #require(try advice(.indexForCondition))
            let repeated = try #require(try advice(.indexForRepeatedTable("orders")))
            #expect(general.contains("WHERE") && repeated.contains("orders"))
            #expect(general.hasPrefix("Fine for") == (language == "en"))
            #expect(repeated.hasPrefix("An index") == (language == "en"))
        }
    }

    @Test func english() throws {
        for (summary, expected) in Self.sentences {
            #expect(try text(summary) == expected)
        }
    }

    @Test func vietnamese() throws {
        #expect(try text(PlanSummary(finding: Self.everyRow(["customers"], others: 2)), "vi")
            == ["Đọc mọi dòng của customers.", "2 bảng còn lại được tìm bằng index."])
        // The order of the two names changes.
        #expect(try text(PlanSummary(finding: Self.again(.tables(["reviews"]), "customers")), "vi")
            == ["Đọc lại mọi dòng của reviews cho từng dòng lấy từ customers."])
        #expect(try text(PlanSummary(finding: Self.index(.throughIndex)), "vi") == ["Đọc mọi mục của index i và các dòng của orders mà index trỏ tới."])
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
    private static let more = [
        everyRow(["a", "b", "c"], early: true), everyRow(["a", "b", "c", "d"], early: true),
        everyRow(["a", "b", "c", "d"], repeats: true, early: true), index(others: 2, early: true),
        everyRow(["a"], early: true, indexes: ["i"]), everyRow(["a"], early: true, indexes: ["i", "j"]),
        index(.throughIndex, early: true), index(.elsewhere, early: true), again(.tables(["a"]), early: true),
        again(.tables(["a", "b"]), "c", early: true), again(.tables(["a", "b"]), early: true),
        again(.index("i"), "c", early: true), again(.index("i"), early: true),
    ].map { PlanSummary(finding: $0) }
}
