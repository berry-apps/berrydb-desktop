import Foundation
import Testing

@testable import BerryCore

@Suite("Ordered JSON")
struct OrderedJSONTests {
    /// The parts below `part`, written with every name and in their order.
    private func outline(_ json: OrderedJSON, _ part: Int = 0) -> String {
        let name = json.parts[part].name.map { "\($0): " } ?? ""
        let inner = json.children(of: part).map { outline(json, $0) }.joined(separator: ", ")
        switch json.parts[part].kind {
        case .object: return "\(name){\(inner)}"
        case .array: return "\(name)[\(inner)]"
        case .string: return "\(name)'\(json.text(of: part))'"
        case .number, .word: return "\(name)\(json.text(of: part))"
        }
    }

    @Test(arguments: [
        (#"{"b": 1, "a": [true, null, "x"], "c": {}}"#, "{b: 1, a: [true, null, 'x'], c: {}}"),
        // MariaDB repeats `table` for each table of a join.
        (#"{"table": {"n": 1}, "table": {"n": 2}}"#, "{table: {n: 1}, table: {n: 2}}"),
        ("[0.10, 1e+10, -0, 12345678901234567890.125]", "[0.10, 1e+10, -0, 12345678901234567890.125]"),
        (" [ ] ", "[]"), ("\"only\"", "'only'"), ("[[], [[1]], 2]", "[[], [[1]], 2]"),
        (#"["\"q\" \\ \/ \n\t\u00e9 \ud83c\udf53 \ud83c!"]"#, "['\"q\" \\ / \n\té 🍓 \u{FFFD}!']"),
        ("{\"naïve 🍓\": \"tiếng Việt\"}", "{naïve 🍓: 'tiếng Việt'}"),
    ])
    func keepsWhatWasWritten(json: String, expected: String) throws {
        #expect(outline(try OrderedJSON(json)) == expected)
    }

    @Test func thePartsKeepTheirSource() throws {
        let json = try OrderedJSON(#"{"keys": ["a\tb",  "c"], "n": 1.50}"#)
        #expect(json.children(of: 0).map(json.source(of:)) == [#"["a\tb",  "c"]"#, "1.50"])
    }

    @Test(arguments: [
        "", " ", "{", "[1,]", "{,}", "[,1]", #"{"a"}"#, #"{"a":}"#, #"{a: 1}"#, "[1 2]", "[1]]", "[1}", "01", "1.", "-",
        "1e", "+1", ".5", "tru", "nulls", "\"open", #""\x""#, #""\u12g4""#, #""\u12"#, "\"a\nb\"", "[1] 2", "NaN",
    ])
    func refusesWhatIsNotJSON(text: String) {
        #expect(throws: OrderedJSON.Failure.self) { _ = try OrderedJSON(text) }
    }

    @Test func refusesADocumentThatWasCutOffAnywhere() throws {
        let whole = #"[{"Plan": {"Node Type": "Seq \"x\"", "Total Cost": -1.5e3, "Plans": [{}, []], "on": true}}]"#
        _ = try OrderedJSON(whole)
        for length in 0..<whole.count {
            #expect(throws: OrderedJSON.Failure.self, "\(length)") { _ = try OrderedJSON(String(whole.prefix(length))) }
        }
        #expect(throws: OrderedJSON.Failure.notWellFormed(offset: 3)) { _ = try OrderedJSON("[1 2]") }
    }

    @Test func readsTwoThousandLevelsAndNoMore() async throws {
        func nested(_ levels: Int) -> String {
            String(repeating: #"{"a":["#, count: levels / 2) + String(repeating: "]}", count: levels / 2)
        }
        // On a task, whose thread has a small stack.
        let count = try await Task.detached { try OrderedJSON(nested(2_000)).parts.count }.value
        #expect(count == 2_000)
        #expect(throws: OrderedJSON.Failure.tooDeep) { _ = try OrderedJSON(nested(2_002)) }
    }
}
