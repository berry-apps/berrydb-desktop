import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("Vector queries")
struct VectorQueryTests {
    private static let title = VectorField(name: "title", kind: .dense, size: 2, distance: "Cosine")
    private static let words = VectorField(name: "words", kind: .sparse)
    private static let pages = VectorField(name: "pages", kind: .multi, size: 2, distance: "Euclid")
    private static let bytes = VectorField(name: "bytes", kind: .dense, size: 2, datatype: "uint8")
    private static let halves = VectorField(name: "halves", kind: .dense, size: 2, datatype: "float16")
    private static let plain = VectorField(name: nil, kind: .dense, size: 2)

    @Test func whatFitsIsNotRefused() {
        let fields = [Self.plain, Self.title, Self.words, Self.pages, Self.bytes, Self.halves]
        let queries: [VectorQuery] = [
            [1, 2], VectorQuery(.dense([0.5, 1]), using: "title"), VectorQuery(.point(.number(1)), using: "words"),
            VectorQuery(.sparse(indices: [9, 1], values: [1, 2]), using: "words"),
            VectorQuery(.multi([[1, 2], [3, 4], [5, 6]]), using: "pages"), VectorQuery(.dense([1, 2]), using: "pages"),
            VectorQuery(.dense([0, 255]), using: "bytes"), VectorQuery(.dense([-65_504, 0.1]), using: "halves"),
        ]
        for query in queries { #expect(query.refusal(by: fields) == nil, "\(query)") }
    }

    @Test func whatDoesNotFitIsNamed() {
        func refusal(_ target: VectorQuery.Target, _ field: VectorField) -> QueryRefusal? {
            VectorQuery(target, using: field.name).refusal(by: [Self.title, field])
        }
        #expect(refusal(.dense([1, 2, 3]), Self.plain) == .vectorLength(expected: 2, actual: 3))
        #expect(refusal(.dense([1]), Self.pages) == .vectorLength(expected: 2, actual: 1))
        #expect(refusal(.multi([[1, 2], [1]]), Self.pages) == .vectorLength(expected: 2, actual: 1))
        #expect(refusal(.multi([]), Self.pages) == .vectorLength(expected: 2, actual: 0))
        #expect(refusal(.multi([[1, 2]]), Self.plain) == .vectorOfOtherKind(.dense))
        #expect(refusal(.dense([1, 2]), Self.words) == .vectorOfOtherKind(.sparse))
        #expect(refusal(.sparse(indices: [1], values: [1]), Self.pages) == .vectorOfOtherKind(.multi))
        #expect(refusal(.sparse(indices: [1, 2], values: [1]), Self.words) == .sparseVectorIsUneven)
        #expect(refusal(.sparse(indices: [1, 1], values: [1, 2]), Self.words) == .sparseVectorIsUneven)
        #expect(refusal(.dense([.infinity, 1]), Self.plain) == .numberTooLarge(type: "float32"))
        #expect(refusal(.dense([70_000, 1]), Self.halves) == .numberTooLarge(type: "float16"))
        for number: Float in [0.5, -1, 256] { #expect(refusal(.dense([number, 1]), Self.bytes) == .numberIsNoByte) }
    }

    @Test func theVectorHasToBeOneOfTheCollection() {
        let query = VectorQuery(.point(.number(1)))
        #expect(query.refusal(by: []) == .collectionHasNoVectors)
        #expect(query.refusal(by: [Self.title, Self.words]) == .vectorNotChosen(["title", "words"]))
        let other = VectorQuery(.point(.number(1)), using: "tite")
        #expect(other.refusal(by: [Self.title, Self.words]) == .unknownVector("tite", known: ["title", "words"]))
        #expect(QueryRefusal.unknownVector("tite", known: ["title", "words"]).message.contains("title, words"))
        #expect(QueryRefusal.vectorLength(expected: 768, actual: 3).message.contains("768"))
    }

    /// A document has no whole number above `Int64.max`.
    @Test func everyIDOfAPointSurvives() throws {
        for id in ["0", "9223372036854775808", "18446744073709551615", "5c56c793-69f3-4fbf-87e6-c4bf54c28c26"] {
            let point = try #require(PointID(id))
            #expect(point.text == id)
            #expect(PointID(point.document) == point)
            let json = try JSONSerialization.data(withJSONObject: [point.jsonObject])
            let read = try #require(try JSONSerialization.jsonObject(with: json) as? [Any])
            #expect(PointID(jsonObject: read[0]) == point)
        }
        #expect(PointID("5c56c79369f34fbf87e6c4bf54c28c26") != nil)
        for text in ["", "-1", "18446744073709551616", "1.5", "abc"] { #expect(PointID(text) == nil, "\(text)") }
        #expect(PointID(BerryDocument.double(1)) == nil)
        #expect(PointID(jsonObject: true) == nil)
    }
}
