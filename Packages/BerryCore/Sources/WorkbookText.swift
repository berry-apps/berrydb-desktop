import Foundation

/// What a workbook (ECMA-376 part 1) asks of the names of its sheets, the
/// references to its cells and the text and numbers in them. The limits are
/// those of Excel
/// (https://support.microsoft.com/en-us/office/excel-specifications-and-limits-1672b34d-7043-467e-8e27-269d656771c3).
public enum WorkbookText {
    /// The columns of a sheet.
    public static let maxColumns = 16_384
    /// The text of a cell, counted in UTF-16 code units, as Excel counts it.
    public static let maxCellLength = 32_767

    /// The namespace of a sheet, the workbook and the styles.
    public static let mainNamespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    /// What the namespaces of the content types and the relationships start with.
    public static let packageNamespace = "http://schemas.openxmlformats.org/package/2006"
    /// The namespace of `r:id`, which the types of relationships start with.
    public static let relationshipNamespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

    /// A name Excel takes for a sheet
    /// (https://support.microsoft.com/en-us/office/rename-a-worksheet-3f1f7148-ee83-404d-8ef0-9ff99fbad1f9):
    /// at most 31 UTF-16 units, none of `: \ / ? * [ ]`, no apostrophe at
    /// either end, not empty and not "History", which Excel keeps to itself.
    /// The characters are replaced by scalar: with a combining mark behind it
    /// a slash is another `Character`.
    public static func sheetName(_ name: String) -> String {
        let refused = ":\\/?*[]".unicodeScalars
        // One space for the end of a line.
        let scalars = name.replacing("\r\n", with: "\n").unicodeScalars.map { scalar -> Unicode.Scalar in
            if refused.contains(scalar) { return "_" }
            return scalar.properties.generalCategory == .control ? " " : scalar
        }
        var cleaned = String(String.UnicodeScalarView(scalars))
        let ends = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "'"))
        cleaned = cleaned.trimmingCharacters(in: ends)
        while cleaned.utf16.count > 31 { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: ends)
        if cleaned.isEmpty { return "Sheet1" }
        return cleaned.lowercased() == "history" ? cleaned + "_" : cleaned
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
    /// A quotation mark stays as it is; `attribute` is for the value of one.
    public static func appendEscaped(_ text: String, to xml: inout [UInt8]) {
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

    /// Text as the value of an attribute between quotation marks.
    /// `.literal`, here and in `sheetReference`: a parser reads code points,
    /// and without it a quote with a combining mark behind it is not found.
    public static func attribute(_ text: String) -> String {
        var xml: [UInt8] = []
        appendEscaped(text, to: &xml)
        return String(decoding: xml, as: UTF8.self).replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
    }

    /// The name of a sheet in front of a reference to its cells, not yet
    /// escaped: `it's` is `'it''s'`.
    public static func sheetReference(_ name: String) -> String {
        "'\(name.replacingOccurrences(of: "'", with: "''", options: .literal))'"
    }

    /// Whether Excel stores `number`: no infinity, no NaN, nothing above
    /// 9.99999999999999E+307 and nothing nearer to zero than 2.2251E-308.
    public static func isStored(_ number: Double) -> Bool {
        number == 0 || (number.isNormal && abs(number) <= 9.999_999_999_999_99e307)
    }

    /// The letters of a column counted from 0: `A` to `Z`, then `AA`.
    public static func letters(ofColumn index: Int) -> [UInt8] {
        var letters: [UInt8] = []
        var rest = index + 1
        while rest > 0 {
            letters.insert(UInt8(ascii: "A") + UInt8((rest - 1) % 26), at: 0)
            rest = (rest - 1) / 26
        }
        return letters
    }
}
