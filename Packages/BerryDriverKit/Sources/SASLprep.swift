import Foundation

/// SASLprep (RFC 4013), which SCRAM-SHA-256 of MongoDB and PostgreSQL
/// applies to a password before deriving a key from it, so that the same
/// password typed in two Unicode forms signs in:
/// https://www.rfc-editor.org/rfc/rfc4013.
///
/// RFC 5802 section 2.2 treats the password as a "stored string", which
/// prohibits code points Unicode 3.2 had not assigned.
package enum SASLprep {
    /// The messages name the rule only. A character of the password would
    /// otherwise reach an error view or a log.
    package enum PreparationError: Error, LocalizedError, Equatable {
        case prohibitedCharacter
        case unassignedCharacter
        case mixedDirections

        package var errorDescription: String? {
            switch self {
            case .prohibitedCharacter:
                return "The password has a character SCRAM-SHA-256 does not allow, such as a control character"
            case .unassignedCharacter:
                return "The password has a character SCRAM-SHA-256 does not allow: "
                    + "it is not part of Unicode 3.2, as most emoji are not"
            case .mixedDirections:
                return "The password mixes right-to-left and left-to-right text in a way SCRAM-SHA-256 does not allow"
            }
        }
    }

    package static func prepare(_ string: String) throws -> String {
        // The profile leaves printable ASCII unchanged.
        if string.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) { return string }

        var mapped = String.UnicodeScalarView()
        for scalar in string.unicodeScalars {
            // U+200B is in both tables. ICU, which MongoDB prepares a new
            // user's password with, maps it to a space:
            // https://github.com/unicode-org/icu/blob/main/icu4c/source/data/sprep/rfc4013.txt.
            if SASLprepTables.contains(scalar, in: SASLprepTables.nonASCIISpace) {
                mapped.append(" ")
            } else if !SASLprepTables.contains(scalar, in: SASLprepTables.mappedToNothing) {
                mapped.append(scalar)
            }
        }
        // Checked before the normalization, which follows the system's
        // Unicode version and may turn a newer character into an older one.
        guard mapped.allSatisfy(isAssignedInUnicode3_2) else { throw PreparationError.unassignedCharacter }

        let normalized = String(mapped).precomposedStringWithCompatibilityMapping
        let scalars = normalized.unicodeScalars
        guard !scalars.contains(where: { SASLprepTables.contains($0, in: SASLprepTables.prohibited) }) else {
            throw PreparationError.prohibitedCharacter
        }
        try checkDirections(scalars)
        return normalized
    }

    /// The same answer as table A.1 of RFC 3454 for every code point
    /// (compared over the whole range on macOS 27.3).
    private static func isAssignedInUnicode3_2(_ scalar: Unicode.Scalar) -> Bool {
        guard let age = scalar.properties.age else { return false }
        return (age.major, age.minor) <= (3, 2)
    }

    /// RFC 3454 section 6: a string with a right-to-left character has no
    /// left-to-right one, and both starts and ends with a right-to-left one.
    private static func checkDirections(_ scalars: String.UnicodeScalarView) throws {
        func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
            SASLprepTables.contains(scalar, in: SASLprepTables.rightToLeft)
        }
        guard let first = scalars.first, let last = scalars.last, scalars.contains(where: isRightToLeft) else { return }
        guard isRightToLeft(first), isRightToLeft(last),
              !scalars.contains(where: { SASLprepTables.contains($0, in: SASLprepTables.leftToRight) })
        else { throw PreparationError.mixedDirections }
    }
}
