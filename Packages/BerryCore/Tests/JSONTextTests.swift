import Foundation
import Testing

@testable import BerryCore

@Suite("JSON text")
struct JSONTextTests {
    /// What a parsed document would lose: digits, repeated keys, their order
    /// and escapes.
    @Test func layingOutChangesOnlyWhiteSpace() throws {
        let text = #"{"b":12345678901234567890.1200e+05,"a":[1.0,-0,{}],"b":"é\u00e9 \/ , :\"","c":[],"d":{"x":null,"y":[true,[false]]}}"#
        let indented = try #require(JSONText.laidOut(text, .indented))
        #expect(indented == #"""
            {
              "b": 12345678901234567890.1200e+05,
              "a": [
                1.0,
                -0,
                {}
              ],
              "b": "é\u00e9 \/ , :\"",
              "c": [],
              "d": {
                "x": null,
                "y": [
                  true,
                  [
                    false
                  ]
                ]
              }
            }
            """#)
        #expect(JSONText.laidOut(indented, .compact) == text)
        #expect(JSONText.laidOut(indented, .indented) == indented)
    }

    @Test(arguments: ["0", "-1.5E-3", #""text""#, "null", " [ ] ", "\t{\r\n}", "[[[]]]", #"{"":0}"#, #""\ud800""#])
    func isValid(text: String) {
        #expect(JSONText.problem(in: text) == nil)
        #expect(JSONText.laidOut(text, .compact) != nil)
    }

    @Test(arguments: [
        ("", .noValue, 1, 1), ("  \n ", .noValue, 2, 2), ("{\n  \"é\": 1\n  \"b\": 2\n}", .noComma, 3, 3),
        ("[1 2]", .noComma, 1, 4), (#"{"a" 1}"#, .noColon, 1, 6), ("{a: 1}", .noKey, 1, 2), (#"{"a": 1, 2}"#, .noKey, 1, 10),
        (#"{"é😀": 1,}"#, .commaAtEnd, 1, 9), ("[1,\n]", .commaAtEnd, 1, 3), ("[,1]", .noValue, 1, 2),
        ("[1,,2]", .noValue, 1, 4), (#"{"a": True}"#, .badWord, 1, 7), ("nul", .badWord, 1, 1), ("NaN", .badWord, 1, 1),
        ("[01]", .badNumber, 1, 2), ("1.", .badNumber, 1, 1), ("-", .badNumber, 1, 1), ("1e", .badNumber, 1, 1), ("0x1", .badNumber, 1, 1),
        ("+1", .noValue, 1, 1), (#"["\x"]"#, .badEscape, 1, 3), (#""\u12g4""#, .badEscape, 1, 2), ("\"a\tb\"", .controlCharacter, 1, 3),
        ("[\"a,\n1]", .unclosedString, 1, 2), (#""a\"#, .unclosedString, 1, 1), ("[1", .unclosedArray, 1, 3), ("{\"a\": 1", .unclosedObject, 1, 8),
        ("{} x", .textAfterEnd, 1, 4), ("[1]]", .textAfterEnd, 1, 4), ("[1}", .noComma, 1, 3), (#"{"a":}"#, .noValue, 1, 6), ("'a'", .noValue, 1, 1),
    ] as [(String, JSONText.Problem.Reason, Int, Int)])
    func namesTheProblemAndItsPlace(text: String, reason: JSONText.Problem.Reason, line: Int, column: Int) {
        let problem = JSONText.problem(in: text)
        #expect(problem?.reason == reason, "\(text)")
        #expect(problem?.line == line && problem?.column == column, "\(text): \(String(describing: problem))")
        #expect(JSONText.laidOut(text, .indented) == nil)
    }

    @Test func thePlaceIsAlsoGivenAsATextViewCounts() {
        #expect(JSONText.problem(in: "[\"😀\",\n x]")?.offset == 8)
    }

    /// The parser of the system is the judge of what is valid, except for a
    /// comma before a closing bracket: it takes one, which the standard and
    /// the databases do not (https://www.rfc-editor.org/rfc/rfc8259#section-5).
    @Test func agreesWithTheSystem() {
        var state: UInt64 = 1
        // Knuth's multiplier, so that every run checks the same texts.
        func next(_ count: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int(state >> 33) % count
        }
        let parts = ["{", "}", "[", "]", ",", ":", "\"a\"", "1", "-0.5e3 ", "true", "null", " ", "\n", "\"\\n\"", "01", "tru"]
        for _ in 0..<20_000 {
            let text = (0..<(1 + next(9))).map { _ in parts[next(parts.count)] }.joined()
            let packed = text.filter { !$0.isWhitespace }
            if packed.contains(",]") || packed.contains(",}") {
                #expect(JSONText.problem(in: text) != nil, "\(text)")
                continue
            }
            let isValid = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)) != nil
            #expect((JSONText.problem(in: text) == nil) == isValid, "\(text)")
        }
    }

    @Test func theExtentCountsLevelsAndValues() {
        func extent(_ text: String) -> [Int]? { JSONText.extent(of: Data(text.utf8)).map { [$0.levels, $0.values] } }
        #expect(extent("7") == [0, 1] && extent("[]") == [1, 1])
        #expect(extent(#"{"a": [1, "[[", {"b": null}], "c": {}}"#) == [3, 7])
        #expect(extent("") == nil && extent("[1") == nil && extent("[1,]") == nil)
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        #expect(extent(deep) == [100_000, 100_000])
    }

    @Test func aDeepDocumentIsCheckedAndLeftAsItIs() {
        let deep = String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)
        #expect(JSONText.problem(in: deep) == nil)
        #expect(JSONText.laidOut(deep, .indented) == nil)
    }
}
