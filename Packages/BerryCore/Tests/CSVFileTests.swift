import Foundation
import Testing

@testable import BerryCore

/// What a CSV file is read as, and what is found in it before an import.
@Suite("CSV file")
struct CSVFileTests {
    private func file(_ text: String, delimiter: Character? = nil) throws -> CSVFile {
        try CSVFile(Data(text.utf8), delimiter: delimiter)
    }

    // MARK: Encoding

    @Test func aFileOnDiskIsRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: CocoaError.self) { try CSVFile(contentsOf: url) }
        try Data("\u{FEFF}id,name\r\n1,Ấn\r\n".utf8).write(to: url)
        let read = try CSVFile(contentsOf: url)
        #expect(read.records.map(\.fields) == [["id", "name"], ["1", "Ấn"]])
        #expect(read.columnCount == 2)
    }

    /// "Unicode Text" of Excel, and this app's own export for Excel.
    @Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian])
    func utf16WithAByteOrderMarkIsDecoded(encoding: String.Encoding) throws {
        let data = try #require("\u{FEFF}id\tname\r\n1\tẤn\r\n".data(using: encoding))
        // The mark says what the file is, whatever was chosen before.
        for chosen in CSVFile.Encoding.allCases {
            #expect(try CSVFile(data, encoding: chosen).records.map(\.fields) == [["id", "name"], ["1", "Ấn"]])
        }
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func theLineThatIsNotUTF8IsNamed(ending: String) throws {
        // The bad byte lies behind the first block that is checked at once.
        for rows in [1, 200_000] {
            var data = Data(("id,name" + ending + String(repeating: "1,Ấn" + ending, count: rows)).utf8)
            data += try #require("2,José".data(using: .windowsCP1252)) + Data(ending.utf8)
            #expect(throws: CSVFile.UndecodableText(line: rows + 2)) { try CSVFile(data) }
        }
    }

    /// Valid UTF-8 as far as ASCII goes, with a zero byte in every letter.
    @Test func utf16WithoutAMarkIsNotTakenForText() throws {
        let data = try #require("id,name\r\n1,x".data(using: .utf16LittleEndian))
        #expect(throws: CSVFile.UndecodableText(line: 1)) { try CSVFile(data) }
    }

    @Test func aChosenEncodingIsDecoded() throws {
        for (encoding, chosen) in [(String.Encoding.windowsCP1252, CSVFile.Encoding.windows1252), (.macOSRoman, .macRoman)] {
            let data = try #require("id;name\r\n1;José".data(using: encoding))
            #expect(try CSVFile(data, encoding: chosen).records.map(\.fields) == [["id", "name"], ["1", "José"]])
        }
    }

    // MARK: Delimiter

    @Test(arguments: [
        ("a;b;c\r\n1,5;2,5;3", ";"), ("a\tb\n1,2\t3", "\t"), ("a,b\n1;2;3,4", ","), ("name\nx", ","), ("", ","),
        ("\"a;b;c\",d", ","), ("\n\na;b", ";"), ("sep=;\r\na;b", ";"), ("sep=\t\na,b\tc", "\t"),
        // No header, and commas that can only be decimal ones.
        ("1,5;2,5;3\n", ";"), ("1,5\t2,5\t3\n", "\t"), ("1,2,3\n", ","), ("1,2,a;b\n", ","),
    ] as [(String, Character)])
    func theDelimiterIsFound(text: String, delimiter: Character) throws {
        #expect(try file(text).delimiter == delimiter)
    }

    @Test func aChosenDelimiterWins() throws {
        let read = try file("a;b\n1;2", delimiter: ",")
        #expect(read.delimiter == ",")
        #expect(read.records.map(\.fields) == [["a;b"], ["1;2"]])
    }

    /// The line is for the reader of the file and holds no values.
    @Test(arguments: ["\n", "\r\n", "\r"])
    func theLineThatNamesTheDelimiterIsNoRecord(ending: String) throws {
        let read = try file(["\u{FEFF}sep=;", "a;b", "1;2"].joined(separator: ending))
        #expect(read.records == [.init(line: 2, fields: ["a", "b"]), .init(line: 3, fields: ["1", "2"])])
        #expect(try file("sep=x\na").records.count == 2)
    }

    // MARK: Records that do not fit

    @Test func shortAndLongRecordsAreCounted() throws {
        let read = try file("a,b,c\n1,2,3\n1,2\n1\n1,2,3,4\n1,2,3,\n\n1,2,3,,5\n")
        #expect(read.shortRecords == .init(line: 3, valueCount: 2, count: 2))
        #expect(read.longRecords == .init(line: 5, valueCount: 4, count: 2))
        #expect(read.openQuoteLine == nil)
        #expect(read.records.count == 7)
    }

    @Test func aFileThatFitsHasNothingToSay() throws {
        let read = try file("a,b\r\n1,\r\n,\"\"\r\n")
        #expect(read.shortRecords == nil)
        #expect(read.longRecords == nil)
    }

    @Test func anOpenQuoteIsNamedByItsLine() throws {
        let read = try file("a,b\n\"1\n1\",2\n3,\"x\n4,5\n")
        #expect(read.openQuoteLine == 4)
        #expect(read.records.map(\.line) == [1, 2])
    }
}
