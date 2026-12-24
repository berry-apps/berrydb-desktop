import Foundation
import Testing

@testable import BerryDataSourceKit

/// Values, spellings and errors are from the `decimal128-*.json` files of
/// MongoDB's `bson-corpus`
/// (https://github.com/mongodb/specifications/tree/master/source/bson-corpus).
@Suite("Decimal128")
struct Decimal128Tests {
    /// The 16 bytes as BSON stores them, least significant first.
    static let values: [(String, String)] = [
        ("0000000000000000000000000000007C", "NaN"),
        ("000000000000000000000000000000F8", "-Infinity"),
        ("F2AF967ED05C82DE3297FF6FDE3CF22F", "0.000001234567890123456789012345678901234"),
        ("01000000000000000000000000003E30", "0.1"),
        ("F2AF967ED05C82DE3297FF6FDE3C4030", "1234567890123456789012345678901234"),
        ("01000000000000000000000000000000", "1E-6176"),
        ("64000000000000000000000000002CB0", "-1.00E-8"),
        ("FFFFFFFF638E8D37C087ADBE09EDFF5F", "9.999999999999999999999999999999999E+6144"),
        ("0000000000000000000000000000FE5F", "0E+6111"),
        ("00000000000000000000000000000080", "-0E-6176"),
        ("EE0200000000000000000000000040B0", "-750"),
        ("EE0200000000000000000000000042B0", "-7.50E+3"),
        ("00000000000000000000000000003C30", "0.00"),
        ("000000807F1BCF85B27059C8A43CFE5F", "1.230000000000000000000000000000000E+6144"),
        ("185C0ACE0000000000000000000038B0", "-345678.5432"),
        ("05000000000000000000000000003430", "0.000005"),
        ("05000000000000000000000000003230", "5E-7"),
    ]

    @Test(arguments: values) func textAndBitsConvertBothWays(hex: String, text: String) throws {
        #expect(Self.decimal(hex).description == text)
        #expect(Decimal128(text) == Self.decimal(hex))
    }

    @Test(arguments: [
        ("-100E-10", "-1.00E-8"), ("nAn", "NaN"), ("-infiniTy", "-Infinity"), ("0E+2147483647", "0E+6111"),
        ("-00345678.5432", "-345678.5432"), ("000000.", "0"), (".5", "0.5"),
        ("1.23E+6144", "1.230000000000000000000000000000000E+6144"),
        ("100000000000000000000000000000000000", "1.000000000000000000000000000000000E+35"),
    ]) func otherSpellingsAreTheSameValue(text: String, canonical: String) {
        #expect(Decimal128(text)?.description == canonical)
    }

    /// Text that is no number, and numbers that would have to be rounded.
    @Test(arguments: [
        "", ".", "-", "1e", "E01", "..3", "1.3.4", "0sNaN", "Infi", "1 ", "0x1",
        "12345678901234567890123456789012345", "1E+6145", "1E-6177",
    ]) func anythingElseIsRefused(text: String) {
        #expect(Decimal128(text) == nil)
    }

    private static func decimal(_ hex: String) -> Decimal128 {
        let bytes = stride(from: 0, to: 32, by: 2).map { offset -> UInt64 in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt64(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        func word(_ part: ArraySlice<UInt64>) -> UInt64 { part.reversed().reduce(0) { $0 << 8 | $1 } }
        return Decimal128(high: word(bytes[8...]), low: word(bytes[..<8]))
    }
}
