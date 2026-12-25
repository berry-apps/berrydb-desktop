import BerryDriverKit
import Foundation

/// Why a result cannot be written as a workbook.
public enum WorkbookExportError: Error, Equatable, Sendable {
    /// A sheet has 16,384 columns.
    case tooManyColumns(Int)
    /// A sheet has 1,048,576 rows, and the first one holds the column names.
    case tooManyRows
    /// A cell holds 32,767 characters. `row` counts the rows of the result
    /// from 1.
    case cellTooLong(column: String, row: Int, length: Int)
    /// The sheet or the file would pass 4 GiB, where the sizes of a zip
    /// archive end.
    case tooLarge
}

/// Writes a result as an Excel workbook (.xlsx, ECMA-376 part 1,
/// https://ecma-international.org/publications-and-standards/standards/ecma-376/):
/// a zip archive of XML parts with one sheet, whose first row holds the
/// column names and stays in view.
///
/// - A number is a number, a boolean a boolean, a day or a time a number
///   with a date format, NULL no cell at all. A number of more than 15
///   significant digits, which a sheet rounds, and a day a sheet cannot
///   count are written as text; `columnsWrittenAsText` names their columns.
/// - Text is an inline string and never a formula, whatever it starts with.
///   A table of shared strings would grow with the result, and the rows are
///   written as they arrive.
/// - The limits are those of Excel
///   (https://support.microsoft.com/en-us/office/excel-specifications-and-limits-1672b34d-7043-467e-8e27-269d656771c3).
///   A value is never shortened to fit, so a longer cell ends the export.
struct WorkbookRowEncoder: RowEncoder {
    static let maxColumns = 16_384
    /// Without the row of column names.
    static let maxRows = 1_048_575
    /// Counted in UTF-16 code units, as Excel counts them.
    static let maxCellLength = 32_767
    /// The digits a sheet keeps of a number.
    static let significantDigits = 15

    /// Indexes into `cellXfs` of the styles part.
    private enum Style: String {
        case day = "1"
        case time = "2"
    }

    private var archive = ZipWriter()
    private var names: [String] = []
    /// Column letters, `A` to `XFD`.
    private var letters: [[UInt8]] = []
    private var isWrittenAsText: [Bool] = []
    private var rowCount = 0
    /// The number of the row being written, as it stands in each of its
    /// cell references.
    private var rowDigits: [UInt8] = []
    /// Rows not yet handed to the archive. Deflating each row on its own
    /// costs a call into zlib and a piece of output for every one of them.
    private var pending: [UInt8] = []
    private static let pendingLimit = 64 * 1024

    var columnsWrittenAsText: [String] { zip(names, isWrittenAsText).filter(\.1).map(\.0) }

    static func checkFits(columnCount: Int, rowCount: Int) throws {
        guard columnCount <= maxColumns else { throw WorkbookExportError.tooManyColumns(columnCount) }
        guard rowCount <= maxRows else { throw WorkbookExportError.tooManyRows }
    }

    mutating func begin(columns: [ColumnMeta]) throws -> Data? {
        try Self.checkFits(columnCount: columns.count, rowCount: 0)
        names = columns.map(\.name)
        isWrittenAsText = Array(repeating: false, count: names.count)
        var output = Data()
        try Self.wrap {
            for (name, text) in Self.fixedParts {
                try archive.begin(name, into: &output)
                try archive.write(Array((Self.declaration + text).utf8), into: &output)
            }
            try archive.begin("xl/worksheets/sheet1.xml", into: &output)
            var sheet = Array("\(Self.declaration)<worksheet xmlns=\"\(Self.mainNamespace)\">".utf8)
            if !names.isEmpty {
                sheet += #"<sheetViews><sheetView workbookViewId="0">"#.utf8
                sheet += #"<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>"#.utf8
            }
            sheet += #"<sheetFormatPr defaultRowHeight="15"/><sheetData>"#.utf8
            if !names.isEmpty {
                rowDigits = [UInt8(ascii: "1")]
                sheet += #"<row r="1">"#.utf8
                for (index, name) in names.enumerated() {
                    try appendText(name, column: index, to: &sheet)
                }
                sheet += "</row>".utf8
            }
            try archive.write(sheet, into: &output)
        }
        return output
    }

