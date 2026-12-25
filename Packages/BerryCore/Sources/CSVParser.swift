import Foundation

/// Reads CSV and TSV as RFC 4180 describes them
/// (https://www.rfc-editor.org/rfc/rfc4180): a field may be quoted, a quote
/// inside is written twice, and a quoted field may hold the delimiter and
/// line breaks. Beyond that a record may end in LF as well as CR LF, a UTF-8
/// byte order mark is skipped, and text after a closing quote is kept. Each
/// record carries the line it starts on, so the importer can report failures
/// by source line.
///
/// A bare CR ends a record only where it ends the first one, as in files of
/// old Macs, or the text. In any other file it is part of a value: taken for
/// the end of a row, it would put what is behind it into the first column of
/// another row.
///
/// The scan compares bytes, not `Character`s: Swift joins CR LF, and a
/// delimiter or quote with a combining mark behind it, into one `Character`
/// that equals neither.
public enum CSVParser {
    public struct Record: Equatable, Sendable {
        /// Counted from 1. CR LF is one line break.
        public let line: Int
        public let fields: [String]
        /// The indexes of the fields written as `""`. An export writes an
        /// empty text so, and NULL as nothing.
        let quotedEmptyFields: [Int]

        public init(line: Int, fields: [String], quotedEmptyFields: [Int] = []) {
            self.line = line
            self.fields = fields
            self.quotedEmptyFields = quotedEmptyFields
        }

        public func isQuotedEmpty(_ index: Int) -> Bool { quotedEmptyFields.contains(index) }

        /// The record without the apostrophes an export put in front of
        /// formula characters (`CSVFormulaProtection`).
        public func removingFormulaProtection() -> Record {
            Record(line: line, fields: fields.map(CSVFormulaProtection.unprotect), quotedEmptyFields: quotedEmptyFields)
        }
    }

    /// Calls `onRecord` for each record of `text`. A blank line is none.
    ///
    /// Returns the line on which a quote opens that nothing closes, or nil.
    /// All text behind such a quote would be one value, so its record is left
    /// out.
    @discardableResult
    public static func parse(
        _ text: String, delimiter: Character = ",", _ onRecord: (Record) -> Void
    ) -> Int? {
        var text = text
        return text.withUTF8 { bytes in
            var position = Position()
            // The mark of UTF-8.
            let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            return parse(bytes[start...], delimiter: byte(delimiter), from: &position, isEnd: true, onRecord).openQuoteLine
        }
    }

    /// The records of `text`.
    public static func parse(_ text: String, delimiter: Character = ",") -> [Record] {
        var records: [Record] = []
        parse(text, delimiter: delimiter) { records.append($0) }
        return records
    }

    /// The delimiter of a text from the clipboard: a tab when the first
    /// record has one outside of quotes, as a spreadsheet copies its cells,
    /// and otherwise a comma.
    public static func clipboardDelimiter(of text: String) -> Character {
        var isQuoted = false, startsField = true, isBlank = true
        for byte in text.utf8 {
            switch byte {
            // A quote written twice closes the field and opens it again.
            case quote where isQuoted || startsField: isQuoted.toggle()
            case _ where isQuoted: continue
            case UInt8(ascii: "\t"): return "\t"
            case lineFeed, carriageReturn:
                if !isBlank { return "," }
                continue
            default: break
            }
            startsField = byte == UInt8(ascii: ",") || (byte == quote && !isQuoted)
            isBlank = false
        }
        return ","
    }

    static func byte(_ delimiter: Character) -> UInt8 {
        guard let byte = delimiter.asciiValue else { preconditionFailure("a CSV delimiter is an ASCII character") }
        return byte
    }

    private static let quote = UInt8(ascii: "\"")
    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")

    /// Whether the byte at `index` ends a line. Of CR LF only the LF does.
    static func endsLine(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int, end: Int) -> Bool {
        switch bytes[index] {
        case lineFeed: true
        case carriageReturn: index + 1 == end || bytes[index + 1] != lineFeed
        default: false
        }
    }

