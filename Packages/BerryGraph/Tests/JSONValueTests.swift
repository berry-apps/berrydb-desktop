import BerryGraph
import Foundation
import Testing

/// Without `@testable`, so what is not public does not compile here.
@Suite("Any JSON")
struct JSONValueTests {
    @Test func aValueIsWrittenAsItWasRead() throws {
        let text = #"{"big":12345678901234567890,"list":[1,true,null,"a"],"part":{"weight":0.1}}"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try String(decoding: encoder.encode(value), as: UTF8.self) == text)
    }

    @Test func everyTextIsReplacedAndNoKey() {
        let value = JSONValue.object(["a": .array([.string("a"), .number(1)]), "b": .object(["a": .string("a")]), "c": .null])
        let replaced = JSONValue.object(["a": .array([.string("x"), .number(1)]), "b": .object(["a": .string("x")]), "c": .null])
        #expect(value.replacingTexts { $0 == "a" ? "x" : $0 } == replaced)
    }
}
