import Foundation
import Testing

@testable import BerryCore

/// What a CSV file is read as, and what is found in it before an import.
@Suite("CSV file")
struct CSVFileTests {
    /// What is found in a file with `data`, and every record it holds.
    private func read(
        _ data: Data, encoding: CSVFile.Encoding = .utf8, delimiter: Character? = nil
    ) throws -> (file: CSVFile, records: [CSVParser.Record]) {
        try onDisk(data) { url in
            let file = try CSVFile(contentsOf: url, encoding: encoding, delimiter: delimiter)
            let records = try all(file.rows(hasHeader: false, removesFormulaProtection: false))
            #expect(records.count == file.recordCount)
            return (file, records)
        }
    }

    private func read(_ text: String, delimiter: Character? = nil) throws -> (file: CSVFile, records: [CSVParser.Record]) {
        try read(Data(text.utf8), delimiter: delimiter)
    }

    private func file(_ text: String, delimiter: Character? = nil) throws -> CSVFile {
        try read(text, delimiter: delimiter).file
    }

    private func onDisk<T>(_ data: Data, _ body: (URL) throws -> T) throws -> T {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        return try body(url)
    }

    private func all(_ rows: CSVFile.Rows) throws -> [CSVParser.Record] {
        let next = try rows.makeReader()
        var records: [CSVParser.Record] = []
        while let record = try next() { records.append(record) }
        return records
    }

    // MARK: Encoding

