import Foundation
import Testing

@testable import BerryAI

/// The error of a tool reaches the model as it was, whatever is in it.
@Suite("Answer of a failed tool")
struct ToolOutcomeTests {
    private func message(of outcome: ToolOutcome) throws -> String {
        let json = try #require(outcome.resultJSON)
        // As the transport reads it before it sends it.
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String]
        return try #require(object?["error"])
    }

    @Test(arguments: [
        "ERROR: syntax error at or near \"FORM\"\nLINE 1: SELECT * FORM t\n                 ^",
        "a\ttab, a \\ backslash and \\n written out",
        "a bell \u{07}, a null \u{00}, a return \r\nand an escape \u{1B}[0m",
        "/a/path/to.sql", "Không tìm thấy bảng “đơn_hàng”", "",
    ])
    func theMessageArrivesUnchanged(text: String) throws {
        let outcome = ToolOutcome.failed(text)
        #expect(outcome.status == "error")
        #expect(try message(of: outcome) == text)
    }

    @Test func aVeryLongMessageSaysThatItWasCut() throws {
        let text = String(repeating: "é\n", count: ToolOutcome.longestMessage)
        let shown = try message(of: .failed(text))
        #expect(shown.count < ToolOutcome.longestMessage + 100)
        #expect(shown.hasPrefix(String(text.prefix(ToolOutcome.longestMessage))))
        #expect(shown.hasSuffix("(cut, \(text.count) characters in all)"))
    }
}