    /// Where a text that is parsed part by part goes on.
    struct Position {
        /// The line the next record starts on.
        var line = 1
        /// Known from the end of the first line on.
        fileprivate var bareReturnEndsRecords: Bool?
    }

    /// Parses `slice`, whose first record starts at `position`. Unless
    /// `isEnd`, more text follows. Returns where the last record ended that is
    /// certain to be whole: the text from there on belongs in front of the
    /// next part. `openQuoteLine` is found at the end only.
    static func parse(
        _ slice: Slice<UnsafeBufferPointer<UInt8>>, delimiter: UInt8, from position: inout Position, isEnd: Bool,
        _ onRecord: (Record) -> Void
    ) -> (end: Int, openQuoteLine: Int?) {
        let bytes = slice.base
        let end = slice.endIndex
        var index = slice.startIndex
        var line = position.line
        var width = 0
        var bareReturnEndsRecords = position.bareReturnEndsRecords

        func text(_ range: Range<Int>) -> String {
            String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
        }
        func skipToFieldEnd() {
            while index < end {
                let byte = bytes[index]
                if byte == delimiter || byte == lineFeed { return }
                if byte == carriageReturn {
                    guard bareReturnEndsRecords == false, index + 1 < end, bytes[index + 1] != lineFeed else { return }
                    line += 1
                }
                index += 1
            }
        }
        /// Reads the field whose opening quote is at `index`; nil when the
        /// quote is never closed.
        func quotedField() -> String? {
            index += 1
            var start = index
            // Only a field with a doubled quote or text behind the closing
            // one has to be put together from parts.
            var parts: [UInt8] = []
            while index < end {
                if bytes[index] != quote {
                    if endsLine(bytes, at: index, end: end) { line += 1 }
                    index += 1
                } else if index + 1 < end, bytes[index + 1] == quote {
                    parts.append(contentsOf: bytes[start...index])
                    index += 2
                    start = index
                } else {
                    let close = index
                    index += 1
                    skipToFieldEnd()
                    if parts.isEmpty, index == close + 1 { return text(start..<close) }
                    parts.append(contentsOf: bytes[start..<close])
                    parts.append(contentsOf: bytes[(close + 1)..<index])
                    return String(decoding: parts, as: UTF8.self)
                }
            }
            return nil
        }

        while index < end {
            let recordStart = index
            position.line = line
            var fields: [String] = []
            var quotedEmptyFields: [Int] = []
            fields.reserveCapacity(width)
            var isBlank = true
            while true {
                if index < end, bytes[index] == quote {
                    let quoteLine = line
                    guard let field = quotedField() else { return (recordStart, isEnd ? quoteLine : nil) }
                    if field.isEmpty { quotedEmptyFields.append(fields.count) }
                    fields.append(field)
                    isBlank = false
                } else {
                    let start = index
                    skipToFieldEnd()
                    fields.append(text(start..<index))
                    if index > start { isBlank = false }
                }
                guard index < end, bytes[index] == delimiter else { break }
                index += 1
                isBlank = false
            }
            // The next part can go on with the record, and a CR at the end of
            // this one can be the first half of CR LF.
            guard isEnd || index + 1 < end || (index < end && bytes[index] == lineFeed) else { return (recordStart, nil) }
            if index < end {
                if bareReturnEndsRecords == nil {
                    bareReturnEndsRecords = bytes[index] == carriageReturn && endsLine(bytes, at: index, end: end)
                    position.bareReturnEndsRecords = bareReturnEndsRecords
                }
                index += endsLine(bytes, at: index, end: end) ? 1 : 2
                line += 1
            }
            guard !isBlank else { continue }
            width = fields.count
            onRecord(Record(line: position.line, fields: fields, quotedEmptyFields: quotedEmptyFields))
        }
        position.line = line
        return (index, nil)
    }
}
