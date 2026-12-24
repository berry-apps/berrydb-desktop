import BerryDriverKit
import Foundation
import Testing

@testable import BerryAI

@Suite("Plan payload")
struct PlanPayloadTests {
    private func xml(_ text: String) -> RawPlan {
        RawPlan(
            format: .sqlServerShowplanXML, columns: [ColumnMeta(name: "plan", declaredType: "")], rows: [[.text(text)]]
        )
    }

    private func postgres(_ lines: [String]) -> RawPlan {
        RawPlan(
            format: .postgresText, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "text")],
            rows: lines.map { [.text($0)] }
        )
    }

    private func cell(_ object: [String: Any]) throws -> String {
        try #require((object["rows"] as? [[Any]])?.first?.first as? String)
    }

    @Test func aPlanWithinTheLimitIsUnchanged() throws {
        let object = PlanPayload.object(for: xml("<ShowPlanXML/>"))
        #expect(try cell(object) == "<ShowPlanXML/>")
        #expect(object["columns"] as? [String] == ["plan"])
        #expect(object["truncated"] == nil && object["note"] == nil)

        let tree = PlanPayload.object(for: postgres(["Sort", "  ->  Seq Scan on t"]))
        let root = try #require((tree["plan"] as? [[String: Any]])?.first)
        #expect(root["text"] as? String == "Sort")
        #expect((root["children"] as? [[String: Any]])?.count == 1)
        #expect(tree["truncated"] == nil && tree["note"] == nil)
    }

    /// Two-byte characters, so that the limit can fall inside one.
    @Test(arguments: ["", "x"])
    func aLongXMLPlanSaysHowMuchIsCut(shift: String) throws {
        let text = "<Plan\(shift)>" + String(repeating: "<Op Name=\"\u{e9}\u{e9}\u{e9}\"/>", count: 5_000) + "</Plan>"
        let object = PlanPayload.object(for: xml(text))

        let kept = try cell(object)
        #expect(text.hasPrefix(kept))
        #expect(kept.hasSuffix("/>"))
        #expect(kept.utf8.count <= PlanPayload.byteLimit && kept.utf8.count > PlanPayload.byteLimit - 40)
        let locale = Locale(identifier: "en_US")
        let shown = kept.utf8.count.formatted(.number.locale(locale))
        let all = text.utf8.count.formatted(.number.locale(locale))
        #expect(object["truncated"] as? Bool == true)
        #expect((object["note"] as? String)?.contains("the first \(shown) of \(all) bytes") == true)
    }

    @Test func aLongTreeKeepsParentsAndCountsTheRest() throws {
        let line = String(repeating: "x", count: 960)
        let object = PlanPayload.object(for: postgres(["Append"] + (1...99).map { "  ->  \(line)\($0)" }))

        let root = try #require((object["plan"] as? [[String: Any]])?.first)
        #expect(root["text"] as? String == "Append")
        #expect((root["children"] as? [[String: Any]])?.count == 59)
        #expect(object["note"] as? String == "The plan is cut: 60 of 100 lines are shown.")
    }

    @Test func rowsPastTheLimitAreCounted() {
        let plan = RawPlan(
            format: .sqlServerShowplanXML, columns: [ColumnMeta(name: "a", declaredType: "")],
            rows: Array(repeating: [.text(String(repeating: "y", count: 1_000))], count: 1_500)
        )
        let object = PlanPayload.object(for: plan)
        #expect((object["rows"] as? [[Any]])?.count == 60)
        #expect(object["note"] as? String == "The plan is cut: 60 of 1,500 lines are shown.")
    }

    /// The AI service takes 256 KiB for one tool result, counted as JSON.
    @Test func aPlanFullOfQuotesStaysBelowTheLimitOfAToolResult() throws {
        let object = PlanPayload.object(for: xml(String(repeating: "\"", count: 100_000)))
        #expect(try JSONSerialization.data(withJSONObject: object).count < 256 * 1024)
    }
}
