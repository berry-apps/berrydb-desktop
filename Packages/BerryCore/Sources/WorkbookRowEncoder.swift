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
/// - The sheet opens readable and prints with its header: columns as wide
///   as what the first rows hold, the names in bold over a filter, the page
///   on its side. The values are left as they are: no separators, no
///   rounding, no wrapping, and no bands, which a sort would break.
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
        case nameOfText = "3"
        case nameOfNumbers = "4"
        case everyDigit = "5"
        /// A time in UTC, with a `Z` as in the grid and in a CSV file. A sheet
        /// has no time zones, and the digits alone do not say which one it is.
        case moment = "6"
    }

    /// The widths of the columns stand before the rows in the part, and the
    /// rows are written as they arrive, so this many are held back and
    /// measured first.
    static let rowsMeasured = 200

    private let sheetName: String
    /// Whether the part of the sheet is begun. Until then `pending` holds
    /// every row.
    private var isBegun = false
    /// The characters the widest measured cell of each column needs.
    private var widths: [Int] = []
    private var holdsNumbers: [Bool] = []
    private var holdsText: [Bool] = []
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

    init(sheetName: String) { self.sheetName = Self.sheetName(sheetName) }

    /// A name Excel takes for a sheet
    /// (https://support.microsoft.com/en-us/office/rename-a-worksheet-3f1f7148-ee83-404d-8ef0-9ff99fbad1f9):
    /// at most 31 UTF-16 units, none of `: \ / ? * [ ]`, no apostrophe at
    /// either end, not empty and not "History", which Excel keeps to itself.
    static func sheetName(_ name: String) -> String {
        var cleaned = String(name.map { character -> Character in
            if ":\\/?*[]".contains(character) { return "_" }
            return character.unicodeScalars.contains { $0.properties.generalCategory == .control } ? " " : character
        })
        let ends = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "'"))
        cleaned = cleaned.trimmingCharacters(in: ends)
        while cleaned.utf16.count > 31 { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: ends)
        if cleaned.isEmpty { return "Sheet1" }
        return cleaned.lowercased() == "history" ? cleaned + "_" : cleaned
    }

    static func checkFits(columnCount: Int, rowCount: Int) throws {
        guard columnCount <= maxColumns else { throw WorkbookExportError.tooManyColumns(columnCount) }
        guard rowCount <= maxRows else { throw WorkbookExportError.tooManyRows }
    }

    mutating func begin(columns: [ColumnMeta]) throws -> Data? {
        try Self.checkFits(columnCount: columns.count, rowCount: 0)
        names = columns.map(\.name)
        for name in names where name.utf16.count > Self.maxCellLength {
            throw WorkbookExportError.cellTooLong(column: name, row: 0, length: name.utf16.count)
        }
        isWrittenAsText = Array(repeating: false, count: names.count)
        // A name leaves room for the button of the filter beside it.
        widths = names.map { $0.count + 3 }
        holdsNumbers = isWrittenAsText
        holdsText = isWrittenAsText
        var output = Data()
        try Self.wrap {
            for (name, text) in Self.fixedParts {
                try archive.begin(name, into: &output)
                try archive.write(Array((Self.declaration + text).utf8), into: &output)
            }
        }
        return output
    }

    /// Begins the part of the sheet with what stands before its rows, in the
    /// order of the schema (`CT_Worksheet`, ECMA-376 part 1, 18.3.1.99): a
    /// reader stops at an element out of its place.
    private mutating func beginSheet(into output: inout Data) throws {
        isBegun = true
        try archive.begin("xl/worksheets/sheet1.xml", into: &output)
        var sheet = Array("\(Self.declaration)<worksheet xmlns=\"\(Self.mainNamespace)\">".utf8)
        if !names.isEmpty {
            sheet += #"<sheetViews><sheetView workbookViewId="0">"#.utf8
            sheet += #"<pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>"#.utf8
        }
        sheet += #"<sheetFormatPr defaultRowHeight="15"/>"#.utf8
        if !names.isEmpty {
            sheet += "<cols>".utf8
            for (index, width) in widths.enumerated() {
                sheet += Array(#"<col min="\#(index + 1)" max="\#(index + 1)" width="\#(min(max(width, 8), 50))" customWidth="1"/>"#.utf8)
            }
            sheet += "</cols>".utf8
        }
        sheet += "<sheetData>".utf8
        if !names.isEmpty {
            rowDigits = [UInt8(ascii: "1")]
            sheet += #"<row r="1">"#.utf8
            for (index, name) in names.enumerated() {
                // A name stands on the side of its column: numbers and dates
                // are drawn at the right.
                let style = holdsNumbers[index] && !holdsText[index] ? Style.nameOfNumbers : .nameOfText
                try appendText(name, style: style, column: index, to: &sheet)
            }
            sheet += "</row>".utf8
        }
        try archive.write(sheet, into: &output)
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
        if !isBegun, rowCount == Self.rowsMeasured { try Self.wrap { try beginSheet(into: &output) } }
        if isBegun, xml.count >= Self.pendingLimit {
            try Self.wrap { try archive.write(xml, into: &output) }
            xml.removeAll(keepingCapacity: true)
        }
        pending = xml
        return output
    }

    mutating func end() throws -> Data? {
        var output = Data()
        try Self.wrap {
            if !isBegun { try beginSheet(into: &output) }
            var rest = pending
            rest += "</sheetData>".utf8
            if !names.isEmpty { rest += Array(#"<autoFilter ref="A1:\#(lastColumn)\#(rowCount + 1)"/>"#.utf8) }
            rest += #"<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>"#.utf8
            rest += #"<pageSetup orientation="landscape"/></worksheet>"#.utf8
            try archive.write(rest, into: &output)
            try archive.begin("xl/workbook.xml", into: &output)
            try archive.write(Array((Self.declaration + workbook).utf8), into: &output)
            try archive.finish(into: &output)
        }
        pending = []
        return output
    }

    private var lastColumn: String { String(decoding: Self.letters(ofColumn: max(0, names.count - 1)), as: UTF8.self) }

    /// The workbook part, written last: it names the range of the filter,
    /// which ends with the last row. Excel keeps that range under a hidden
    /// name beside the `autoFilter` of the sheet, and the row to repeat on
    /// each printed page under another (ECMA-376 part 1, 18.2.5).
    private var workbook: String {
        func escaped(_ text: String) -> String {
            var bytes: [UInt8] = []
            Self.appendEscaped(text, to: &bytes)
            return String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\"", with: "&quot;")
        }
        var text = #"<workbook xmlns="\#(Self.mainNamespace)" xmlns:r="\#(Self.relationshipNamespace)"><bookViews><workbookView/></bookViews>"#
        text += #"<sheets><sheet name="\#(escaped(sheetName))" sheetId="1" r:id="rId1"/></sheets>"#
        if !names.isEmpty {
            let sheet = "'\(escaped(sheetName.replacingOccurrences(of: "'", with: "''")))'"
            text += #"<definedNames><definedName name="_xlnm._FilterDatabase" localSheetId="0" hidden="1">"#
            text += "\(sheet)!$A$1:$\(lastColumn)$\(rowCount + 1)</definedName>"
            text += #"<definedName name="_xlnm.Print_Titles" localSheetId="0">\#(sheet)!$1:$1</definedName></definedNames>"#
        }
        return text + "</workbook>"
    }

    /// Excel shows a number of twelve digits or more with an exponent,
    /// 1.70411E+12, in a cell without a number format
    /// (https://support.microsoft.com/en-us/office/display-numbers-in-scientific-exponential-notation-f85a96c0-18a1-4249-81c3-e934cd2aae25).
    /// Order numbers and milliseconds since 1970 are such numbers, so whole
    /// ones get the format that shows every digit. A number written with an
    /// exponent keeps the general format: its column is as wide as its
    /// text, and all its digits would not fit there.
    private static func style(ofNumber text: String) -> Style? {
        guard !text.utf8.contains(where: { $0 == UInt8(ascii: "e") || $0 == UInt8(ascii: "E") }), let value = Double(text),
              abs(value) >= 1e11, value == value.rounded() else { return nil }
        return .everyDigit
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
                appendCell(text, style: Self.style(ofNumber: text), column: column, to: &xml)
            } else {
                try appendUnfitting(text, column: column, to: &xml)
            }
        case .double(let number):
            if Self.fitsRange(number) {
                appendCell(String(number), style: Self.style(ofNumber: String(number)), column: column, to: &xml)
            } else {
                try appendUnfitting(String(number), column: column, to: &xml)
            }
        case .decimal(let text):
            if let number = Self.number(text) {
                appendCell(number, style: Self.style(ofNumber: number), column: column, to: &xml)
            } else {
                try appendUnfitting(text, column: column, to: &xml)
            }
        case .date(let day):
            if let serial = Self.serial(of: day) {
                appendCell(String(serial), style: .day, column: column, to: &xml)
            } else {
                try appendUnfitting(value.fullText ?? "", column: column, to: &xml)
            }
        case .timestamp(let date, let hasTimezone):
            if let serial = Self.serial(of: date) {
                appendCell(String(serial), style: hasTimezone ? .moment : .time, column: column, to: &xml)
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
        let width = switch style {
        case .day: 11
        case .time: 20
        case .moment: 21
        default: value.utf8.count + 2
        }
        measure(width, isNumber: type == nil, column: column)
        appendReference(column: column, to: &xml)
        if let type { xml += Array(" t=\"\(type)\"".utf8) }
        if let style { xml += Array(" s=\"\(style.rawValue)\"".utf8) }
        xml += "><v>".utf8
        xml += value.utf8
        xml += "</v></c>".utf8
    }

    /// What a cell of a measured row asks of its column.
    private mutating func measure(_ width: Int, isNumber: Bool, column: Int) {
        guard !isBegun, column < widths.count else { return }
        widths[column] = max(widths[column], width)
        if isNumber { holdsNumbers[column] = true } else { holdsText[column] = true }
    }

    private mutating func appendText(_ text: String, style: Style? = nil, column: Int, to xml: inout [UInt8]) throws {
        let length = text.utf16.count
        guard length <= Self.maxCellLength else {
            throw WorkbookExportError.cellTooLong(
                column: column < names.count ? names[column] : String(decoding: Self.letters(ofColumn: column), as: UTF8.self),
                row: rowCount, length: length
            )
        }
        measure(length + 2, isNumber: false, column: column)
        appendReference(column: column, to: &xml)
        if let style { xml += Array(" s=\"\(style.rawValue)\"".utf8) }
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

    /// Everything but the sheet and the workbook, in the order of the
    /// archive. The styles hold the three date formats and the two looks of a
    /// column name: bold on a light grey with a line below, at the left or
    /// at the right. The name is given black letters with its fill, so that
    /// reading it does not depend on the colour a program gives to letters
    /// that have none.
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
                #"<numFmts count="3"><numFmt numFmtId="164" formatCode="yyyy-mm-dd"/>"#,
                #"<numFmt numFmtId="165" formatCode="yyyy-mm-dd hh:mm:ss"/>"#,
                #"<numFmt numFmtId="166" formatCode="yyyy-mm-dd hh:mm:ss&quot;Z&quot;"/></numFmts>"#,
                #"<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>"#,
                #"<font><b/><sz val="11"/><color rgb="FF000000"/><name val="Calibri"/></font></fonts>"#,
                #"<fills count="3"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>"#,
                #"<fill><patternFill patternType="solid"><fgColor rgb="FFEDEDED"/><bgColor indexed="64"/></patternFill></fill></fills>"#,
                #"<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border>"#,
                #"<border><left/><right/><top/><bottom style="thin"><color rgb="FF7F7F7F"/></bottom><diagonal/></border></borders>"#,
                #"<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>"#,
                #"<cellXfs count="7"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>"#,
                #"<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#,
                #"<xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#,
                #"<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1">"#,
                #"<alignment horizontal="left"/></xf>"#,
                #"<xf numFmtId="0" fontId="1" fillId="2" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1">"#,
                #"<alignment horizontal="right"/></xf>"#,
                #"<xf numFmtId="1" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>"#,
                #"<xf numFmtId="166" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs>"#,
                #"<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>"#,
            ].joined()
        ),
    ]
}
