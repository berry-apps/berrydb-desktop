import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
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

    /// CR LF and LF mix. A bare CR ends a record only in a file whose first
    /// record ends in one: elsewhere it is part of a value, and what is
    /// behind it would land in the first column of a row of its own.
    @Test func lineEndingsMixInOneFile() {
        #expect(CSVParser.parse("a\nb\r\nc").map(\.fields) == [["a"], ["b"], ["c"]])
        #expect(CSVParser.parse("a,b\n1,x\ry\n2,z").map(\.fields) == [["a", "b"], ["1", "x\ry"], ["2", "z"]])
        #expect(CSVParser.parse("a,b\r\n1,x\ry\r\n2,z").map(\.fields) == [["a", "b"], ["1", "x\ry"], ["2", "z"]])
        #expect(CSVParser.parse("a,b\r1,x\r\n2,z").map(\.fields) == [["a", "b"], ["1", "x"], ["2", "z"]])
        // CR LF written through a program that turned each LF into CR LF.
        #expect(CSVParser.parse("a,b\r\r\n1,x\r\r\n").map(\.fields) == [["a", "b"], ["1", "x"]])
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

    // MARK: The column's type decides

    /// An imported value is text for the server to convert, so digits in a
    /// text column stay as they are written.
    @Test func importedDigitsStayText() {
        let sql = CSVImporter.insertSQL(
            [CSVParser.Record(line: 2, fields: ["00123", "1e5"])], into: TableRef(name: "t"),
            mapping: [
                .init(csvIndex: 0, tableColumn: "code", catalogType: "varchar(20)"),
                .init(csvIndex: 1, tableColumn: "n", catalogType: "integer"),
            ],
            treatEmptyAsNull: true, dialect: TestSQLDialect()
        )
        #expect(sql.hasSuffix("('00123', '1e5')"))
    }

    /// MySQL stores the character code of a string in a `bit` column, and
    /// PostgreSQL refuses a number for one.
    @Test func aBitIsWrittenTheWayEachServerReadsIt() {
        func sql(_ text: String, _ type: String, _ dialect: any SQLDialect) -> String {
            let sql = CSVImporter.insertSQL(
                [CSVParser.Record(line: 2, fields: [text])], into: TableRef(name: "t"),
                mapping: [.init(csvIndex: 0, tableColumn: "b", catalogType: type)], treatEmptyAsNull: true, dialect: dialect
            )
            return String(sql.dropFirst(sql.range(of: "VALUES\n  ").map { sql.distance(from: sql.startIndex, to: $0.upperBound) } ?? 0))
        }
        for (text, written) in [("5", "(5)"), ("0", "(0)"), ("0x0105", "(X'0105')"), ("x", "('x' + 0)")] {
            #expect(sql(text, "bit(12)", MySQLDialect()) == written)
        }
        #expect(sql("5", "varchar(12)", MySQLDialect()) == "('5')")
        #expect(sql("1010", "bit(4)", PostgresDialect()) == "('1010')")

        var changes = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["b": "bit(12)"])
        changes.stageUpdate(pk: ["id": .int(1)], column: "b", value: .text("6"))
        changes.stageInsert(values: ["b": .text("7")])
        #expect(changes.statements(dialect: MySQLDialect()) == [
            "UPDATE `t` SET `b` = 6 WHERE `id` = 1", "INSERT INTO `t` (`b`) VALUES (7)",
        ])
        changes.clear()
        changes.stageInsert(values: ["b": .int(1010)])
        #expect(changes.statements(dialect: PostgresDialect()) == [#"INSERT INTO "t" ("b") VALUES ('1010')"#])
    }

    /// DynamoDB converts nothing: it refuses a string for a number key.
    @Test func aDynamoDBNumberKeyIsSentAsANumber() {
        let sql = CSVImporter.insertSQL(
            [CSVParser.Record(line: 2, fields: ["7", "7", "x"]), CSVParser.Record(line: 3, fields: ["1.50", "007", "y"])],
            into: TableRef(name: "t"),
            mapping: [
                .init(csvIndex: 0, tableColumn: "n", catalogType: "Number (N)"),
                .init(csvIndex: 1, tableColumn: "s", catalogType: "String (S)"),
                .init(csvIndex: 2, tableColumn: "other"),
            ],
            treatEmptyAsNull: true, dialect: PartiQLDialect()
        )
        #expect(sql.hasSuffix("(7, '7', 'x'),\n  (1.50, '007', 'y')"))
    }
}
