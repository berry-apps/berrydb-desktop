import Foundation
import Testing

@testable import BerryDataSourceKit

@Suite("Filters of a collection")
struct DocumentFilterTests {
    private func mongo(_ text: String) throws -> BerryDocument? {
        try DocumentFilter.parse(text, kind: .document)
    }

    // MARK: Reading

    @Test func readsWhatTheShellTakes() throws {
        #expect(try mongo("{ age: { $gte: 18 }, 'a.b': \"x\" }") == .object([
            ("age", .object([("$gte", .int(18))])), ("a.b", .string("x")),
        ]))
        #expect(try mongo(#"{ name: /^a\/b[/]/i }"#) == .object([
            ("name", .bson(.regularExpression(pattern: "^a/b[/]", options: "i"))),
        ]))
        #expect(try mongo(#"{ _id: ObjectId('56e1fc72e0c917e9c4714161') }"#) == .object([
            ("_id", .objectID("56e1fc72e0c917e9c4714161")),
        ]))
        #expect(try mongo(#"{ n: NumberLong(5), at: ISODate("2026-01-31T09:30:00Z") }"#) == .object([
            ("n", .int64(5)), ("at", .date(milliseconds: 1_769_851_800_000)),
        ]))
    }

    @Test func readsExtendedJSON() throws {
        let filter = BerryDocument.object([
            ("_id", .objectID("56e1fc72e0c917e9c4714161")), ("price", .bson(.decimal128(Decimal128("19.90")!))),
            ("n", .int64(5)), ("big", .int(9_007_199_254_740_993)), ("ratio", .double(5)),
        ])
        let read = try #require(try mongo(ExtendedJSON.text(filter)))
        #expect(ExtendedJSON.text(read) == ExtendedJSON.text(filter))
        #expect(read == filter)
    }

    @Test(arguments: ["", "  \n", "{}", "{ }"])
    func aFilterThatLeavesNothingOutIsNone(text: String) throws {
        #expect(try mongo(text) == nil)
        #expect(try DocumentFilter.parse(text, kind: .search) == nil)
    }

    @Test(arguments: ["[1]", "5", "'a'"])
    func aFilterIsADocument(text: String) {
        #expect(throws: ExtendedJSONError.notADocument) { try mongo(text) }
    }

    /// The short forms belong to MongoDB. The other stores take JSON.
    @Test func theOtherStoresTakeJSON() throws {
        #expect(try DocumentFilter.parse(#"{"term": {"age": 5}}"#, kind: .search) == .object([
            ("term", .object([("age", .int(5))])),
        ]))
        #expect(throws: ExtendedJSONError.syntax(line: 1)) { try DocumentFilter.parse("{ age: 5 }", kind: .search) }
        #expect(throws: ExtendedJSONError.syntax(line: 1)) { try DocumentFilter.parse("{ 'age': 5 }", kind: .vector) }
        // A document is still typed with quotes.
        #expect(throws: ExtendedJSONError.syntax(line: 1)) { try ExtendedJSON.parseTyped("{ a: 1 }", replacing: .object([])) }
    }

    // MARK: Code on the server

    @Test(arguments: [
        (#"{ $where: "this.a > 1" }"#, "$where"),
        (#"{ $or: [{ a: 1 }, { $where: "true" }] }"#, "$where"),
        (#"{ $expr: { $function: { body: "f", args: [], lang: "js" } } }"#, "$function"),
        (#"{ a: { "$code": "f()" } }"#, "$code"),
    ])
    func codeOfMongoDBIsRefused(text: String, name: String) {
        #expect(throws: DocumentFilterError.runsCode(name)) { try mongo(text) }
    }

    @Test(arguments: [
        #"{"script": {"script": "doc['a'].value > 1"}}"#,
        #"{"bool": {"filter": [{"script": {"script": {"source": "true"}}}]}}"#,
        #"{"script_score": {"query": {"match_all": {}}, "script": {"source": "1"}}}"#,
    ])
    func scriptsOfElasticsearchAreRefused(text: String) {
        #expect(throws: DocumentFilterError.self) { try DocumentFilter.parse(text, kind: .search) }
    }

    @Test func aFieldCanBeCalledScript() throws {
        #expect(try DocumentFilter.parse(#"{"term": {"script": "x"}}"#, kind: .search) != nil)
        #expect(try DocumentFilter.parse(#"{"term": {"script": {"value": "x"}}}"#, kind: .search) != nil)
        #expect(try mongo("{ script: 1 }") != nil)
    }

    // MARK: Where a text cannot be read

    @Test(arguments: [
        ("{ a: }", 5), ("{ a 1 }", 4), ("{ \"é\": 1, b }", 12), ("{ a: 1", 6), (#"{ a: { "$oid": "12" } }"#, 2),
        (#"{ b: 1, $where: "x" }"#, 8),
    ])
    func thePlaceIsNamed(text: String, offset: Int) throws {
        do {
            _ = try mongo(text)
            Issue.record("\(text) was read")
        } catch {
            #expect(DocumentFilter.offset(of: error, in: text, kind: .document) == offset)
        }
    }

    @Test func aNameThatIsThereTwiceHasNoPlace() {
        let text = #"{ a: { "$oid": "12" }, b: { a: 1 } }"#
        #expect(ExtendedJSON.offset(ofName: "a", in: text) == nil)
        #expect(ExtendedJSON.offset(ofName: "b", in: text) != nil)
    }

    // MARK: By a value

    @Test func aValueKeepsItsType() {
        func matching(_ value: BerryDocument?) -> BerryDocument? { DocumentFilter.matching(["a", "b"], value, kind: .document) }
        let id = BerryDocument.objectID("56e1fc72e0c917e9c4714161")
        #expect(matching(id) == .object([("a.b", id)]))
        #expect(matching(.date(milliseconds: 5)) == .object([("a.b", .date(milliseconds: 5))]))
        #expect(matching(.null) == .object([("a.b", .object([("$type", .int(10))]))]))
        #expect(matching(nil) == .object([("a.b", .object([("$exists", .bool(false))]))]))
        let pattern = BerryDocument.bson(.regularExpression(pattern: "^a", options: ""))
        #expect(matching(pattern) == .object([("a.b", .object([("$eq", pattern)]))]))
        #expect(matching(.bson(.code("f()", scope: nil))) == nil)
    }

    /// `a.b` as a path is the field `b` of `a`.
    @Test func aNameWithADotIsNoPath() {
        let filter = DocumentFilter.matching(["a.b"], .int(1), kind: .document)
        #expect(filter?["$expr"]?["$eq"] == .array([
            .object([("$getField", .object([("$literal", .string("a.b"))]))]), .object([("$literal", .int(1))]),
        ]))
        #expect(DocumentFilter.matching(["x", "a.b"], .int(1), kind: .document) == nil)
    }

    @Test func theOtherStoresNameTheFieldsBelow() {
        #expect(DocumentFilter.matching(["_id"], .string("7"), kind: .search) == .object([
            ("ids", .object([("values", .array([.string("7")]))])),
        ]))
        #expect(DocumentFilter.matching(["_source", "a", "b"], .int(1), kind: .search) == .object([
            ("term", .object([("a.b", .int(1))])),
        ]))
        #expect(DocumentFilter.matching(["_score"], .double(1), kind: .search) == nil)
        #expect(DocumentFilter.matching(["id"], .int(7), kind: .vector) == .object([
            ("must", .array([.object([("has_id", .array([.int(7)]))])])),
        ]))
        // The id of a point that a document has as a negative number.
        #expect(DocumentFilter.matching(["id"], .int(-1), kind: .vector) == nil)
        #expect(DocumentFilter.matching(["payload", "tag"], .string("x"), kind: .vector) == .object([
            ("must", .array([.object([("key", .string("tag")), ("match", .object([("value", .string("x"))]))])])),
        ]))
        #expect(DocumentFilter.matching(["vector"], .vector([1]), kind: .vector) == nil)
    }

    @Test func aFurtherConditionKeepsTheFirst() {
        let one = BerryDocument.object([("a", .int(1))])
        let other = BerryDocument.object([("b", .int(2))]), same = BerryDocument.object([("a", .int(3))])
        #expect(DocumentFilter.combining(nil, one, kind: .document) == one)
        #expect(DocumentFilter.combining(one, other, kind: .document) == .object([("a", .int(1)), ("b", .int(2))]))
        #expect(DocumentFilter.combining(one, same, kind: .document) == .object([("$and", .array([one, same]))]))
        #expect(DocumentFilter.combining(one, other, kind: .vector) == .object([("must", .array([one, other]))]))
    }

    @Test func theReasonIsTranslated() throws {
        let path = try #require(dataSourceKitModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path))
        let error = DocumentFilterError.runsCode("$where")
        #expect(error.message(in: vietnamese) != error.localizedDescription)
        #expect(error.message(in: vietnamese).contains("$where"))
    }
}

