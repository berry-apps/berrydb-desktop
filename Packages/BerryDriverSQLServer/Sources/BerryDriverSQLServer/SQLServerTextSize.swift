import CFreeTDS
import Foundation

/// How many bytes of a `(max)`, `text`, `ntext` or `image` value the session
/// asks the server for. The server cuts a longer value there and says nothing
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-textsize-transact-sql),
/// so a value that may have reached the size is not handed on.
struct SQLServerTextSize: Sendable {
    let bytes: Int32

    /// A third of what the server would take. DB-Library counts the bytes of
    /// a value after its conversion to UTF-8 in a signed 32-bit number, and a
    /// character of one byte in a code page can take three in UTF-8. Past
    /// 2^31 - 1 the count turns negative, and `dbdata` then reports NULL
    /// (`_dbcoldata` in FreeTDS 1.6.5 `src/dblib/dblib.c`).
    static let whole = SQLServerTextSize(bytes: Int32.max / 3)

    /// Whether the server may have cut a value that arrived with `length`
    /// bytes. DB-Library does not tell which type a text had on the server,
    /// so a text counts with the most bytes it can have had there, two for
    /// each of UTF-8, as ASCII in an `nvarchar`; some whole values near the
    /// size are refused with the cut ones. A cut can fall a few bytes short
    /// of the size, before a character that does not fit: in a column with a
    /// UTF-8 collation SQL Server 2022 cut at 96 bytes for a size of 100.
    func mayHaveCut(length: Int, type: Int32) -> Bool {
        let limit = Int(bytes) - 16
        // Every value of a result comes through here, hardly any this long.
        guard 2 * length >= limit else { return false }
        switch Int(type) {
        case SYBCHAR, SYBVARCHAR, SYBTEXT: return true
        case SYBBINARY, SYBVARBINARY, SYBIMAGE: return length >= limit
        default: return false
        }
    }

    /// Whether `sql` may change the size for the batches after it. The word
    /// in a name or a comment counts as well: the size is then set again for
    /// nothing.
    static func isNamed(in sql: String) -> Bool { sql.names("textsize") }

    /// Whether `sql` may set a smaller size for its own results. The text of
    /// a string counts only in a batch that can run it: a result is refused
    /// for the `SET`, and a filter or a saved text may merely mention one.
    func isLowered(by sql: String) -> Bool {
        guard Self.isNamed(in: sql) else { return false }
        let code = Self.withoutQuotedText(sql)
        if setsSmallerSize(code) { return true }
        guard code.range(of: Self.execution, options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        return setsSmallerSize(sql)
    }

    /// `-1` stands for no limit, and what is not followed by a number counts
    /// as smaller.
    private func setsSmallerSize(_ sql: String) -> Bool {
        var rest = sql.startIndex..<sql.endIndex
        while let set = sql.range(of: Self.setStatement, options: [.regularExpression, .caseInsensitive], range: rest) {
            rest = set.upperBound..<sql.endIndex
            let number = sql[rest].drop { $0.isWhitespace }.prefix { "-0123456789".contains($0) }
            if number == "-1" { continue }
            guard let size = Int(number), size >= Int(bytes) else { return true }
        }
        return false
    }

    /// Comments can still stand between the words inside a dynamic batch.
    private static let setStatement = #"\bSET(?:\s|/\*(?s:.*?)\*/|--.*+)+TEXTSIZE\b"#
    private static let execution = #"\b(?:EXEC|EXECUTE|sp_executesql)\b"#

    /// `sql` with a space for each string, delimited name and comment. A
    /// block comment holds others whole
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/slash-star-comment-transact-sql).
    private static func withoutQuotedText(_ sql: String) -> String {
        let text = Array(sql.utf8)
        var code: [UInt8] = []
        var index = 0
        func follows(_ first: Character, _ second: Character) -> Bool {
            guard index + 1 < text.count else { return false }
            return text[index] == first.asciiValue && text[index + 1] == second.asciiValue
        }
        while index < text.count {
            if follows("-", "-") {
                while index < text.count, text[index] != UInt8(ascii: "\n") { index += 1 }
            } else if follows("/", "*") {
                var depth = 0
                repeat {
                    if follows("/", "*") {
                        depth += 1
                        index += 2
                    } else if follows("*", "/") {
                        depth -= 1
                        index += 2
                    } else {
                        index += 1
                    }
                } while depth > 0 && index < text.count
            } else if let close = closingQuote(for: text[index]) {
                // A doubled quote ends one string and starts the next, which
                // leaves out the same text.
                index += 1
                while index < text.count, text[index] != close { index += 1 }
                index += 1
            } else {
                code.append(text[index])
                index += 1
                continue
            }
            code.append(UInt8(ascii: " "))
        }
        return String(decoding: code, as: UTF8.self)
    }

    private static func closingQuote(for byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "'"), UInt8(ascii: "\""): byte
        case UInt8(ascii: "["): UInt8(ascii: "]")
        default: nil
        }
    }
}

extension String {
    /// Whether the text holds the name of an option, given in small letters,
    /// in capitals or small ones.
    ///
    /// Every batch is looked through before it is sent, one that restores a
    /// file of many megabytes included. `range(of:options:)` ignoring case
    /// takes 150 ms for each megabyte, so the bytes are compared here. Setting
    /// bit 0x20 turns an ASCII capital into its small letter, and `_` into
    /// DEL, on both sides.
    func names(_ option: String) -> Bool {
        let word = option.utf8.map { $0 | 0x20 }
        var sql = self
        return sql.withUTF8 { text in
            guard text.count >= word.count else { return false }
            for start in 0...(text.count - word.count) where text[start] | 0x20 == word[0] {
                if word.indices.allSatisfy({ text[start + $0] | 0x20 == word[$0] }) { return true }
            }
            return false
        }
    }
}