    @Test func aMissingFileIsAnError() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
        #expect(throws: CocoaError.self) { try CSVFile(contentsOf: url) }
    }

    @Test func aMarkIsNoPartOfTheFirstName() throws {
        let (file, records) = try read("\u{FEFF}id,name\r\n1,Ấn\r\n")
        #expect(records.map(\.fields) == [["id", "name"], ["1", "Ấn"]])
        #expect(file.columnCount == 2)
        #expect(file.namesItsEncoding)
        #expect(try !self.file("id,name").namesItsEncoding)
    }

    /// "Unicode Text" of Excel, and this app's own export for Excel.
    @Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian])
    func utf16WithAByteOrderMarkIsDecoded(encoding: String.Encoding) throws {
        let data = try #require("\u{FEFF}id\tname\r\n1\tẤn\r\n".data(using: encoding))
        // The mark says what the file is, whatever was chosen before.
        for chosen in CSVFile.Encoding.allCases {
            let (file, records) = try read(data, encoding: chosen)
            #expect(records.map(\.fields) == [["id", "name"], ["1", "Ấn"]])
            #expect(file.encoding == (encoding == .utf16LittleEndian ? .utf16LittleEndian : .utf16BigEndian))
        }
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func theLineThatIsNotUTF8IsNamed(ending: String) throws {
        // The bad byte lies behind the first block that is checked at once.
        for rows in [1, 200_000] {
            var data = Data(("id,name" + ending + String(repeating: "1,Ấn" + ending, count: rows)).utf8)
            data += try #require("2,José".data(using: .windowsCP1252)) + Data(ending.utf8)
            #expect(throws: CSVFile.UndecodableText(line: rows + 2)) { try read(data) }
        }
    }

    /// Valid UTF-8 as far as ASCII goes, with a zero byte in every letter.
    @Test(arguments: [(String.Encoding.utf16LittleEndian, CSVFile.Encoding.utf16LittleEndian), (.utf16BigEndian, .utf16BigEndian)])
    func utf16WithoutAMarkIsKnownByItsFirstLetter(encoding: String.Encoding, found: CSVFile.Encoding) throws {
        let (file, records) = try read(try #require("id,name\r\n1,Ấn".data(using: encoding)))
        #expect(records.map(\.fields) == [["id", "name"], ["1", "Ấn"]])
        #expect(file.encoding == found)
        #expect(!file.namesItsEncoding)
        #expect(throws: CSVFile.UndecodableText(line: 1)) { try read(Data([0, 0, 1, 2])) }
    }

    @Test func aChosenEncodingIsDecoded() throws {
        for (encoding, chosen) in [(String.Encoding.windowsCP1252, CSVFile.Encoding.windows1252), (.macOSRoman, .macRoman)] {
            let data = try #require("id;name\r\n1;José".data(using: encoding))
            #expect(try read(data, encoding: chosen).records.map(\.fields) == [["id", "name"], ["1", "José"]])
        }
    }

    /// Latin 1 has control characters where Windows-1252 has these.
    @Test func windows1252HasItsOwnLettersFrom80To9F() throws {
        let data = Data("a\n".utf8) + Data([0x80, 0x8A, 0x92, 0x93, 0x99, 0x9F, 0xE9])
        #expect(try read(data, encoding: .windows1252).records.last?.fields == ["€Š’“™Ÿé"])
    }

    /// Windows-1252 has no character for 81, and half a pair is none either.
    @Test func theLineThatAnyOtherEncodingCannotReadIsNamed() throws {
        let latin = Data("a\nb\n".utf8) + Data([0x81]) + Data("\nc".utf8)
        #expect(throws: CSVFile.UndecodableText(line: 3)) { try read(latin, encoding: .windows1252) }
        var utf16 = try #require("\u{FEFF}a\nb\nc".data(using: .utf16LittleEndian))
        utf16 += Data([0x3D, 0xD8]) + (try #require("\nd".data(using: .utf16LittleEndian)))
        #expect(throws: CSVFile.UndecodableText(line: 3)) { try read(utf16) }
        #expect(throws: CSVFile.UndecodableText(line: 1)) { try read(Data([0xFF, 0xFE, 0x61, 0, 0x62])) }
    }

    // MARK: Part by part

    /// Wherever a part of the file ends, within a letter, a quote or a line
    /// ending, the records are those of the whole.
    @Test(arguments: ["\n", "\r\n", "\r"])
    func theRecordsDoNotDependOnTheParts(ending: String) throws {
        let lines = ["id;note", "1;\"a \"\"b\"\";\(ending)c\"", "2;Ấn 👍🏽", "", "3;\"\"", "4;", "5;\"x\"", "6;y"]
        for isEnded in [true, false] {
            let text = lines.joined(separator: ending) + (isEnded ? ending : "")
            let expected = CSVParser.parse(text, delimiter: ";")
            #expect(expected.count == 7)
            for (encoding, chosen) in [(String.Encoding.utf8, CSVFile.Encoding.utf8), (.utf16LittleEndian, .utf8), (.utf16BigEndian, .utf8)] {
                let data = try #require(("\u{FEFF}" + text).data(using: encoding))
                try onDisk(data) { url in
                    for partSize in 1...20 {
                        let reader = try CSVRecordReader(url, encoding: chosen, delimiter: ";", partSize: partSize)
                        var records: [CSVParser.Record] = []
                        while let record = try reader.next() { records.append(record) }
                        #expect(records == expected, "\(encoding), \(partSize)")
                    }
                }
            }
        }
    }

    @Test func theRowsOfAChangedFileAreRefused() throws {
        try onDisk(Data("a\n1\n".utf8)) { url in
            let file = try CSVFile(contentsOf: url)
            #expect(try all(file.rows(hasHeader: true, removesFormulaProtection: false)).map(\.fields) == [["1"]])
            try Data("a\n1\n2\n".utf8).write(to: url)
            #expect(throws: CSVFile.Changed.self) { try all(file.rows(hasHeader: true, removesFormulaProtection: false)) }
        }
    }

    /// With as many rows as before, only the time tells.
    @Test func aFileThatChangesWhileItIsReadIsRefused() throws {
        try onDisk(Data("a\n1\n2\n".utf8)) { url in
            let next = try CSVFile(contentsOf: url).rows(hasHeader: true, removesFormulaProtection: false).makeReader()
            #expect(try next()?.fields == ["1"])
            try Data("a\n1\n3\n".utf8).write(to: url)
            #expect(try next()?.fields == ["2"])
            #expect(throws: CSVFile.Changed.self) { try next() }
        }
    }

    /// The rest of a large file behind an open quote does not fit into memory.
    @Test func aRecordOverTheLimitIsRefused() throws {
        try onDisk(Data(("a\n1\n\"2\n" + String(repeating: "3\n", count: 50)).utf8)) { url in
            func read(limit: Int) throws -> Int? {
                let reader = try CSVRecordReader(url, encoding: .utf8, delimiter: ",", partSize: 8, recordByteLimit: limit)
                while try reader.next() != nil {}
                return reader.openQuoteLine
            }
            #expect(throws: CSVFile.RecordTooLong(line: 3)) { try read(limit: 40) }
            let openQuoteLine = try read(limit: 200)
            #expect(openQuoteLine == 3)
        }
    }

    // MARK: Empty fields

    @Test func emptyFieldsAreToldApartByTheirQuotes() throws {
        let file = try file("a,b,c,d\n,1,\"\",\n\"\",2,x\n")
        let found = (0..<4).map { file.emptyFields(in: $0, hasHeader: true) }
        #expect(found == [[.bare, .quoted], [], .quoted, .bare])
        #expect(try self.file("\"\",b\n1,2\n").emptyFields(in: 0, hasHeader: false) == .quoted)
        #expect(try self.file("\"\",b\n1,2\n").emptyFields(in: 0, hasHeader: true) == [])
    }

    @Test func aMarkerForNULLIsFound() throws {
        #expect(try file("a,b\n1,\\N\n").holdsNullMarker)
        #expect(try !file("a,b\n1,\\Name\n").holdsNullMarker)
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
        let (file, records) = try read("a;b\n1;2", delimiter: ",")
        #expect(file.delimiter == ",")
        #expect(records.map(\.fields) == [["a;b"], ["1;2"]])
    }

    /// The line is for the reader of the file and holds no values.
    @Test(arguments: ["\n", "\r\n", "\r"])
    func theLineThatNamesTheDelimiterIsNoRecord(ending: String) throws {
        let read = try read(["\u{FEFF}sep=;", "a;b", "1;2"].joined(separator: ending))
        #expect(read.records == [.init(line: 2, fields: ["a", "b"]), .init(line: 3, fields: ["1", "2"])])
        #expect(try file("sep=x\na").recordCount == 2)
    }

    // MARK: Records that do not fit

    @Test func shortAndLongRecordsAreCounted() throws {
        let read = try file("a,b,c\n1,2,3\n1,2\n1\n1,2,3,4\n1,2,3,\n\n1,2,3,,5\n")
        #expect(read.shortRecords == .init(line: 3, valueCount: 2, count: 2))
        #expect(read.longRecords == .init(line: 5, valueCount: 4, count: 2))
        #expect(read.openQuoteLine == nil)
        #expect(read.recordCount == 7)
    }

    @Test func aFileThatFitsHasNothingToSay() throws {
        let read = try file("a,b\r\n1,\r\n,\"\"\r\n")
        #expect(read.shortRecords == nil)
        #expect(read.longRecords == nil)
    }

    @Test func anOpenQuoteIsNamedByItsLine() throws {
        let read = try read("a,b\n\"1\n1\",2\n3,\"x\n4,5\n")
        #expect(read.file.openQuoteLine == 4)
        #expect(read.records.map(\.line) == [1, 2])
    }
}
