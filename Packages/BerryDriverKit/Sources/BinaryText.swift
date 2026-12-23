import Foundation

/// A binary value as text that can be read back: `0x` and two hexadecimal
/// digits for each byte.
///
/// No text form is read back as bytes by every server. PostgreSQL reads
/// `\x…` from a string and takes `0x…` for the characters it is written with
/// (https://www.postgresql.org/docs/current/datatype-binary.html), while MySQL
/// (https://dev.mysql.com/doc/refman/8.4/en/hexadecimal-literals.html) and
/// SQL Server
/// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/constants-transact-sql#binary-constants)
/// have `0x…` as a literal and convert neither from a string. The app writes
/// one form for all of them, the one its grids show, and turns it into bytes
/// itself wherever it reads values for a binary column. Hexadecimal digits
/// hold no quote, line break or usual delimiter and nothing a spreadsheet
/// takes for a formula, which Base64 with its leading `+` can.
public enum BinaryText {
    static let prefix = "0x"

    /// What a text says when it is read for a binary column.
    public enum Reading: Equatable, Sendable {
        case bytes(Data)
        /// It starts like a binary value and is not one: an odd number of
        /// digits, or the start of a long value with an ellipsis, which is
        /// how a grid shows it and earlier versions exported it.
        case incomplete
        /// Something else, which the server is left to convert.
        case other
    }

    public static func text(_ data: Data) -> String {
        SQLQuoting.hex(data, prefix: prefix)
    }

    /// Appends `text(_:)` in ASCII without a string in between: an export
    /// would otherwise hold a file from a column three times over.
    public static func append(_ data: Data, to output: inout Data) {
        output.append(contentsOf: prefix.utf8)
        let digits = Array("0123456789abcdef".utf8)
        let blockSize = 32 * 1024
        data.withUnsafeBytes { bytes in
            for start in stride(from: 0, to: bytes.count, by: blockSize) {
                let block = bytes[start..<min(start + blockSize, bytes.count)]
                output.append(contentsOf: [UInt8](unsafeUninitializedCapacity: 2 * block.count) { buffer, count in
                    for byte in block {
                        buffer[count] = digits[Int(byte >> 4)]
                        buffer[count + 1] = digits[Int(byte & 0xF)]
                        count += 2
                    }
                })
            }
        }
    }

    /// Reads `0x…` and PostgreSQL's `\x…`, in either letter case.
    public static func read(_ text: String) -> Reading {
        let characters = text.utf8
        guard let marker = characters.dropFirst().first, marker == UInt8(ascii: "x") || marker == UInt8(ascii: "X"),
              let first = characters.first, first == UInt8(ascii: "0") || first == UInt8(ascii: "\\")
        else { return .other }
        guard characters.count.isMultiple(of: 2) else { return .incomplete }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2 - 1)
        var high: UInt8?
        for character in characters.dropFirst(2) {
            guard let digit = digit(character) else { return .incomplete }
            if let upper = high {
                bytes.append(upper << 4 | digit)
                high = nil
            } else {
                high = digit
            }
        }
        return .bytes(Data(bytes))
    }

    /// The value `text` stands for in a column whose type the catalog names
    /// `catalogType`, or nil when it is only part of a binary value. The type
    /// decides, not the text alone: `0x41` in a text column is four
    /// characters.
    public static func value(of text: String, forColumnOfType catalogType: String?) -> BerryValue? {
        guard isBinary(catalogType) else { return .text(text) }
        return switch read(text) {
        case .bytes(let data): .bytes(data)
        case .incomplete: nil
        case .other: .text(text)
        }
    }

    /// The types of the supported servers that hold plain bytes. A domain or
    /// an alias over one has a name of its own and is not among them.
    private static let binaryTypes: Set<String> = [
        "bytea", "binary", "varbinary", "image", "tinyblob", "blob", "mediumblob", "longblob",
    ]

    public static func isBinary(_ catalogType: String?) -> Bool {
        guard let catalogType else { return false }
        return binaryTypes.contains(ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces))
    }

    private static func digit(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }
}
