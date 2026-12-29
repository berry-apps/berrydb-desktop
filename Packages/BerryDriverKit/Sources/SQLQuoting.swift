import Foundation

/// Quoting of SQL text that finds every delimiter, including one followed by
/// a combining mark.
///
/// A delimiter followed by a combining mark, such as `'` followed by U+0301,
/// is one `Character`, an extended grapheme cluster
/// (https://docs.swift.org/swift-book/documentation/the-swift-programming-language/stringsandcharacters/#Extended-Grapheme-Clusters),
/// which does not equal the delimiter, so a search by `Character` misses
/// it. `NSString`'s `replacingOccurrences(of:with:)` without the literal
/// search option misses it too: on macOS 27.3 it returned `x'` U+0301
/// unchanged when asked to replace `'` with `''`, and doubled the quote
/// with the literal option. SQLite reads the quote on its own: the sqlite3
/// 3.54.0 shell, given a string literal with a quote followed by U+0301,
/// ended the string at that quote.
/// `PostgresBulkIntrospectionTests` checks the doubled form against a
/// PostgreSQL server.
///
/// The work is done on UTF-8 bytes, as `MySQLStringLiteral` does, because
/// it runs for every text value of a SQL export or grid edit. Every byte of
/// a multi-byte UTF-8 sequence is 0x80 or above, so an ASCII delimiter byte
/// is always the delimiter itself and never part of another character.
public enum SQLQuoting {
    /// `text` between `open` and `close`, with each `close` in it doubled,
    /// the escape SQL uses inside `'…'`, `"…"`, and T-SQL's `[…]`. Both
    /// delimiters must be ASCII. A string constant for SQL Server needs more,
    /// see `transactSQL(_:)`.
    public static func quoted(_ text: String, open: Unicode.Scalar, close: Unicode.Scalar) -> String {
        let openByte = UInt8(ascii: open)
        let closeByte = UInt8(ascii: close)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 2)
        bytes.append(openByte)
        for byte in text.utf8 {
            bytes.append(byte)
            if byte == closeByte { bytes.append(closeByte) }
        }
        bytes.append(closeByte)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A text of any characters for SQL Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/nchar-and-nvarchar-transact-sql).
    public static func unicode(_ text: String) -> String { "N" + transactSQL(text) }

    /// `'…'` for SQL Server, which reads it back as `text`.
    ///
    /// In a constant the server leaves out a backslash in front of a line
    /// feed, or of a carriage return and a line feed, together with that
    /// break
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-backslash).
    /// In front of a carriage return alone it leaves out the backslash and
    /// keeps the return (SQL Server 2022 and 2025). So one more backslash and
    /// line feed go in between, for the server to leave out. A backslash at
    /// the end of the text is kept.
    public static func transactSQL(_ text: String) -> String {
        let quote = UInt8(ascii: "'")
        let backslash = UInt8(ascii: "\\")
        let lineFeed = UInt8(ascii: "\n")
        let carriageReturn = UInt8(ascii: "\r")
        guard text.utf8.contains(backslash) else { return quoted(text, open: "'", close: "'") }
        let source = Array(text.utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(source.count + 8)
        bytes.append(quote)
        for (place, byte) in source.enumerated() {
            bytes.append(byte)
            if byte == quote { bytes.append(quote) }
            guard byte == backslash, place + 1 < source.count else { continue }
            let next = source[place + 1]
            if next == lineFeed || next == carriageReturn { bytes += [backslash, lineFeed] }
        }
        bytes.append(quote)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// A text for PostgreSQL that every session reads back as `text`.
    ///
    /// With a backslash in it the text is written as `E'…'`, with backslash
    /// and quote doubled: that form is read alike whatever
    /// `standard_conforming_strings` says, while in `'…'` a backslash is an
    /// ordinary character only where the setting is on, its default since
    /// PostgreSQL 9.1
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE).
    /// The quote is doubled there too, because `\'` depends on another
    /// setting, `backslash_quote`. Other text stays in the standard form,
    /// which every tool reads.
    ///
    /// It lives here for the statistics harvester, which depends on no driver.
    public static func postgres(_ text: String) -> String {
        let quote = UInt8(ascii: "'")
        let backslash = UInt8(ascii: "\\")
        guard text.utf8.contains(backslash) else { return quoted(text, open: "'", close: "'") }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 8)
        bytes.append(contentsOf: "E'".utf8)
        for byte in text.utf8 {
            bytes.append(byte)
            if byte == quote || byte == backslash { bytes.append(byte) }
        }
        bytes.append(quote)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `data` in hexadecimal between `prefix` and `suffix`, for a literal. A
    /// file stored in a column is written through here whole, so the digits
    /// go into one buffer: a string for each byte takes sixteen times the
    /// memory of the value.
    public static func hex(_ data: Data, prefix: String, suffix: String = "") -> String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(prefix.utf8.count + 2 * data.count + suffix.utf8.count)
        bytes.append(contentsOf: prefix.utf8)
        for byte in data {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0xF)])
        }
        bytes.append(contentsOf: suffix.utf8)
        return String(decoding: bytes, as: UTF8.self)
    }
}
