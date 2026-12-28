import Foundation

/// What a workbook (ECMA-376 part 1) asks of the names of its sheets, the
/// references to its cells and the text in them.
public enum WorkbookText {
    /// A name Excel takes for a sheet
    /// (https://support.microsoft.com/en-us/office/rename-a-worksheet-3f1f7148-ee83-404d-8ef0-9ff99fbad1f9):
    /// at most 31 UTF-16 units, none of `: \ / ? * [ ]`, no apostrophe at
    /// either end, not empty and not "History", which Excel keeps to itself.
    public static func sheetName(_ name: String) -> String {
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

    /// Text as the content of an element. XML 1.0 has no way to write most
    /// control characters, U+FFFE and U+FFFF, not even as a reference
    /// (https://www.w3.org/TR/xml/#charsets), so they take the form
    /// `_xHHHH_` that a workbook defines for them (ECMA-376 part 1,
    /// 22.9.2.19). An underscore that would start such a form in the text
    /// itself is written as `_x005F_`. A carriage return is a character
    /// reference: a parser turns a literal one into a line feed, and the
    /// `_x000D_` Excel writes for it is shown letter by letter by Quick Look
    /// on macOS 27.3, where LibreOffice 26.8 reads both.
    /// A quotation mark stays as it is: an attribute value needs `&quot;` for
    /// it as well.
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