    mutating func encode(row: [BerryValue]) throws -> Data {
        guard rowCount < Self.maxRows else { throw WorkbookExportError.tooManyRows }
        guard row.count <= Self.maxColumns else { throw WorkbookExportError.tooManyColumns(row.count) }
        rowCount += 1
        // The column names take the first row of the sheet.
        rowDigits = Array(String(names.isEmpty ? rowCount : rowCount + 1).utf8)
        var xml = pending
        pending = []
        xml += "<row r=\"".utf8
        xml += rowDigits
        xml += "\">".utf8
        for (index, value) in row.enumerated() {
            try append(value, column: index, to: &xml)
        }
        xml += "</row>".utf8
        var output = Data()
        if xml.count >= Self.pendingLimit {
            try Self.wrap { try archive.write(xml, into: &output) }
            xml.removeAll(keepingCapacity: true)
        }
        pending = xml
        return output
    }

    mutating func end() throws -> Data? {
        var output = Data()
        try Self.wrap {
            try archive.write(pending + Array("</sheetData></worksheet>".utf8), into: &output)
            try archive.finish(into: &output)
        }
        pending = []
        return output
    }

    private static func wrap(_ body: () throws -> Void) throws {
        do { try body() } catch is ZipWriter.TooLarge { throw WorkbookExportError.tooLarge }
    }

    // MARK: Cells

    private mutating func append(_ value: BerryValue, column: Int, to xml: inout [UInt8]) throws {
        switch value {
        case .null:
            return
        case .bool(let flag):
            appendCell(flag ? "1" : "0", type: "b", column: column, to: &xml)
        case .int(let number):
            let text = String(number)
            if Self.fitsDigits(of: text) {
                appendCell(text, column: column, to: &xml)
            } else {
                try appendUnfitting(text, column: column, to: &xml)
            }
        case .double(let number):
            if Self.fitsRange(number) {
                appendCell(String(number), column: column, to: &xml)
            } else {
                try appendUnfitting(String(number), column: column, to: &xml)
            }
        case .decimal(let text):
            if let number = Self.number(text) {
                appendCell(number, column: column, to: &xml)
            } else {
                try appendUnfitting(text, column: column, to: &xml)
            }
        case .date(let day):
            if let serial = Self.serial(of: day) {
                appendCell(String(serial), style: .day, column: column, to: &xml)
            } else {
                try appendUnfitting(value.fullText ?? "", column: column, to: &xml)
            }
        case .timestamp(let date, _):
            if let serial = Self.serial(of: date) {
                appendCell(String(serial), style: .time, column: column, to: &xml)
            } else {
                try appendUnfitting(value.fullText ?? "", column: column, to: &xml)
            }
        case .text, .json, .uuid, .bytes, .unknown:
            try appendText(value.fullText ?? "", column: column, to: &xml)
        }
    }

    /// A number or a date that a sheet cannot hold, as text.
    private mutating func appendUnfitting(_ text: String, column: Int, to xml: inout [UInt8]) throws {
        if column < isWrittenAsText.count { isWrittenAsText[column] = true }
        try appendText(text, column: column, to: &xml)
    }

    private mutating func appendReference(column: Int, to xml: inout [UInt8]) {
        while letters.count <= column { letters.append(Self.letters(ofColumn: letters.count)) }
        xml += "<c r=\"".utf8
        xml += letters[column]
        xml += rowDigits
        xml.append(UInt8(ascii: "\""))
    }

    private mutating func appendCell(
        _ value: String, type: String? = nil, style: Style? = nil, column: Int, to xml: inout [UInt8]
    ) {
        appendReference(column: column, to: &xml)
        if let type { xml += Array(" t=\"\(type)\"".utf8) }
        if let style { xml += Array(" s=\"\(style.rawValue)\"".utf8) }
        xml += "><v>".utf8
        xml += value.utf8
        xml += "</v></c>".utf8
    }

    /// `rowCount` is still 0 for a column name.
    private mutating func appendText(_ text: String, column: Int, to xml: inout [UInt8]) throws {
        let length = text.utf16.count
        guard length <= Self.maxCellLength else {
            throw WorkbookExportError.cellTooLong(
                column: column < names.count ? names[column] : String(decoding: Self.letters(ofColumn: column), as: UTF8.self),
                row: rowCount, length: length
            )
        }
        appendReference(column: column, to: &xml)
        // Without `xml:space`, a reader may drop spaces at either end.
        xml += #" t="inlineStr"><is><t xml:space="preserve">"#.utf8
        Self.appendEscaped(text, to: &xml)
        xml += "</t></is></c>".utf8
    }

