/// The one grammar a number must match to be written into SQL unquoted: an
/// optional sign, ASCII digits with an optional decimal point, and an optional
/// exponent, e.g. `-1.5`, `.5`, `1.`, `1E+10`. Any other text built from the
/// same characters can change the statement around it: `1--` turns the rest
/// of the line into a comment. Such text is quoted or refused instead.
///
/// Only ASCII digits count. `Character.isNumber` and a regular expression's
/// `\d` also accept digits of other scripts, which SQL does not parse as a
/// number, so the check compares UTF-8 bytes directly.
public enum SQLNumericLiteral {
    public static func isValid(_ text: String) -> Bool {
        var bytes = text.utf8.makeIterator()
        var byte = bytes.next()

        func skipSign() {
            if byte == UInt8(ascii: "+") || byte == UInt8(ascii: "-") { byte = bytes.next() }
        }
        func countDigits() -> Int {
            var count = 0
            while let current = byte, current >= UInt8(ascii: "0"), current <= UInt8(ascii: "9") {
                count += 1
                byte = bytes.next()
            }
            return count
        }

        skipSign()
        var mantissaDigits = countDigits()
        if byte == UInt8(ascii: ".") {
            byte = bytes.next()
            mantissaDigits += countDigits()
        }
        guard mantissaDigits > 0 else { return false }

        if byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") {
            byte = bytes.next()
            skipSign()
            guard countDigits() > 0 else { return false }
        }
        return byte == nil
    }
}
