import BerryDriverKit
import Foundation

/// A CSV file read for an import, with what is wrong with its form, so that
/// it can be said before a row is written.
public struct CSVFile: Sendable {
    /// How a file without a byte order mark is read. Nothing in such a file
    /// names its encoding, and bytes that are not UTF-8 mean other letters in
    /// each of the older ones, so those are for the person to choose.
    public enum Encoding: Sendable, CaseIterable {
        case utf8
        /// The older encoding of Western European languages on Windows.
        case windows1252
        /// The older encoding of the same languages on a Mac.
        case macRoman
    }

    /// The bytes of the file are not text in the encoding it was read with.
    public struct UndecodableText: Error, Equatable {
        /// The first line that cannot be read.
        public let line: Int
    }

    /// Records whose number of values differs from the first record's.
    public struct OddRecords: Sendable, Equatable {
        /// The line the first of them starts on.
        public let line: Int
        public let valueCount: Int
        /// How many there are.
        public let count: Int
    }

    public let records: [CSVParser.Record]
    public let delimiter: Character
    /// Records with fewer values than the first. They are no sign of a broken
    /// file on their own: Excel can leave out the delimiters of empty cells at
    /// the end of a row
    /// (https://excel.tips.net/T003068_Inconsistent_Output_for_Empty_Columns_in_a_CSV_File.html).
    public let shortRecords: OddRecords?
    /// Records with a value that belongs to no column. An empty one behind
    /// the last column holds nothing to lose and does not count.
    public let longRecords: OddRecords?
    /// The line a quote opens on that nothing closes. The records end before
    /// it.
    public let openQuoteLine: Int?

    /// The values with an apostrophe in front of a formula character, as an
    /// export writes them for a spreadsheet (`CSVFormulaProtection`).
    public let protectedValueCount: Int
    /// All values that could run as a formula have that apostrophe, so it is
    /// the work of an export rather than part of the values. Always false
    /// without such values.
    public let isFormulaProtected: Bool

    /// The number of values in the first record.
    public var columnCount: Int { records.first?.fields.count ?? 0 }

    /// Reads `url`. Without a `delimiter` the file's own is found: Excel
    /// writes semicolons where the decimal separator is a comma
    /// (https://support.microsoft.com/en-us/office/import-or-export-text-txt-or-csv-files-5250ac4c-663c-47ce-937b-339e391393ba).
    /// A byte order mark wins over `encoding`. Throws `UndecodableText`, or the error of
    /// reading the file.
    public init(contentsOf url: URL, encoding: Encoding = .utf8, delimiter: Character? = nil) throws {
        try self.init(Data(contentsOf: url), encoding: encoding, delimiter: delimiter)
    }

