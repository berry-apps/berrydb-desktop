/// A MySQL or MariaDB string literal that the server reads back as the given
/// text under every `sql_mode`, so the same SQL is right on a live session
/// and in an exported script loaded somewhere else.
///
/// A backslash is the one character the modes read differently: under the
/// default mode it starts an escape sequence inside `'…'`, so `'x\'` never
/// ends and `'C:\new'` holds a newline, while under `NO_BACKSLASH_ESCAPES`
/// it is an ordinary character
/// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
/// https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_no_backslash_escapes).
/// No quoted spelling of `\` reads the same in both modes, and the mode can
/// change at any time within a session with `SET sql_mode`, so escaping by
/// the mode read at connect time could still double a backslash the server
/// then keeps. Text with a backslash is therefore written as a hexadecimal
/// literal of its UTF-8 bytes with a `_utf8mb4` introducer, which holds no
/// backslash and no quote to escape. Without the introducer a hexadecimal
/// literal is a binary string, not text in a character set; with it the
/// value is a utf8mb4 character string (MySQL:
/// https://dev.mysql.com/doc/refman/8.4/en/hexadecimal-literals.html;
/// MariaDB lists `_utf8mb3 X'61'` as "a character string literal with an
/// introducer with hex notation" at
/// https://mariadb.com/kb/en/setting-character-sets-and-collations/). The
/// server-backed `MySQLBackslashWritePathTests` check that it fills a JSON
/// column and matches a `utf8mb4_bin` and a `latin1` column the way a
/// quoted literal does, under both modes.
///
/// Text without a backslash keeps the readable `'…'` form with `'` doubled,
/// which reads the same in every mode. Both forms are built from UTF-8 bytes,
/// so a backslash or quote followed by a combining mark, which `Character`
/// comparison sees as a different character, is still found.
///
/// The hexadecimal form spends two characters of statement text on each
/// byte of the value, so a value with a backslash counts twice its size
/// against `max_allowed_packet`, the largest statement the server accepts
/// (https://dev.mysql.com/doc/refman/8.4/en/packet-too-large.html), and a
/// statement holding one larger than about half the limit is refused. The
/// cost is accepted because only values that contain a backslash pay it,
/// and a refused statement reports an error, while the quoted form stores
/// altered bytes or fails under one of the two modes.
///
/// The hexadecimal form is an expression, not a string token, so it is not
/// accepted where MySQL's grammar requires a quoted string, such as the
/// password of `IDENTIFIED BY`. `quoted(_:)` returns the quoted form for
/// text without a backslash and nil otherwise: no quoted form of a backslash
/// is right in every mode, so `MySQLDialect.plainQuotedString` escapes one
/// for the mode read from the session.
/// This lives in BerryDriverKit, not the MySQL driver, because the
/// statistics harvester builds MySQL catalog queries without depending on
/// any driver module.
public enum MySQLStringLiteral {
    private static let backslash = UInt8(ascii: "\\")
    private static let quote = UInt8(ascii: "'")

    public static func render(_ text: String) -> String {
        if let literal = quoted(text) { return literal }
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(12 + text.utf8.count * 2)
        bytes += Array("_utf8mb4 X'".utf8)
        for byte in text.utf8 {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0F)])
        }
        bytes.append(quote)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `'…'` with each `'` doubled, or nil when `text` contains a backslash.
    public static func quoted(_ text: String) -> String? {
        guard !text.utf8.contains(backslash) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count + 2)
        bytes.append(quote)
        for byte in text.utf8 {
            bytes.append(byte)
            if byte == quote { bytes.append(quote) }
        }
        bytes.append(quote)
        return String(decoding: bytes, as: UTF8.self)
    }
}
