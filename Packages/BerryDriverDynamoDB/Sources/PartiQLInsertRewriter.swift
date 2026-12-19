import BerryDriverKit
import Foundation

/// `ChangeSet` (BerryCore, untouched — out of scope to modify per
/// task scope) always generates INSERT as
/// `INSERT INTO <table> ("col1", "col2") VALUES (<lit1>, <lit2>)` — valid
/// generic SQL, but NOT valid DynamoDB PartiQL. Verified against
/// dynamodb-local: that exact shape is rejected with
/// `ValidationException: Statement wasn't well formed`. DynamoDB PartiQL only
/// supports `INSERT INTO <table> VALUE {'col1': lit1, 'col2': lit2}`
/// (singular VALUE, a map/tuple literal).
///
/// This rewriter recognizes ChangeSet's exact deterministic shape (it fully
/// controls what `quoteIdentifier`/`literal` produce, so the shape is known
/// precisely) and translates it into the tuple form DynamoDB accepts. Any
/// statement that doesn't match this exact pattern — including a
/// hand-written `INSERT INTO t VALUE {...}` typed directly into the SQL
/// editor — passes through completely unchanged.
///
/// The scanner reads quotes by Unicode scalar, so it finds every quote the
/// dialect doubles (`SQLQuoting`). A quote followed by a combining mark is
/// one `Character`, which does not equal the quote, so a scan by
/// `Character` would take the doubled quote in `'x''` U+0301 `'` for the end
/// of the string and split the value list in the wrong place.
enum PartiQLInsertRewriter {
    private typealias Scalars = Substring.UnicodeScalarView

    static func rewrite(_ sql: String) -> String {
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.uppercased().hasPrefix("INSERT INTO ") else { return sql }

        var rest: Scalars = trimmed.unicodeScalars.dropFirst("INSERT INTO ".unicodeScalars.count)
        guard let table = consumeIdentifier(&rest) else { return sql }
        rest = consumeWhitespace(rest)
        guard rest.first == "(" else { return sql }
        rest = rest.dropFirst()
        guard let (columnsText, afterColumns) = consumeBalanced(rest) else { return sql }

        rest = consumeWhitespace(afterColumns)
        guard Substring(rest).uppercased().hasPrefix("VALUES") else { return sql }
        rest = consumeWhitespace(rest.dropFirst("VALUES".unicodeScalars.count))
        guard rest.first == "(" else { return sql }
        rest = rest.dropFirst()
        guard let (valuesText, afterValues) = consumeBalanced(rest) else { return sql }
        guard consumeWhitespace(afterValues).isEmpty else { return sql }

        let columns = splitTopLevel(columnsText).map(unquoteIdentifier)
        let values = splitTopLevel(valuesText)
        guard columns.count == values.count, !columns.isEmpty else { return sql }

        let tuple = zip(columns, values).map { "\(singleQuoted($0)): \($1)" }.joined(separator: ", ")
        return "INSERT INTO \(table) VALUE {\(tuple)}"
    }

    // MARK: - Small hand scanner over the deterministic ChangeSet shape

    private static func consumeWhitespace(_ s: Scalars) -> Scalars {
        var s = s
        while let first = s.first, first.properties.isWhitespace { s = s.dropFirst() }
        return s
    }

    /// Consumes one `"quoted identifier"` (`""` doubling for an embedded
    /// quote) from the front of `s`, returning the source text INCLUDING
    /// quotes (e.g. `"Music"`), with `s` advanced past it.
    private static func consumeIdentifier(_ s: inout Scalars) -> String? {
        guard s.first == "\"" else { return nil }
        var i = s.index(after: s.startIndex)
        while i < s.endIndex {
            if s[i] == "\"" {
                let next = s.index(after: i)
                if next < s.endIndex, s[next] == "\"" { i = s.index(after: next); continue }
                let result = String(s[s.startIndex...i])
                s = s[s.index(after: i)...]
                return result
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// Consumes content up to (and including) the `)` matching an opening
    /// `(` the caller already stripped — tracks quote state so a `)` or `,`
    /// inside a `'...'`/`"..."` literal doesn't confuse the depth count.
    /// Returns (content before the closing paren, remainder after it).
    private static func consumeBalanced(_ s: Scalars) -> (String, Scalars)? {
        var depth = 1
        var inSingle = false
        var inDouble = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if inSingle {
                if c == "'" {
                    let next = s.index(after: i)
                    if next < s.endIndex, s[next] == "'" { i = s.index(after: next); continue }
                    inSingle = false
                }
            } else if inDouble {
                if c == "\"" {
                    let next = s.index(after: i)
                    if next < s.endIndex, s[next] == "\"" { i = s.index(after: next); continue }
                    inDouble = false
                }
            } else {
                switch c {
                case "'": inSingle = true
                case "\"": inDouble = true
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 {
                        return (String(s[s.startIndex..<i]), s[s.index(after: i)...])
                    }
                default: break
                }
            }
            i = s.index(after: i)
        }
        return nil
    }

    /// Splits on top-level commas only — same quote-awareness as `consumeBalanced`,
    /// so a value like `'Hello, World'` is not split mid-string.
    private static func splitTopLevel(_ text: String) -> [String] {
        var parts: [String] = []
        var current = String.UnicodeScalarView()
        var inSingle = false
        var inDouble = false
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if inSingle {
                current.append(c)
                if c == "'" {
                    if i + 1 < scalars.count, scalars[i + 1] == "'" { current.append(scalars[i + 1]); i += 2; continue }
                    inSingle = false
                }
            } else if inDouble {
                current.append(c)
                if c == "\"" {
                    if i + 1 < scalars.count, scalars[i + 1] == "\"" { current.append(scalars[i + 1]); i += 2; continue }
                    inDouble = false
                }
            } else if c == "," {
                parts.append(String(current).trimmingCharacters(in: .whitespaces))
                current = String.UnicodeScalarView()
            } else {
                if c == "'" { inSingle = true }
                if c == "\"" { inDouble = true }
                current.append(c)
            }
            i += 1
        }
        parts.append(String(current).trimmingCharacters(in: .whitespaces))
        return parts
    }

    /// The name inside a `"quoted identifier"`, with each doubled quote
    /// read as one; text that is not quoted is returned as it is.
    private static func unquoteIdentifier(_ quoted: String) -> String {
        let scalars = Array(quoted.unicodeScalars)
        guard scalars.count >= 2, scalars.first == "\"", scalars.last == "\"" else { return quoted }
        var name = String.UnicodeScalarView()
        var i = 1
        while i < scalars.count - 1 {
            name.append(scalars[i])
            i += scalars[i] == "\"" && scalars[i + 1] == "\"" ? 2 : 1
        }
        return String(name)
    }

    /// PartiQL tuple keys are single-quoted strings, with the same `''`
    /// escaping as PartiQL string literals generally.
    private static func singleQuoted(_ raw: String) -> String {
        SQLQuoting.quoted(raw, open: "'", close: "'")
    }
}
