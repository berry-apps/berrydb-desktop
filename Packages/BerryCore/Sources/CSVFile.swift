import BerryDriverKit
import Foundation

/// What a CSV file holds, found by reading it once before a row is written:
/// what is wrong with its form can be said then. The rows are not kept; an
/// import reads them again (`rows(hasHeader:removesFormulaProtection:)`).
public struct CSVFile: Sendable {
    /// How the bytes of a file are read as text. Only UTF-16 and some UTF-8
    /// files say so themselves, with a byte order mark. Bytes that are not
    /// UTF-8 mean other letters in each of the older encodings, so those are
    /// for the person to choose.
    public enum Encoding: Sendable, CaseIterable {
        case utf8
        case utf16LittleEndian
        case utf16BigEndian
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

    /// A record is longer than `CSVRecordReader.recordByteLimit`.
    public struct RecordTooLong: Error, Equatable {
        /// The line it starts on.
        public let line: Int
    }

    /// The file is not the one that was read before.
    public struct Changed: LocalizedError {
        public var errorDescription: String? { "The file has changed since it was chosen." }
    }

    /// Records whose number of values differs from the first record's.
    public struct OddRecords: Sendable, Equatable {
        /// The line the first of them starts on.
        public let line: Int
        public let valueCount: Int
        /// How many there are.
        public let count: Int
    }

    /// The first records, a header included.
    public let head: [CSVParser.Record]
    public let recordCount: Int
    public let encoding: Encoding
    /// A byte order mark names the encoding, so there is nothing to choose.
    public let namesItsEncoding: Bool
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

    /// Whether a field is `\N`, which `mysqldump` and PostgreSQL's `COPY`
    /// write for NULL
    /// (https://dev.mysql.com/doc/refman/8.4/en/load-data.html,
    /// https://www.postgresql.org/docs/current/sql-copy.html).
    public let holdsNullMarker: Bool
    public static let usualNullMarker = #"\N"#

    /// The empty fields of a column.
    public struct EmptyFields: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Nothing between two delimiters, or a record that ends before.
        public static let bare = EmptyFields(rawValue: 1)
        /// `""`
        public static let quoted = EmptyFields(rawValue: 2)

        init(_ record: CSVParser.Record, column: Int) {
            guard column < record.fields.count else { self = .bare; return }
            guard record.fields[column].isEmpty else { self = []; return }
            self = record.isQuotedEmpty(column) ? .quoted : .bare
        }
    }
    /// Those of the records after the first, by column.
    private let emptyFields: [EmptyFields]

    /// The empty fields that the rows have in `column`.
    public func emptyFields(in column: Int, hasHeader: Bool) -> EmptyFields {
        guard !hasHeader, let first = head.first else { return emptyFields[column] }
        return emptyFields[column].union(EmptyFields(first, column: column))
    }

    private let url: URL
    private let version: Version

    /// The number of values in the first record.
    public var columnCount: Int { head.first?.fields.count ?? 0 }

    /// Reads `url` once from start to end. Without a `delimiter` the file's
    /// own is found: Excel writes semicolons where the decimal separator is a
    /// comma
    /// (https://support.microsoft.com/en-us/office/import-or-export-text-txt-or-csv-files-5250ac4c-663c-47ce-937b-339e391393ba).
    /// A byte order mark wins over `encoding`. Throws `UndecodableText`, the
    /// error of reading the file, or `CancellationError`.
    public init(contentsOf url: URL, encoding: Encoding = .utf8, delimiter: Character? = nil) throws {
        self.url = url
        version = try Version(of: url)
        let reader = try CSVRecordReader(url, encoding: encoding, delimiter: delimiter)
        var head: [CSVParser.Record] = []
        var count = 0
        var short = OddRecordCounter(), long = OddRecordCounter()
        var protected = 0, bare = 0
        var emptyFields: [EmptyFields] = []
        var holdsNullMarker = false
        func look(at record: CSVParser.Record) {
            count += 1
            if head.count <= Self.previewedRows { head.append(record) }
            if emptyFields.isEmpty { emptyFields = record.fields.map { _ in [] } }
            let expected = emptyFields.count
            if record.fields.count < expected {
                short.add(record)
                for column in record.fields.count..<expected { emptyFields[column].insert(.bare) }
            } else if record.fields.dropFirst(expected).contains(where: { !$0.isEmpty }) {
                long.add(record)
            }
            for (column, field) in record.fields.enumerated() {
                if field.isEmpty {
                    if count > 1, column < expected { emptyFields[column].formUnion(EmptyFields(record, column: column)) }
                    continue
                }
                switch Self.formulaStart(of: field) {
                case .protected: protected += 1
                case .bare: bare += 1
                case nil: if field == Self.usualNullMarker { holdsNullMarker = true }
                }
            }
        }
        while try reader.readPart(look) { try Task.checkCancellation() }
        self.head = head
        recordCount = count
        self.encoding = reader.encoding
        namesItsEncoding = reader.isMarked
        self.delimiter = reader.delimiter
        openQuoteLine = reader.openQuoteLine
        shortRecords = short.found
        longRecords = long.found
        protectedValueCount = protected
        isFormulaProtected = protected > 0 && bare == 0
        self.emptyFields = emptyFields
        self.holdsNullMarker = holdsNullMarker
    }

