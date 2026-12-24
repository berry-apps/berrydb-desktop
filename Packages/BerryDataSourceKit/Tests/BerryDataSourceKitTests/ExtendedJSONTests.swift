import Foundation
import Testing

@testable import BerryDataSourceKit

/// The expected texts of single types are the relaxed forms of MongoDB's
/// `bson-corpus`
/// (https://github.com/mongodb/specifications/tree/master/source/bson-corpus).
@Suite("Extended JSON")
struct ExtendedJSONTests {
    private static let oid = "56e1fc72e0c917e9c4714161"

    static let values: [(BerryDocument, String)] = [
        (.null, "null"),
        (.bool(true), "true"),
        (.int(42), "42"),
        (.int(9_000_000_000), "9000000000"),
        (.int(.min), "-9223372036854775808"),
        (.int64(1), #"{"$numberLong":"1"}"#),
        (.double(5), "5.0"),
        (.double(-0.0), "-0.0"),
        (.double(1.0001220703125), "1.0001220703125"),
        (.double(1.2345678921232e18), "1.2345678921232e+18"),
        (.double(.nan), #"{"$numberDouble":"NaN"}"#),
        (.double(-.infinity), #"{"$numberDouble":"-Infinity"}"#),
        (.string("a\"\\\n\u{1}é\u{2028}"), #""a\"\\\n\u0001é\u2028""#),
        (.objectID(oid), #"{"$oid":"56e1fc72e0c917e9c4714161"}"#),
        (.date(milliseconds: 0), #"{"$date":"1970-01-01T00:00:00Z"}"#),
        (.date(milliseconds: 1_356_351_330_501), #"{"$date":"2012-12-24T12:15:30.501Z"}"#),
        (.date(milliseconds: 1_356_351_330_001), #"{"$date":"2012-12-24T12:15:30.001Z"}"#),
        (.date(milliseconds: 951_782_400_000), #"{"$date":"2000-02-29T00:00:00Z"}"#),
        (.date(milliseconds: -284_643_869_501), #"{"$date":{"$numberLong":"-284643869501"}}"#),
        (.date(milliseconds: 253_402_300_799_999), #"{"$date":"9999-12-31T23:59:59.999Z"}"#),
        (.date(milliseconds: 253_402_300_800_000), #"{"$date":{"$numberLong":"253402300800000"}}"#),
        (.date(milliseconds: .max), #"{"$date":{"$numberLong":"9223372036854775807"}}"#),
        (.binary(Data([0xFF, 0xFF])), #"{"$binary":{"base64":"//8=","subType":"00"}}"#),
        (.binary(subtype: 0x80, Data([0xFF, 0xFF])), #"{"$binary":{"base64":"//8=","subType":"80"}}"#),
        (.vector([127, 7]), #"{"$binary":{"base64":"JwAAAP5CAADgQA==","subType":"09"}}"#),
        (.binary(subtype: 4, Data(0..<16)), #"{"$uuid":"00010203-0405-0607-0809-0a0b0c0d0e0f"}"#),
        (.bson(.decimal128(Decimal128("19.90")!)), #"{"$numberDecimal":"19.90"}"#),
        (.bson(.regularExpression(pattern: "ab/cd", options: "im")),
         #"{"$regularExpression":{"pattern":"ab/cd","options":"im"}}"#),
        (.bson(.timestamp(seconds: 4_294_967_295, increment: 42)), #"{"$timestamp":{"t":4294967295,"i":42}}"#),
        (.bson(.code("f()", scope: nil)), #"{"$code":"f()"}"#),
        (.bson(.code("f()", scope: .object([("x", .int64(1))]))), #"{"$code":"f()","$scope":{"x":{"$numberLong":"1"}}}"#),
        (.bson(.symbol("b")), #"{"$symbol":"b"}"#),
        (.bson(.dbPointer(namespace: "b", id: oid)), #"{"$dbPointer":{"$ref":"b","$id":{"$oid":"\#(oid)"}}}"#),
        (.bson(.undefined), #"{"$undefined":true}"#),
        (.bson(.minKey), #"{"$minKey":1}"#),
        (.bson(.maxKey), #"{"$maxKey":1}"#),
        (.array([.int(1), .array([])]), "[1,[]]"),
        (.object([("z", .int(1)), ("a", .object([])), ("z", .int(2))]), #"{"z":1,"a":{},"z":2}"#),
        // Documents whose own field names look like a type or are a DBRef.
        (.object([("$oid", .string("x"))]), #"{"$document":{"$oid":"x"}}"#),
        (.object([("$document", .object([("$date", .int(1))]))]), #"{"$document":{"$document":{"$document":{"$date":1}}}}"#),
        (.object([("$ref", .string("c")), ("$id", .objectID(oid))]), #"{"$ref":"c","$id":{"$oid":"\#(oid)"}}"#),
        (.object([("$type", .string("string"))]), #"{"$type":"string"}"#),
    ]

    @Test(arguments: values) func aValueIsReadBackFromItsText(value: BerryDocument, text: String) throws {
        #expect(ExtendedJSON.text(value) == text)
        #expect(try ExtendedJSON.parse(text) == value)
        #expect(try ExtendedJSON.parse(ExtendedJSON.text(value, indented: true)) == value)
    }

    @Test func aPersonReadsOneFieldALineWithEachTypeOnOneLine() {
        let document = BerryDocument.object([
            ("_id", .objectID(Self.oid)), ("at", .date(milliseconds: 0)), ("tags", .array([.string("a")])), ("none", .array([])),
        ])
        #expect(ExtendedJSON.text(document, indented: true) == """
        {
          "_id": {"$oid": "56e1fc72e0c917e9c4714161"},
          "at": {"$date": "1970-01-01T00:00:00Z"},
          "tags": [
            "a"
          ],
          "none": []
        }
        """)
    }

    /// A date of birth is not to be edited as a number of milliseconds.
    @Test(arguments: [
        (-1, "1969-12-31T23:59:59.999Z"), (-284_643_869_501, "1960-12-24T12:15:30.499Z"),
        (-62_135_596_800_000, "0001-01-01T00:00:00Z"), (-62_167_219_200_000, "0000-01-01T00:00:00Z"),
    ] as [(Int64, String)]) func aPersonReadsADateBefore1970AsText(milliseconds: Int64, text: String) throws {
        let date = BerryDocument.date(milliseconds: milliseconds)
        #expect(ExtendedJSON.text(date, indented: true) == #"{"$date": "\#(text)"}"#)
        #expect(try ExtendedJSON.parse(ExtendedJSON.text(date, indented: true)) == date)
    }

    @Test func aDateBeforeTheYearZeroStaysANumber() {
        #expect(ExtendedJSON.text(.date(milliseconds: -62_167_219_200_001), indented: true)
            == #"{"$date": {"$numberLong": "-62167219200001"}}"#)
    }

    @Test(arguments: [
        (#"{"$numberInt": "42"}"#, BerryDocument.int(42)),
        (#"{"$numberLong": "9000000000"}"#, .int(9_000_000_000)),
        (#"{"$numberDouble": "1.0"}"#, .double(1)),
        (#"{"$date": {"$numberLong": "1356351330501"}}"#, .date(milliseconds: 1_356_351_330_501)),
        (#"{"$date": "2012-12-24T19:15:30.501+07:00"}"#, .date(milliseconds: 1_356_351_330_501)),
        (#"{"$date": "2012-12-24T07:45:30.5019-0430"}"#, .date(milliseconds: 1_356_351_330_501)),
        (#"{"$date": "2012-12-24"}"#, .date(milliseconds: 1_356_307_200_000)),
        (#"{"$oid": "56E1FC72E0C917E9C4714161"}"#, .objectID("56e1fc72e0c917e9c4714161")),
        (#"{"$regularExpression": {"pattern": "a", "options": "mix"}}"#,
         .bson(.regularExpression(pattern: "a", options: "imx"))),
        ("123456789012345678901", .double(123_456_789_012_345_678_901)),
        (#""\ud83d\ude00\/""#, .string("😀/")),
        (" [ 1 , 2 ] \n", .array([.int(1), .int(2)])),
    ]) func otherSpellingsAreReadToo(text: String, value: BerryDocument) throws {
        #expect(try ExtendedJSON.parse(text) == value)
    }

    /// The first group is the `parseErrors` of the corpus' `top.json`.
    @Test(arguments: [
        #"{"$regularExpression": {"pattern": "abc"}}"#, #"{"$regularExpression": {"pattern": 42, "options": ""}}"#,
        #"{"$regularExpression": {"pattern": "b\u0000", "options": "i"}}"#,
        #"{"$oid": 42}"#, #"{"$oid": "56e1fc72e0c917e9c4714161", "unrelated": true}"#,
        #"{"$numberInt": 42}"#, #"{"$numberLong": 42}"#, #"{"$numberDouble": 42}"#, #"{"$numberDecimal": 42}"#,
        #"{"$binary": {"base64": "", "subType": 0}}"#, #"{"$binary": {"base64": "//8="}}"#,
        #"{"$code": 42}"#, #"{"$code": "", "$scope": 42}"#, #"{"$code": "", "unrelated": true}"#,
        #"{"$timestamp": 42}"#, #"{"$timestamp": {"t": "123456789", "i": 42}}"#, #"{"$timestamp": {"t": 1}}"#,
        #"{"$date": 42}"#, #"{"$date": {"$numberLong": "1"}, "unrelated": true}"#,
        #"{"$minKey": true}"#, #"{"$maxKey": 0}"#,
        #"{"$dbPointer": {"a": 1, "$id": {"$oid": "56e1fc72e0c917e9c4714161"}, "$ref": "b"}}"#,

        #"{"$oid": "56e1"}"#, #"{"$oid": "56e1fc72e0c917e9c471416g"}"#, #"{"$numberInt": "3000000000"}"#,
        #"{"$numberDouble": "0x10"}"#, #"{"$date": "yesterday"}"#, #"{"$date": "2026-02-29"}"#,
        #"{"$date": "2026-13-01"}"#, #"{"$date": "2026-01-31T09:30:00"}"#, #"{"$date": "2026-01-31T24:00:00Z"}"#,
        #"{"$uuid": "73ffd264"}"#,
    ]) func aWrongValueNamesItsFieldAndShowsHowToWriteIt(value: String) {
        let error = #expect(throws: ExtendedJSONError.self) { try ExtendedJSON.parse(#"{"when": \#(value)}"#) }
        guard case .value(field: "when", let marker)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(value.contains(marker))
        #expect(error?.localizedDescription.contains("when") == true)
        #expect(error?.localizedDescription.contains(#"{"\#(marker)": "#) == true)
    }

    @Test(arguments: [
        ("", 1), ("{\n  \"a\": 1\n  \"b\": 2\n}", 3), ("{\n\"a\": tru\n}", 2), ("{\"a\": 1,}", 1), ("[1] 2", 1),
        ("{\u{201C}a\u{201D}: 1}", 1), ("01", 1), ("1.", 1), ("-", 1), ("\"a", 1), ("\"\\x\"", 1),
        ("\"\\ud83d\"", 1), ("1e999", 1), ("{\n\"at\": ISODate(\"2026-01-31\")}", 2),
    ]) func brokenJSONNamesTheLine(text: String, line: Int) {
        #expect(throws: ExtendedJSONError.syntax(line: line)) { try ExtendedJSON.parse(text) }
    }

    @Test func aDeeplyNestedTextIsRefused() {
        let text = String(repeating: "[", count: 100_000)
        #expect(throws: ExtendedJSONError.tooDeep) { try ExtendedJSON.parse(text) }
    }

    @Test func everyMessageIsInVietnameseToo() throws {
        let path = try #require(dataSourceKitModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path))
        let errors: [ExtendedJSONError] = [
            .syntax(line: 3), .tooDeep, .notADocument, .nullCharacter, .unknownType("$dat"),
            .value(field: "when", marker: "$date"), .value(field: "when", marker: "$oid"),
            .value(field: "when", marker: "$uuid"),
        ]
        for error in errors { #expect(error.message(in: vietnamese) != error.localizedDescription) }
        #expect(ExtendedJSONError.value(field: "when", marker: "$uuid").message(in: vietnamese)
            == #"“when” không phải giá trị $uuid hợp lệ. Hãy viết dạng {"$uuid": "73ffd264-44b3-4c69-90e8-e7d1dfc035d4"}."#)
    }

    // MARK: Typed by a person

    @Test func onlyOneDocumentCanBeTyped() {
        for text in ["[1]", "5", #"{"$oid": "56e1fc72e0c917e9c4714161"}"#] {
            #expect(throws: ExtendedJSONError.notADocument) { try ExtendedJSON.parseTyped(text, replacing: .object([])) }
        }
    }

    /// The forms the shell tab takes. A backup holds none of them, so
    /// `parse` still refuses them.
    @Test(arguments: [
        (#"ISODate("2026-01-31T09:30:00Z")"#, BerryDocument.date(milliseconds: 1_769_851_800_000)),
        (#"new Date( "2026-01-31T09:30:00Z" )"#, .date(milliseconds: 1_769_851_800_000)),
        (#"ObjectId("56e1fc72e0c917e9c4714161")"#, .objectID("56e1fc72e0c917e9c4714161")),
        (#"NumberLong("42")"#, .int64(42)), (#"NumberDecimal("19.90")"#, .bson(.decimal128(Decimal128("19.90")!))),
        (#"UUID("00010203-0405-0607-0809-0a0b0c0d0e0f")"#, .binary(subtype: 4, Data(0..<16))),
    ]) func theFormsOfTheShellCanBeTyped(text: String, value: BerryDocument) throws {
        let document = #"{"list": [\#(text)], "v": \#(text)}"#
        #expect(try ExtendedJSON.parseTyped(document, replacing: .object([]))
            == .object([("list", .array([value])), ("v", value)]))
        #expect(throws: ExtendedJSONError.syntax(line: 1)) { try ExtendedJSON.parse(document) }
    }

    @Test func aWrongShellFormIsNamedWithItsField() {
        #expect(throws: ExtendedJSONError.value(field: "at", marker: "$date")) {
            try ExtendedJSON.parseTyped(#"{"at": ISODate("31/01/2026")}"#, replacing: .object([]))
        }
        for text in [#"{"at": ISODate()}"#, #"{"at": ISODate("2026-01-31"}"#, #"{"at": Foo("x")}"#, #"{"at": new ObjectId}"#] {
            #expect(throws: ExtendedJSONError.syntax(line: 1)) { try ExtendedJSON.parseTyped(text, replacing: .object([])) }
        }
    }

    @Test func aMisspelledTypeIsRefusedUnlessTheDocumentHadThatField() throws {
        let text = #"{"at": [{"$dat": "2026-01-31"}]}"#
        #expect(throws: ExtendedJSONError.unknownType("$dat")) {
            try ExtendedJSON.parseTyped(text, replacing: .object([]))
        }
        let opened = try ExtendedJSON.parse(text)
        #expect(try ExtendedJSON.parseTyped(text, replacing: opened) == opened)
        let reference = #"{"owner": {"$ref": "users", "$id": 1, "$db": "app"}}"#
        #expect(throws: Never.self) { try ExtendedJSON.parseTyped(reference, replacing: .object([])) }
    }
}
