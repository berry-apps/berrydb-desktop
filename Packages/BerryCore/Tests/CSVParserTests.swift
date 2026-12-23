import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The forms of CSV that spreadsheets and other tools write, and the way back
/// from a file this app wrote.
@Suite("CSV forms")
struct CSVParserTests {
    /// RFC 4180 asks for CR LF, which Excel writes. Swift joins the two into
    /// one `Character`, so a comparison by `Character` finds neither.
    @Test(arguments: ["\n", "\r\n", "\r"])
    func everyLineEndingEndsARecord(ending: String) {
        let text = ["a,b", "1,\"x", "y\"", "", "2,z", ""].joined(separator: ending)
        let records = CSVParser.parse(text)
        #expect(records.map(\.fields) == [["a", "b"], ["1", "x\(ending)y"], ["2", "z"]])
        #expect(records.map(\.line) == [1, 2, 5])
    }

    @Test func lineEndingsMixInOneFile() {
        #expect(CSVParser.parse("a\nb\rc\r\nd").map(\.fields) == [["a"], ["b"], ["c"], ["d"]])
        #expect(CSVParser.parse("a\nb\rc\r\nd").map(\.line) == [1, 2, 3, 4])
    }

    /// With the mark in front, a quoted first name is not quoted any more and
    /// matches no column.
    @Test func theByteOrderMarkIsNoPartOfTheFirstName() {
        #expect(CSVParser.parse("\u{FEFF}\"id\",name\r\n1,x").map(\.fields) == [["id", "name"], ["1", "x"]])
    }

    /// A combining mark after a delimiter or a quote forms one `Character`
    /// with it.
    @Test func aCombiningMarkDoesNotHideADelimiter() {
        #expect(CSVParser.parse("a,\u{301}b\n\"\u{301}c\",d").map(\.fields) == [["a", "\u{301}b"], ["\u{301}c", "d"]])
    }

    @Test func aQuotedEmptyValueIsARow() {
        #expect(CSVParser.parse("v\n\"\"\n\n1").map(\.fields) == [["v"], [""], ["1"]])
    }

    @Test func aDelimiterAtTheEndLeavesAnEmptyField() {
        #expect(CSVParser.parse("1,\n2,").map(\.fields) == [["1", ""], ["2", ""]])
    }

    @Test func textAfterAClosingQuoteIsKept() {
        #expect(CSVParser.parse(#""a""b"c"d",e"#).map(\.fields) == [[#"a"bc"d""#, "e"]])
    }

    /// Every value the export writes is read back, whatever it holds.
    @Test(arguments: [",", ";", "\t"])
    func anExportedFileIsReadBack(delimiter: String) throws {
        let values = [
            "a\r\nb", "a\rb", "a\nb", "say \"hi\"", "\"\u{301}", "a,b;c\td", "a,\u{301}b", "Ấn 👩‍👩‍👧", "'x", " x ",
        ]
        var encoder = CSVRowEncoder(delimiter: delimiter, includeHeader: true)
        let header = encoder.begin(columns: values.map { ColumnMeta(name: $0, declaredType: "") })
        var file = try #require(header)
        file.append(encoder.encode(row: values.map(BerryValue.text)))
        let records = CSVParser.parse(String(decoding: file, as: UTF8.self), delimiter: try #require(delimiter.first))
        // Compared as bytes: `==` on strings takes equivalent texts as equal.
        #expect(records.map { $0.fields.map { Array($0.utf8) } } == [values, values].map { $0.map { Array($0.utf8) } })
    }
}
