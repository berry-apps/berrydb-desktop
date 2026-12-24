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

    private static func rowByRow(
        _ names: [String], repeats: Bool = false, others: Int = 0, indexes: [String] = []
    ) -> PlanSummary.Finding {
        .readsRowByRow(.init(names: names, mayRepeatNames: repeats, othersSearched: others, indexes: indexes))
    }

    private static func along(others: Int = 0, covers: Bool = false) -> PlanSummary.Finding {
        .readsAlongIndex(.init(index: "i", table: "orders", others: others, coversTheRead: covers))
    }

    private static func finds(_ names: [String], _ index: PlanIndex? = nil, range: String? = nil) -> PlanSummary.Finding {
        .findsRows(.init(names: names, index: index, range: range))
    }

    private static func again(_ what: PlanSummary.ReadAgain.What, _ row: String? = nil) -> PlanSummary.Finding {
        .readsAgain(.init(what: what, forEachRowOf: row))
    }

    private static let unknownCount = "A plan does not show how many rows are read."

    private static let findings: [(PlanSummary.Finding, [String])] = [
        (again(.table("reviews"), "customers"), ["Reads every row of reviews again for each row it takes from customers."]),
        (again(.table("reviews")), ["Reads every row of reviews again and again, for the rows of the steps before."]),
        (again(.index("i"), "c"), ["Reads every entry of index i again for each row it takes from c."]),
        (again(.index("i")), ["Reads every entry of index i again and again, for the rows of the steps before."]),
        (.buildsTemporaryIndex(on: "customers", columns: ["city", "name"]),
         ["SQLite builds a temporary index on customers for this statement.", "A permanent index on city, name may avoid that."]),
        (.buildsTemporaryIndex(on: "o", columns: []), ["SQLite builds a temporary index on o for this statement."]),
        (.readsEveryRow(of: "customers"), ["Reads every row of customers."]),
        (.readsEveryEntry(index: "i", table: "orders"), ["Reads every entry of index i, not orders itself."]),
        (rowByRow(["customers"]), ["Reads customers row by row, without an index.", unknownCount]),
        (rowByRow(["a", "b"], others: 1),
         ["Reads a and b row by row, without an index.", "The other table is searched by index.", unknownCount]),
        (rowByRow(["a", "b", "c"], others: 2),
         ["Reads a, b and c row by row, without an index.", "The other 2 tables are searched by index.", unknownCount]),
        (rowByRow(["a", "b", "c", "d"]), ["Reads 4 tables row by row, without an index.", unknownCount]),
        (rowByRow(["a", "b", "c", "o"], repeats: true), ["Reads row by row in 4 places, without an index.", unknownCount]),
        (rowByRow(["a"], indexes: ["i"]), ["Reads a row by row, without an index.", "It also reads index i.", unknownCount]),
        (rowByRow(["a"], indexes: ["i", "j"]), ["Reads a row by row, without an index.", "It also reads 2 indexes.", unknownCount]),
        (along(), ["Reads orders in the order of index i.", unknownCount]),
        (along(covers: true), ["Reads index i of orders.", unknownCount]),
        (along(others: 1), ["Reads along 2 indexes.", unknownCount]),
        (.searchesForExtreme(in: "customers"), ["Finds the smallest or largest value in customers.", unknownCount]),
        (.readsUnknownPart(of: "orders"), ["Reads rows of orders.", unknownCount]),
        (.unknownStep("JUGGLE a"), ["This plan has a step BerryDB does not know: JUGGLE a"]),
        (.readsNoTable, ["This plan reads no ordinary table."]),
        (finds(["a"], .primaryKey), ["Finds rows of a by primary key."]),
        (finds(["a"], .named("i", coversTheRead: false), range: "x>?"),
         ["Finds rows of a by index i.", "Searching by x>? can still cover many rows."]),
        (finds(["a"]), ["Finds rows of a by index."]),
        (finds(["a", "b"]), ["Finds rows of a and b by index."]),
        (finds(["a", "b", "c"]), ["Finds rows of a, b and c by index."]),
        (finds(["a", "b", "c", "d"]), ["Finds rows by index in 4 places."]),
        (finds([]), ["Finds rows by index."]),
    ]

    private static let sentences = findings.map { (PlanSummary(finding: $0), $1) } + [
        (PlanSummary(finding: finds(["a"]), unmatched: ["o"], hidesTriggers: true), [
            "Finds rows of a by index.", "BerryDB could not tell which table o stands for.", "Triggers are not part of this plan.",
        ]),
        (PlanSummary(finding: finds(["a"]), unmatched: ["a", "o"]), [
            "Finds rows of a by index.", "BerryDB could not tell which tables these names stand for: a, o.",
        ]),
        (PlanSummary(finding: finds(["a"]), unmatched: ["main.a"], temporaryNamesakes: ["a"]), [
            "Finds rows of a by index.", "BerryDB could not tell which table main.a stands for.",
            "A temporary table or view has the same name: a.",
        ]),
    ]

    @Test func adviceIsNoPartOfTheNotes() throws {
        for (language, start) in [("en", "Fine for a small table."), ("vi", "Bảng nhỏ thì không sao.")] {
            let finding = PlanSummary.Finding.readsEveryRow(of: "orders")
            #expect(try PlanSummaryText(PlanSummary(finding: finding), engine: "SQLite", bundle: Self.bundle(language)).advice == nil)
            let summary = PlanSummary(finding: finding, advice: .init(table: "orders", column: "status"))
            let text = try PlanSummaryText(summary, engine: "SQLite", bundle: Self.bundle(language))
            #expect(text.notes.isEmpty)
            let advice = try #require(text.advice)
            #expect(advice.hasPrefix(start) && advice.contains("status"))
        }
    }

    @Test func english() throws {
        for (summary, expected) in Self.sentences {
            #expect(try text(summary) == expected)
        }
    }

    @Test func vietnamese() throws {
        #expect(try text(PlanSummary(finding: Self.rowByRow(["customers"], others: 2)), "vi") == [
            "Đọc customers theo từng dòng, không dùng index.", "2 bảng còn lại được tìm bằng index.",
            "Kế hoạch không cho biết phải đọc bao nhiêu dòng.",
        ])
        #expect(try text(PlanSummary(finding: Self.again(.table("reviews"), "customers")), "vi")
            == ["Đọc lại mọi dòng của reviews cho từng dòng lấy từ customers."])
        // Every combination has a sentence of its own, and none is left in
        // English or without its names.
        for (summary, english) in Self.sentences {
            let translated = try text(summary, "vi")
            #expect(translated.count == english.count)
            for sentence in english { #expect(!translated.contains(sentence)) }
            #expect(!translated.contains { $0.contains("%") })
        }
    }
}