    init(_ data: Data, encoding: Encoding = .utf8, delimiter: Character? = nil) throws {
        guard let other = Self.encodingToConvert(data, chosen: encoding) else {
            self = try data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                if let line = Self.firstLineNotInUTF8(bytes) { throw UndecodableText(line: line) }
                return Self(utf8: bytes, delimiter: delimiter)
            }
            return
        }
        guard var text = String(data: data, encoding: other) else { throw UndecodableText(line: 1) }
        self = text.withUTF8 { Self(utf8: $0, delimiter: delimiter) }
    }

    /// Nil for UTF-8.
    private static func encodingToConvert(_ data: Data, chosen: Encoding) -> String.Encoding? {
        // `.utf16` reads the byte order from the mark.
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return .utf16 }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return nil }
        return switch chosen {
        case .utf8: nil
        case .windows1252: .windowsCP1252
        case .macRoman: .macOSRoman
        }
    }

    private init(utf8 bytes: UnsafeBufferPointer<UInt8>, delimiter chosen: Character?) {
        var start = CSVParser.skippingByteOrderMark(bytes)
        var firstLine = 1
        let hint = Self.delimiterHint(bytes[start...])
        if let hint {
            start = hint.end
            firstLine = 2
        }
        let delimiter = chosen ?? hint?.delimiter ?? Self.likelyDelimiter(bytes[start...])
        var records: [CSVParser.Record] = []
        var short = OddRecordCounter(), long = OddRecordCounter()
        var protected = 0, bare = 0
        openQuoteLine = CSVParser.parse(
            bytes[start...], delimiter: CSVParser.byte(delimiter), firstLine: firstLine
        ) { record in
            let expected = records.first?.fields.count ?? record.fields.count
            if record.fields.count < expected {
                short.add(record)
            } else if record.fields.dropFirst(expected).contains(where: { !$0.isEmpty }) {
                long.add(record)
            }
            for field in record.fields {
                switch Self.formulaStart(of: field) {
                case .protected: protected += 1
                case .bare: bare += 1
                case nil: break
                }
            }
            records.append(record)
        }
        self.records = records
        self.delimiter = delimiter
        shortRecords = short.found
        longRecords = long.found
        protectedValueCount = protected
        isFormulaProtected = protected > 0 && bare == 0
    }

    private enum FormulaStart { case protected, bare }

    /// How a value that a spreadsheet could take for a formula starts, nil for
    /// any other. A number is none: an export leaves `-5` as it is.
    private static func formulaStart(of field: String) -> FormulaStart? {
        // Nearly every value starts with a letter or a digit.
        guard let first = field.utf8.first, !(UInt8(ascii: "A")...UInt8(ascii: "z")).contains(first), !isDigit(first),
              CSVFormulaProtection.needsProtection(field)
        else { return nil }
        if first == UInt8(ascii: "'") { return .protected }
        return SQLNumericLiteral.isValid(field) ? nil : .bare
    }

    private struct OddRecordCounter {
        private(set) var found: OddRecords?

        mutating func add(_ record: CSVParser.Record) {
            found = OddRecords(
                line: found?.line ?? record.line, valueCount: found?.valueCount ?? record.fields.count,
                count: (found?.count ?? 0) + 1
            )
        }
    }

    // MARK: - Delimiter

    /// The delimiters a file is searched for, the usual one first.
    public static let delimiters: [Character] = [",", ";", "\t"]

    /// A first line such as `sep=;`, which some tools write for spreadsheets,
    /// names the delimiter and is no record. `end` is where the next line starts.
    private static func delimiterHint(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> (delimiter: Character, end: Int)? {
        let bytes = slice.base
        let named = slice.startIndex + 4
        guard slice.count > 5, slice.prefix(4).elementsEqual("sep=".utf8),
              let delimiter = delimiters.first(where: { $0.asciiValue == bytes[named] })
        else { return nil }
        let lineEnd = named + 1
        if CSVParser.endsLine(bytes, at: lineEnd, end: slice.endIndex) { return (delimiter, lineEnd + 1) }
        return bytes[lineEnd] == UInt8(ascii: "\r") ? (delimiter, lineEnd + 2) : nil
    }

    /// The delimiter found most often in the first record outside quotes, and
    /// a comma when there is none. Commas that all stand between digits are
    /// decimal ones when there is another delimiter: `1,5;2,5`.
    private static func likelyDelimiter(_ slice: Slice<UnsafeBufferPointer<UInt8>>) -> Character {
        var counts = [Int](repeating: 0, count: delimiters.count)
        var decimalCommas = 0
        var isQuoted = false
        var isBlank = true
        for index in slice.indices {
            let byte = slice.base[index]
            if byte == UInt8(ascii: "\"") {
                isQuoted.toggle()
            } else if !isQuoted {
                if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                    if isBlank { continue }
                    break
                }
                if let position = delimiters.firstIndex(where: { $0.asciiValue == byte }) { counts[position] += 1 }
                if byte == UInt8(ascii: ","), index > slice.startIndex, index + 1 < slice.endIndex,
                   isDigit(slice.base[index - 1]), isDigit(slice.base[index + 1]) { decimalCommas += 1 }
            }
            isBlank = false
        }
        if counts[0] == decimalCommas, counts.dropFirst().contains(where: { $0 > 0 }) { counts[0] = 0 }
        let most = counts.max() ?? 0
        return delimiters[counts.firstIndex(of: most) ?? 0]
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

    // MARK: - Encoding

    /// The first line that is not UTF-8, or nil. `String(decoding:as:)` would
    /// put U+FFFD in place of such bytes without saying so. The text is
    /// checked in blocks, because `String` makes a copy of what it checks.
    ///
    /// A zero byte among the first two is UTF-16 without its mark, which is
    /// valid UTF-8 as long as every letter is ASCII.
    private static func firstLineNotInUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        if bytes.prefix(2).contains(0) { return 1 }
        let blockSize = 1 << 20
        var start = 0
        while start < bytes.count {
            var end = min(start + blockSize, bytes.count)
            // Not inside a character, which has at most three bytes behind
            // its first.
            for _ in 0..<3 where end < bytes.count && isInsideCharacter(bytes[end]) { end -= 1 }
            if !isUTF8(bytes[start..<end]) { return firstLineNotInUTF8(bytes, from: start, to: end) }
            start = end
        }
        return nil
    }

    private static func firstLineNotInUTF8(_ bytes: UnsafeBufferPointer<UInt8>, from blockStart: Int, to blockEnd: Int) -> Int {
        var line = 1
        for index in 0..<blockStart where CSVParser.endsLine(bytes, at: index, end: bytes.count) { line += 1 }
        var lineStart = blockStart
        for index in blockStart..<blockEnd where CSVParser.endsLine(bytes, at: index, end: bytes.count) {
            guard isUTF8(bytes[lineStart...index]) else { return line }
            line += 1
            lineStart = index + 1
        }
        return line
    }

    private static func isInsideCharacter(_ byte: UInt8) -> Bool { byte & 0xC0 == 0x80 }

    private static func isUTF8(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        String(bytes: UnsafeBufferPointer(rebasing: bytes), encoding: .utf8) != nil
    }
}
