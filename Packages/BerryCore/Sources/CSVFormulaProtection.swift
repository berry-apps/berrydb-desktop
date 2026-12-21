import Foundation

/// Keeps a CSV or TSV cell from running as a formula when the file is opened
/// in a spreadsheet. Excel, Numbers and LibreOffice read a cell that starts
/// with `=`, `+`, `-` or `@` as a formula, which can send cell contents to a
/// remote server through `HYPERLINK` or, in older Excel releases, start a
/// program. The fix OWASP describes is to start such a cell with an
/// apostrophe and quote it
/// (https://owasp.org/www-community/attacks/CSV_Injection).
public enum CSVFormulaProtection {
    /// The formula characters, the fullwidth forms a spreadsheet that
    /// normalizes input reads as those characters (U+FF1D, U+FF0B, U+FF0D,
    /// U+FF20), and tab, CR and LF, which some spreadsheets skip before
    /// looking for a formula character. All are on the OWASP list.
    static let triggers: Set<Unicode.Scalar> = [
        "=", "+", "-", "@", "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}", "\t", "\r", "\n",
    ]

    /// Whether `field` needs the apostrophe. A value that already starts with
    /// apostrophes before a formula character needs one too: that way
    /// `unprotect` removes exactly one apostrophe and every value survives a
    /// round trip through a protected file or the clipboard.
    ///
    /// The check reads code points, not `Character`s: a spreadsheet looks at
    /// the first code point, and Swift joins `=` and a following combining
    /// mark or variation selector into one `Character` that is not `=`.
    public static func needsProtection(_ field: String) -> Bool {
        guard let first = field.unicodeScalars.first(where: { $0 != "'" }) else { return false }
        return triggers.contains(first)
    }

    /// `field` with an apostrophe in front when it needs one, otherwise
    /// unchanged. Quoting is left to the caller, which knows the delimiter.
    public static func protect(_ field: String) -> String {
        needsProtection(field) ? "'" + field : field
    }

    /// Reverses `protect`: drops one leading apostrophe from a value that
    /// `protect` would have written that way, and leaves every other value
    /// alone.
    public static func unprotect(_ field: String) -> String {
        guard field.unicodeScalars.first == "'" else { return field }
        let rest = String(field.unicodeScalars.dropFirst())
        return needsProtection(rest) ? rest : field
    }
}
