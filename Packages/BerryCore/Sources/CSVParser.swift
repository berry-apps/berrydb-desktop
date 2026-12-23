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

        /// The record without the apostrophes an export put in front of
        /// formula characters (`CSVFormulaProtection`).
        public func removingFormulaProtection() -> Record {
            Record(line: line, fields: fields.map(CSVFormulaProtection.unprotect))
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
            parse(bytes[skippingByteOrderMark(bytes)...], delimiter: byte(delimiter), onRecord)
        }
    }

    /// The records of `text`.
    public static func parse(_ text: String, delimiter: Character = ",") -> [Record] {
        var records: [Record] = []
        parse(text, delimiter: delimiter) { records.append($0) }
        return records
    }

    static func byte(_ delimiter: Character) -> UInt8 {
        guard let byte = delimiter.asciiValue else { preconditionFailure("a CSV delimiter is an ASCII character") }
        return byte
    }

    static func skippingByteOrderMark(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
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

    /// `slice` starts on the line `firstLine` of its file.
    static func parse(
        _ slice: Slice<UnsafeBufferPointer<UInt8>>, delimiter: UInt8, firstLine: Int = 1, _ onRecord: (Record) -> Void
    ) -> Int? {
        let bytes = slice.base
        let end = slice.endIndex
        var index = slice.startIndex
        var line = firstLine
        var width = 0
        /// Known from the end of the first line on.
        var bareReturnEndsRecords: Bool?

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
            let firstLineOfRecord = line
            var fields: [String] = []
            fields.reserveCapacity(width)
            var isBlank = true
            while true {
                if index < end, bytes[index] == quote {
                    let quoteLine = line
                    guard let field = quotedField() else { return quoteLine }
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
            if index < end {
                if bareReturnEndsRecords == nil {
                    bareReturnEndsRecords = bytes[index] == carriageReturn && endsLine(bytes, at: index, end: end)
                }
                index += endsLine(bytes, at: index, end: end) ? 1 : 2
                line += 1
            }
            guard !isBlank else { continue }
            width = fields.count
            onRecord(Record(line: firstLineOfRecord, fields: fields))
        }
        return nil
    }
}