    public static let previewedRows = 8

    /// The rows below the header, read from the file again as they are asked
    /// for. `removesFormulaProtection` leaves out the apostrophes an export
    /// put in front of formula characters.
    public func rows(hasHeader: Bool, removesFormulaProtection: Bool) -> Rows {
        Rows(file: self, hasHeader: hasHeader, removesFormulaProtection: removesFormulaProtection)
    }

    public struct Rows: CSVRowSource {
        let file: CSVFile
        let hasHeader: Bool
        let removesFormulaProtection: Bool

        public var count: Int { max(file.recordCount - (hasHeader ? 1 : 0), 0) }

        /// Throws `Changed` when the file is not as it was looked at, now or
        /// behind the last row: its rows were neither checked nor counted then.
        public func makeReader() throws -> () throws -> CSVParser.Record? {
            try checkVersion()
            let reader = try CSVRecordReader(file.url, encoding: file.encoding, delimiter: file.delimiter)
            if hasHeader { _ = try reader.next() }
            return {
                guard let record = try reader.next() else {
                    try checkVersion()
                    return nil
                }
                return removesFormulaProtection ? record.removingFormulaProtection() : record
            }
        }

        private func checkVersion() throws {
            guard try Version(of: file.url) == file.version else { throw Changed() }
        }
    }

    private struct Version: Equatable {
        let size: Int?
        let modified: Date?

        init(of url: URL) throws {
            var url = url
            // A URL keeps the values it was asked for before.
            url.removeAllCachedResourceValues()
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            size = values.fileSize
            modified = values.contentModificationDate
        }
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

    /// The delimiter of a text that starts with `bytes`, and the length of a
    /// first line such as `sep=;`, which some tools write for spreadsheets. It
    /// names the delimiter and is no record.
    static func delimiter(of bytes: UnsafeBufferPointer<UInt8>) -> (delimiter: Character, hintLength: Int) {
        if bytes.count > 5, bytes.prefix(4).elementsEqual("sep=".utf8),
           let delimiter = delimiters.first(where: { $0.asciiValue == bytes[4] }) {
            if CSVParser.endsLine(bytes, at: 5, end: bytes.count) { return (delimiter, 6) }
            if bytes[5] == UInt8(ascii: "\r") { return (delimiter, 7) }
        }
        return (likelyDelimiter(bytes), 0)
    }

    /// The delimiter found most often in the first record outside quotes, and
    /// a comma when there is none. Commas that all stand between digits are
    /// decimal ones when there is another delimiter: `1,5;2,5`.
    private static func likelyDelimiter(_ bytes: UnsafeBufferPointer<UInt8>) -> Character {
        var counts = [Int](repeating: 0, count: delimiters.count)
        var decimalCommas = 0
        var isQuoted = false
        var isBlank = true
        for index in bytes.indices {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                isQuoted.toggle()
            } else if !isQuoted {
                if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                    if isBlank { continue }
                    break
                }
                if let position = delimiters.firstIndex(where: { $0.asciiValue == byte }) { counts[position] += 1 }
                if byte == UInt8(ascii: ","), index > 0, index + 1 < bytes.count,
                   isDigit(bytes[index - 1]), isDigit(bytes[index + 1]) { decimalCommas += 1 }
            }
            isBlank = false
        }
        if counts[0] == decimalCommas, counts.dropFirst().contains(where: { $0 > 0 }) { counts[0] = 0 }
        let most = counts.max() ?? 0
        return delimiters[counts.firstIndex(of: most) ?? 0]
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }
}
