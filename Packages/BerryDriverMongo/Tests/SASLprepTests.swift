import Foundation
import Testing

@testable import BerryDriverMongo

@Suite("SASLprep")
struct SASLprepTests {
    /// Compared scalar by scalar: `String` equality is canonical
    /// equivalence, which would hide a missing normalization.
    private func scalars(_ string: String) -> [UInt32] {
        string.unicodeScalars.map(\.value)
    }

    /// The table of RFC 4013 section 3
    /// (https://www.rfc-editor.org/rfc/rfc4013#section-3).
    @Test func saslPrepMatchesRFC4013Examples() throws {
        #expect(try scalars(SASLprep.prepare("I\u{AD}X")) == scalars("IX"))
        #expect(try scalars(SASLprep.prepare("user")) == scalars("user"))
        #expect(try scalars(SASLprep.prepare("USER")) == scalars("USER"))
        #expect(try scalars(SASLprep.prepare("\u{AA}")) == scalars("a"))
        #expect(try scalars(SASLprep.prepare("\u{2168}")) == scalars("IX"))
        #expect(throws: SASLprep.PreparationError.prohibitedCharacter) { try SASLprep.prepare("\u{7}") }
        #expect(throws: SASLprep.PreparationError.mixedDirections) { try SASLprep.prepare("\u{627}1") }
    }

    /// Spaces outside ASCII become U+0020 (RFC 3454 table C.1.2), U+200B
    /// among them, and composed and decomposed forms prepare alike.
    @Test func spacesAndCompositionAreNormalized() throws {
        #expect(try scalars(SASLprep.prepare("a\u{A0}b\u{3000}c\u{1680}d\u{200B}e")) == scalars("a b c d e"))
        #expect(try scalars(SASLprep.prepare("e\u{301}")) == [0xE9])
        #expect(try scalars(SASLprep.prepare("m\u{1EAD}t kh\u{1EA9}u")) == scalars("m\u{1EAD}t kh\u{1EA9}u"))
        #expect(try SASLprep.prepare("").isEmpty)
    }

    /// One character from each prohibited table of RFC 3454 that the mapping
    /// does not remove first: C.2.1, C.2.2, C.3, C.4, C.6, C.7, C.8, C.9.
    @Test(arguments: [0x7F, 0x85, 0x2028, 0xE000, 0x10FFFD, 0xFDD0, 0x1FFFE, 0xFFFD, 0x2FF0, 0x200E, 0xE0041] as [UInt32])
    func prohibitedCharactersAreRefused(value: UInt32) throws {
        let scalar = try #require(Unicode.Scalar(value))
        #expect(throws: SASLprep.PreparationError.self) { try SASLprep.prepare("a\(Character(scalar))b") }
    }

    /// RFC 5802 prepares a password as a stored string, which excludes code
    /// points newer than Unicode 3.2 (table A.1 of RFC 3454).
    @Test func charactersNewerThanUnicode3_2AreRefused() {
        #expect(throws: SASLprep.PreparationError.unassignedCharacter) { try SASLprep.prepare("a\u{1F600}") }
        #expect(throws: SASLprep.PreparationError.unassignedCharacter) { try SASLprep.prepare("\u{221}") }
    }

    /// RFC 3454 section 6. A digit is neither left to right nor right to
    /// left, so it may stand inside right-to-left text but not at its end.
    @Test func rightToLeftTextStartsAndEndsWithARightToLeftCharacter() throws {
        #expect(try scalars(SASLprep.prepare("\u{627}1\u{628}")) == [0x627, 0x31, 0x628])
        #expect(throws: SASLprep.PreparationError.mixedDirections) { try SASLprep.prepare("1\u{627}") }
        #expect(throws: SASLprep.PreparationError.mixedDirections) { try SASLprep.prepare("\u{627}a\u{628}") }
    }
}