@Suite("Shell text of a filter")
struct MongoShellTextTests {
    private static let values: [BerryDocument] = [
        .null, .bool(true), .int(5), .int(-5), .int(9_007_199_254_740_993), .int64(5), .double(1.5), .double(5), .double(-1e21),
        .double(1e-7), .double(.infinity), .double(.nan), .string("a\"b\\n\n\u{2028}é\u{1}"), .objectID("56e1fc72e0c917e9c4714161"),
        .date(milliseconds: 1_769_851_800_123), .date(milliseconds: -99_999_999_999_999), .date(milliseconds: 1_769_851_800_000),
        .binary(Data([0xFF, 0])), .binary(subtype: 4, Data(0..<16)), .binary(subtype: 5, Data([1])), .vector([0.5, -1]),
        .bson(.decimal128(Decimal128("19.90")!)), .bson(.timestamp(seconds: 1, increment: 2)), .bson(.minKey), .bson(.maxKey),
        .bson(.regularExpression(pattern: #"^a\d/"#, options: "i")), .bson(.regularExpression(pattern: "a", options: "x")),
        .array([.int(1), .object([("true", .int(1)), ("a b", .null)])]), .object([]),
    ]

    @Test(arguments: values)
    func theQueryTabReadsTheSameFilter(value: BerryDocument) throws {
        let filter = BerryDocument.object([("a.b", .object([("$eq", value)])), ("$or", .array([]))])
        let text = try #require(MongoShellText.find(collection: "users", filter: filter, sort: nil, limit: 500))
        let statement = try #require(try MongoShellParser.parse(text).first)
        guard case .query(.mongoFind(let collection, let read, nil, let limit)) = try MongoShellResolver.resolve(statement) else {
            Issue.record("not a find: \(text)")
            return
        }
        #expect(collection == "users" && limit == 500)
        #expect(ExtendedJSON.text(read) == ExtendedJSON.text(filter), "\(text)")
    }

    @Test func theOrderIsTheOneOfThePages() throws {
        let sort = DocumentSort(field: "age", ascending: false)
        let text = MongoShellText.find(collection: "users", filter: .object([]), sort: sort, limit: 500)
        #expect(text == "db.users.find({}).sort({ age: -1, _id: 1 }).limit(500)")
        let byID = DocumentSort(field: "_id", ascending: false)
        #expect(MongoShellText.find(collection: "users", filter: .object([]), sort: byID, limit: 5)?.contains("{ _id: -1 }") == true)
    }

    @Test(arguments: ["a-b", "fs.files", "1st", "getCollection", "a\"b"])
    func aNameThatIsNoIdentifierIsQuoted(name: String) throws {
        let text = try #require(MongoShellText.find(collection: name, filter: .object([]), sort: nil, limit: 1))
        #expect(text.hasPrefix("db.getCollection("))
        #expect(try MongoShellParser.parse(text).first?.collection == name)
    }

    /// The shell has no words for these, so the tab does not offer a query
    /// that would look for something else.
    @Test func aValueWithoutWordsIsNoQuery() {
        for value in [BSONValue.undefined, .symbol("a"), .dbPointer(namespace: "db.c", id: "56e1fc72e0c917e9c4714164")] {
            let filter = BerryDocument.object([("a", .bson(value))])
            #expect(MongoShellText.find(collection: "users", filter: filter, sort: nil, limit: 1) == nil)
        }
    }

    @Test func aBareNameIsStillAText() throws {
        let statement = try #require(try MongoShellParser.parse("db.users.find({ a: Number })").first)
        #expect(statement.calls[0].arguments == [.object([("a", .string("Number"))])])
    }
}