    // MARK: Values

    static func letters(ofColumn index: Int) -> [UInt8] {
        var letters: [UInt8] = []
        var rest = index + 1
        while rest > 0 {
            letters.insert(UInt8(ascii: "A") + UInt8((rest - 1) % 26), at: 0)
            rest = (rest - 1) / 26
        }
        return letters
    }

    /// Text as the content of an element. XML 1.0 has no way to write most
    /// control characters, U+FFFE and U+FFFF, not even as a reference
    /// (https://www.w3.org/TR/xml/#charsets), so they take the form
    /// `_xHHHH_` that a workbook defines for them (ECMA-376 part 1,
    /// 22.9.2.19). An underscore that would start such a form in the text
    /// itself is written as `_x005F_`. A carriage return is a character
    /// reference: a parser turns a literal one into a line feed, and the
    /// `_x000D_` Excel writes for it is shown letter by letter by Quick Look
    /// on macOS 27.3, where LibreOffice 26.8 reads both.
    static func appendEscaped(_ text: String, to xml: inout [UInt8]) {
        let bytes = Array(text.utf8)
        var index = 0
        func isHex(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "0") ... UInt8(ascii: "9"), UInt8(ascii: "a") ... UInt8(ascii: "f"), UInt8(ascii: "A") ... UInt8(ascii: "F"): true
            default: false
            }
        }
        func appendCode(_ code: UInt32) { xml += String(format: "_x%04X_", code).utf8 }
        while index < bytes.count {
            let byte = bytes[index]
            switch byte {
            case UInt8(ascii: "&"): xml += "&amp;".utf8
            case UInt8(ascii: "<"): xml += "&lt;".utf8
            case UInt8(ascii: ">"): xml += "&gt;".utf8
            case 0x09, 0x0A: xml.append(byte)
            case 0x0D: xml += "&#13;".utf8
            case 0 ..< 0x20: appendCode(UInt32(byte))
            case UInt8(ascii: "_"):
                let startsCode = index + 6 < bytes.count && bytes[index + 1] == UInt8(ascii: "x")
                    && bytes[index + 2 ... index + 5].allSatisfy(isHex) && bytes[index + 6] == UInt8(ascii: "_")
                if startsCode { appendCode(0x5F) } else { xml.append(byte) }
            case 0xEF where index + 2 < bytes.count && bytes[index + 1] == 0xBF && bytes[index + 2] >= 0xBE:
                appendCode(0xFFFE + UInt32(bytes[index + 2] - 0xBE))
                index += 2
            default: xml.append(byte)
            }
            index += 1
        }
    }

    /// Whether a sheet shows every digit of the number written as `text`.
    /// Zeros before the first and after the last other digit do not count.
    static func fitsDigits(of text: String) -> Bool {
        let mantissa = text.utf8.prefix { $0 != UInt8(ascii: "e") && $0 != UInt8(ascii: "E") }
        let digits = mantissa.filter { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
        guard let first = digits.firstIndex(where: { $0 != UInt8(ascii: "0") }),
              let last = digits.lastIndex(where: { $0 != UInt8(ascii: "0") })
        else { return true }
        return last - first < significantDigits
    }

    /// The numbers Excel stores: no infinity, no NaN, nothing above
    /// 9.99999999999999E+307 and nothing nearer to zero than 2.2251E-308.
    static func fitsRange(_ number: Double) -> Bool {
        number == 0 || (number.isNormal && abs(number) <= 9.999_999_999_999_99e307)
    }

    /// A decimal as a sheet reads it, or nil when it has to stay text: not a
    /// number, more digits than a sheet keeps, or out of its range. The
    /// digits are the driver's own; only what a strict reader of
    /// `xsd:double` could trip over goes: a plus sign, a bare point at
    /// either end and zeros in front.
    static func number(_ text: String) -> String? {
        guard SQLNumericLiteral.isValid(text), fitsDigits(of: text), let value = Double(text), fitsRange(value) else { return nil }
        // A number too small for a `Double` reads as zero.
        if value == 0, text.utf8.prefix(while: { $0 != UInt8(ascii: "e") && $0 != UInt8(ascii: "E") })
            .contains(where: { $0 >= UInt8(ascii: "1") && $0 <= UInt8(ascii: "9") }) { return nil }
        var rest = Substring(text)
        let sign = rest.first == "-" ? "-" : ""
        if rest.first == "-" || rest.first == "+" { rest.removeFirst() }
        let exponentStart = rest.firstIndex { $0 == "e" || $0 == "E" } ?? rest.endIndex
        let exponent = rest[exponentStart...]
        let mantissa = rest[..<exponentStart].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = mantissa[0].drop { $0 == "0" }
        let fraction = mantissa.count > 1 ? mantissa[1] : ""
        var number = sign
        number += whole.isEmpty ? "0" : String(whole)
        if !fraction.isEmpty { number += "." + fraction }
        number += exponent
        return number
    }

    /// A sheet counts days from the end of 1899 and takes 1900 for a leap
    /// year (https://learn.microsoft.com/en-us/office/troubleshoot/excel/wrongly-assumes-1900-is-leap-year),
    /// so its numbers are right from 1 March 1900, day 61, to the end of the
    /// year 9999.
    private static let serials = 61.0 ..< 2_958_466.0
    /// The serial number of 1 January 1970.
    private static let serialOf1970 = 25_569

    static func serial(of day: DateComponents) -> Int? {
        guard let year = day.year, let month = day.month, let date = day.day,
              let days = BerryValue.daysSince1970(year: year, month: month, day: date),
              serials.contains(Double(days + serialOf1970))
        else { return nil }
        return days + serialOf1970
    }

    /// The time of day is the one in UTC, which is also what a grid shows.
    static func serial(of date: Date) -> Double? {
        let serial = date.timeIntervalSince1970 / 86_400 + Double(serialOf1970)
        return serials.contains(serial) ? serial : nil
    }

    // MARK: Fixed parts

    private static let declaration = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"# + "\n"
    private static let mainNamespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let packageNamespace = "http://schemas.openxmlformats.org/package/2006"
    private static let relationshipNamespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let contentType = "application/vnd.openxmlformats-officedocument.spreadsheetml"

    /// Everything but the sheet, in the order of the archive. The styles
    /// hold the two date formats; the elements before them are the least a
    /// reader accepts.
    private static let fixedParts: [(name: String, text: String)] = [
        (
            "[Content_Types].xml",
            [
                #"<Types xmlns="\#(packageNamespace)/content-types">"#,
                #"<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#,
                #"<Default Extension="xml" ContentType="application/xml"/>"#,
                #"<Override PartName="/xl/workbook.xml" ContentType="\#(contentType).sheet.main+xml"/>"#,
                #"<Override PartName="/xl/worksheets/sheet1.xml" ContentType="\#(contentType).worksheet+xml"/>"#,
                #"<Override PartName="/xl/styles.xml" ContentType="\#(contentType).styles+xml"/></Types>"#,
            ].joined()
        ),
        (
            "_rels/.rels",
            [
                #"<Relationships xmlns="\#(packageNamespace)/relationships">"#,
                #"<Relationship Id="rId1" Type="\#(relationshipNamespace)/officeDocument" Target="xl/workbook.xml"/></Relationships>"#,
            ].joined()
        ),
        (
            "xl/workbook.xml",
            [
                #"<workbook xmlns="\#(mainNamespace)" xmlns:r="\#(relationshipNamespace)">"#,
                #"<bookViews><workbookView/></bookViews>"#,
                #"<sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>"#,
            ].joined()
        ),
        (
            "xl/_rels/workbook.xml.rels",
            [
                #"<Relationships xmlns="\#(packageNamespace)/relationships">"#,
                #"<Relationship Id="rId1" Type="\#(relationshipNamespace)/worksheet" Target="worksheets/sheet1.xml"/>"#,
                #"<Relationship Id="rId2" Type="\#(relationshipNamespace)/styles" Target="styles.xml"/></Relationships>"#,
            ].joined()
        ),
        (
            "xl/styles.xml",
            [
                #"<styleSheet xmlns="\#(mainNamespace)">"#,
                #"<numFmts count="2"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/>"#,
                #"<numFmt numFmtId="165" formatCode="yyyy-mm-dd hh:mm:ss"/></numFmts>"#,
                #"<fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>"#,
                #"<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>"#,
                #"<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"#,
                #"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#,
                #"<cellXfs count="3"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>"#,
                #"<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#,
                #"<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>"#,
                #"<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>"#,
            ].joined()
        ),
    ]
}
