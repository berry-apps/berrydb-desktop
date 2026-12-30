import Foundation
import GRDB

/// Masks passwords in the statements of history and saved replays. A `Rule`
/// says which.
///
/// `Rule.accounts` is the work of the migration `v40-mask-history-passwords`,
/// which masks the account passwords that were recorded in the clear. It is
/// frozen: a registered migration must do the same thing in every build, so
/// it does not share or follow the code that masks a statement before it is
/// recorded, and what it finds may not change.
///
/// It touches only statements that create or change an account, and in them
/// only the characters between the quotes of a password. A query on a column
/// called `password`, or text that merely quotes such a statement, stays as
/// it was recorded.
enum HistoryPasswordMigration {
    static let mask = "••••••"

    /// Which statements are read, and what is masked in them.
    struct Rule: Sendable {
        /// One of these stands in each statement to read. `LIKE` ignores the
        /// case of ASCII letters
        /// (https://www.sqlite.org/lang_expr.html#like).
        let words: [String]
        /// One of these as well, when there are any.
        var heads: [String] = []
        /// Whether each statement with a NUL is read as well. `LIKE` compares
        /// up to the first NUL alone (`patternCompare` in
        /// https://github.com/sqlite/sqlite/blob/version-3.51.0/src/func.c),
        /// and `instr` goes on behind it.
        var readsBehindNUL = false
        /// Whether a replay with a mask in its statement loses its plan, which
        /// can repeat what the mask stands for. One that is nothing but a plan
        /// goes as a whole, unless a person wrote a note on it.
        var losesPlan = false
        /// Reads a statement as the engine of its connection does, nil when
        /// that connection is gone.
        let read: @Sendable (_ sql: String, _ driver: String?) -> Masked
        /// Reads each statement in the result of a script, also when the script
        /// stays. Without it `read` does, and only when the script changes.
        var readInResult: (@Sendable (_ sql: String, _ driver: String?) -> Masked)?

        func candidate(_ column: String) -> String {
            let hints = [words, heads].filter { !$0.isEmpty }
                .map { "(" + $0.map { "\(column) LIKE '%\($0)%'" }.joined(separator: " OR ") + ")" }
                .joined(separator: " AND ")
            return readsBehindNUL ? "(\(hints) OR instr(\(column), char(0)) > 0)" : hints
        }

        static let accounts = Rule(words: ["password", "identified"]) { sql, driver in
            let found = passwords(in: sql, driver: driver)
            return Masked(sql: masked(sql, found), hasPassword: !found.ranges.isEmpty) { masked(message: $0, sql: sql, found) }
        }
    }

    struct Masked {
        let sql: String
        /// Whether a password was found, else the row stays.
        let hasPassword: Bool
        /// What the server said about the statement, without the passwords.
        let message: (String) -> String
    }

    static func maskPasswords(_ db: Database) throws { _ = try maskPasswords(db, by: .accounts) }

    /// Whether a row changed.
    static func maskPasswords(_ db: Database, by rule: Rule) throws -> Bool {
        let history = try maskHistory(db, by: rule), replays = try maskReplays(db, by: rule)
        return history || replays
    }

    private static func maskHistory(_ db: Database, by rule: Rule) throws -> Bool {
        var hasMasked = false
        // One row at a time: a statement can be megabytes long.
        for id in try Int64.fetchAll(db, sql: "SELECT rowid FROM query_history WHERE \(rule.candidate("sql"))") {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT entry.sql AS sql, entry.errorMessage AS errorMessage, profile.driverID AS driverID
                FROM query_history entry LEFT JOIN connection_profile profile ON profile.id = entry.profileID
                WHERE entry.rowid = ?
                """, arguments: [id])
            else { continue }
            let kept = rule.read(row["sql"], row["driverID"])
            guard kept.hasPassword else { continue }
            let message: String? = row["errorMessage"]
            try db.execute(
                sql: "UPDATE query_history SET sql = ?, errorMessage = ? WHERE rowid = ?",
                arguments: [kept.sql, message.map(kept.message), id]
            )
            hasMasked = true
        }
        return hasMasked
    }

    private static func maskReplays(_ db: Database, by rule: Rule) throws -> Bool {
        var hasMasked = false
        for id in try Int64.fetchAll(db, sql: "SELECT rowid FROM query_replay WHERE \(rule.candidate("sql"))") {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT replay.sql AS sql, profile.driverID AS driverID
                FROM query_replay replay LEFT JOIN connection_profile profile ON profile.id = replay.profileID
                WHERE replay.rowid = ?
                """, arguments: [id])
            else { continue }
            let kept = rule.read(row["sql"], row["driverID"])
            guard kept.hasPassword else { continue }
            // The hash groups the snapshots of one statement, and it is an
            // unkeyed 64-bit hash of its text: a short password can be found
            // by hashing guesses. It is taken again from the masked text,
            // which is also what a new snapshot of the statement is filed
            // under.
            try db.execute(
                sql: "UPDATE query_replay SET sql = ?, queryHash = ? WHERE rowid = ?",
                arguments: [kept.sql, hash(of: kept.sql), id]
            )
            hasMasked = true
        }
        guard rule.losesPlan else { return hasMasked }
        try db.execute(sql: "DELETE FROM query_replay WHERE isPlanOnly AND note IS NULL AND instr(sql, ?) > 0", arguments: [mask])
        hasMasked = hasMasked || db.changesCount > 0
        try db.execute(
            sql: """
                UPDATE query_replay SET planJSON = NULL, keptPlan = NULL, planKind = NULL
                WHERE instr(sql, ?) > 0 AND (planJSON IS NOT NULL OR keptPlan IS NOT NULL)
                """,
            arguments: [mask]
        )
        return hasMasked || db.changesCount > 0
    }

    // MARK: Masking

    /// What the passwords of a statement are.
    struct Passwords: Equatable {
        /// UTF-8 offsets between the quotes, in order, none empty.
        var ranges: [Range<Int>] = []
        /// Whether the server may have ended a password somewhere else than
        /// the range does, so that its excerpt can start inside it.
        var endIsUncertain = false
    }

    static func masked(_ sql: String, _ found: Passwords) -> String {
        let text = Array(sql.utf8)
        var result: [UInt8] = []
        var cursor = 0
        for range in found.ranges {
            result += text[cursor..<range.lowerBound]
            result += Array(mask.utf8)
            cursor = range.upperBound
        }
        result += text[cursor...]
        return String(decoding: result, as: UTF8.self)
    }

    /// A server's error quotes the piece of the statement it stopped at.
    static func masked(message: String, sql: String, _ found: Passwords) -> String {
        let text = Array(sql.utf8)
        var message = Array(message.utf8)
        for range in found.ranges {
            let written = Array(text[range])
            message = masking(written, in: message)
            let value = undoubled(written)
            if value != written { message = masking(value, in: message) }
        }
        let result = String(decoding: message, as: UTF8.self)
        guard found.endIsUncertain, let near = result.range(of: " near ", options: .caseInsensitive) else { return result }
        return String(result[..<near.upperBound]) + "'\(mask)'"
    }

    private static func undoubled(_ text: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        var index = 0
        while index < text.count {
            result.append(text[index])
            index += text[index] == quote && index + 1 < text.count && text[index + 1] == quote ? 2 : 1
        }
        return result
    }

    /// Masks `password` where a quote, or the `$` that ends a dollar-quote
    /// tag, stands right before it: all of it, its first eight bytes or more,
    /// or as much as fits before the `' at line` that ends MySQL's excerpt. A
    /// match without the quote is a word of the message.
    private static func masking(_ password: [UInt8], in text: [UInt8]) -> [UInt8] {
        let excerptEnd = Array("' at line ".utf8)
        var result: [UInt8] = []
        var index = 0
        while index < text.count {
            let byte = text[index]
            result.append(byte)
            index += 1
            guard byte == quote || byte == doubleQuote || byte == backtick || byte == UInt8(ascii: "$") else { continue }
            var matched = 0
            while matched < password.count, index + matched < text.count, text[index + matched] == password[matched] {
                matched += 1
            }
            // Text is replaced only up to the end of a character.
            while matched > 0, index + matched < text.count, text[index + matched] & 0xC0 == 0x80 { matched -= 1 }
            guard matched > 0 else { continue }
            let rest = text[(index + matched)...]
            let whole = matched == password.count && !(rest.first.map(isWordByte) ?? false)
            guard whole || matched >= 8 || rest.starts(with: excerptEnd) else { continue }
            result += Array(mask.utf8)
            index += matched
        }
        return result
    }

    /// The FNV-1a hash `query_replay.queryHash` holds.
    static func hash(of sql: String) -> String {
        let normalized = sql
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline })
            .joined(separator: " ")
            .lowercased()
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    // MARK: Finding passwords

    /// The passwords of the account statements in `sql`, read as the engine
    /// of the row's connection reads it; nil when that connection is gone.
    static func passwords(in sql: String, driver: String?) -> Passwords {
        let text = Array(sql.utf8)
        let escaped = read(text, driver: driver, backslashEscapes: true)
        // A backslash can escape the quote after it in MySQL, unless
        // NO_BACKSLASH_ESCAPES is on
        // (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html), and
        // in PostgreSQL in an `E'…'` string or with
        // standard_conforming_strings off
        // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE),
        // so both readings are made. They are the same for nearly every row.
        let plain = read(text, driver: driver, backslashEscapes: false)
        switch (escaped.isComplete, plain.isComplete) {
        case (true, false): return Passwords(ranges: escaped.passwords, endIsUncertain: true)
        case (false, true): return Passwords(ranges: plain.passwords, endIsUncertain: true)
        case (true, true):
            return Passwords(
                ranges: union(escaped.passwords, plain.passwords), endIsUncertain: escaped.passwords != plain.passwords
            )
        case (false, false):
            // A quote never closes, so where a password ends is unknown.
            guard let account = [escaped.firstAccountChange, plain.firstAccountChange].compactMap({ $0 }).min(),
                  let start = firstPassword(in: text, from: account), start < text.count
            else { return Passwords() }
            return Passwords(ranges: [start..<text.count], endIsUncertain: true)
        }
    }

    private static func union(_ first: [Range<Int>], _ second: [Range<Int>]) -> [Range<Int>] {
        var merged: [Range<Int>] = []
        for range in (first + second).sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// The offset after the first quote that follows PASSWORD or IDENTIFIED,
    /// wherever quotes seem to be open.
    private static func firstPassword(in text: [UInt8], from start: Int) -> Int? {
        var index = start
        var follows = false
        while index < text.count {
            if isWordByte(text[index]) {
                let end = wordEnd(in: text, from: index)
                let word = uppercased(text[index..<end])
                if word == "PASSWORD" || word == "IDENTIFIED" { follows = true }
                index = end
            } else {
                if follows, text[index] == quote || text[index] == doubleQuote { return index + 1 }
                index += 1
            }
        }
        return nil
    }

    private struct Reading {
        var passwords: [Range<Int>] = []
        /// Whether every quote and comment closed.
        var isComplete = true
        /// Where the first statement that changes an account names it.
        var firstAccountChange: Int?
    }

    private enum Token: Equatable {
        case word(String)
        /// What stands between the quotes of a string, or of a name in double
        /// quotes, which MySQL reads as a string.
        case quoted(Range<Int>)
        /// The body of a dollar-quoted string.
        case dollarQuoted(Range<Int>)
        case symbol(UInt8)
    }

    /// Reads `text` token by token, leaving out comments, names in brackets
    /// or backticks, and strings that no password word precedes.
    private static func read(_ text: [UInt8], driver: String?, backslashEscapes: Bool, depth: Int = 0) -> Reading {
        let isMySQL = driver == "mysql"
        let isSQLServer = driver == "sqlserver"
        let escapes = backslashEscapes && !["sqlserver", "sqlite", "libsql"].contains(driver)
        var reading = Reading()
        var tokens: [(token: Token, start: Int)] = []
        var index = 0

        func at(_ offset: Int) -> UInt8 { offset < text.count ? text[offset] : 0 }

        /// Moves past the text that `close` ends, and returns its range.
        func quotedBody(close: UInt8, escapes: Bool) -> Range<Int> {
            let start = index + 1
            index = start
            while index < text.count {
                if escapes, text[index] == backslash {
                    index += 2
                } else if text[index] != close {
                    index += 1
                } else if at(index + 1) == close {
                    index += 2
                } else {
                    index += 1
                    return start..<index - 1
                }
            }
            index = text.count
            reading.isComplete = false
            return start..<text.count
        }

        func endStatement() {
            let result = passwords(of: tokens)
            reading.passwords += result.ranges
            if reading.firstAccountChange == nil { reading.firstAccountChange = result.account }
            tokens = []
        }

        while index < text.count {
            let byte = text[index]
            let start = index
            switch byte {
            case quote:
                tokens.append((.quoted(quotedBody(close: quote, escapes: escapes)), start))
            case doubleQuote:
                tokens.append((.quoted(quotedBody(close: doubleQuote, escapes: escapes)), start))
            case backtick:
                _ = quotedBody(close: backtick, escapes: false)
                tokens.append((.symbol(byte), start))
            case UInt8(ascii: "[") where isSQLServer:
                _ = quotedBody(close: UInt8(ascii: "]"), escapes: false)
                tokens.append((.symbol(byte), start))
            // For a connection that is gone the engine is unknown, and MySQL's
            // comment is far more common than an operator or a table name
            // with `#` earlier on the line of a statement that sets a
            // password.
            case UInt8(ascii: "#") where isMySQL || driver == nil,
                 UInt8(ascii: "-") where at(index + 1) == byte && !(isMySQL && at(index + 2) > 0x20):
                while index < text.count, text[index] != 0x0A { index += 1 }
            case UInt8(ascii: "/") where at(index + 1) == UInt8(ascii: "*"):
                // PostgreSQL and SQL Server nest comments; MySQL does not
                // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-COMMENTS,
                // https://learn.microsoft.com/en-us/sql/t-sql/language-elements/slash-star-comment-transact-sql,
                // https://dev.mysql.com/doc/refman/8.4/en/comments.html).
                var open = 1
                index += 2
                while index < text.count, open > 0 {
                    if text[index] == UInt8(ascii: "*"), at(index + 1) == UInt8(ascii: "/") {
                        open -= 1
                        index += 2
                    } else if !isMySQL, text[index] == UInt8(ascii: "/"), at(index + 1) == UInt8(ascii: "*") {
                        open += 1
                        index += 2
                    } else {
                        index += 1
                    }
                }
                if open > 0 { reading.isComplete = false }
            case UInt8(ascii: "$") where !isMySQL && !isSQLServer:
                guard let body = dollarBody(in: text, from: index) else {
                    index += 1
                    continue
                }
                let runs = isCode(after: tokens, depth: depth)
                tokens.append((.dollarQuoted(body.range), index))
                if runs, depth < 3 {
                    let inner = read(Array(text[body.range]), driver: driver, backslashEscapes: backslashEscapes, depth: depth + 1)
                    if inner.isComplete {
                        reading.passwords += inner.passwords.map {
                            body.range.lowerBound + $0.lowerBound..<body.range.lowerBound + $0.upperBound
                        }
                    }
                }
                index = body.end
            case UInt8(ascii: ";"):
                endStatement()
                index += 1
            case _ where isWordByte(byte):
                let end = wordEnd(in: text, from: index)
                tokens.append((.word(uppercased(text[index..<end])), index))
                index = end
            default:
                if byte > 0x20 { tokens.append((.symbol(byte), index)) }
                index += 1
            }
        }
        endStatement()
        reading.passwords = union(reading.passwords, [])
        return reading
    }

    /// Whether a dollar-quoted string that follows `tokens` is SQL that runs:
    /// the body of a DO block or of a created function, or in such a body the
    /// text of EXECUTE. Any other one is a value, like a string in quotes.
    private static func isCode(after tokens: [(token: Token, start: Int)], depth: Int) -> Bool {
        guard let last = tokens.last?.token else { return false }
        if depth > 0, last == .word("EXECUTE") { return true }
        switch tokens[0].token {
        case .word("DO"): return true
        case .word("CREATE"): return last == .word("AS")
        default: return false
        }
    }

    private static func dollarBody(in text: [UInt8], from start: Int) -> (range: Range<Int>, end: Int)? {
        guard let tagEnd = text[(start + 1)...].firstIndex(of: UInt8(ascii: "$")),
              text[(start + 1)..<tagEnd].allSatisfy({ isWordByte($0) && $0 != UInt8(ascii: "$") }),
              tagEnd == start + 1 || !(0x30...0x39).contains(text[start + 1])
        else { return nil }
        let tag = text[start...tagEnd]
        var index = tagEnd + 1
        while index + tag.count <= text.count {
            if text[index] == UInt8(ascii: "$"), text[index..<index + tag.count].elementsEqual(tag) {
                return (tagEnd + 1..<index, index + tag.count)
            }
            index += 1
        }
        return nil
    }

    /// The passwords of one statement, and where it first names an account to
    /// create or change. There are none before that point.
    private static func passwords(of tokens: [(token: Token, start: Int)]) -> (ranges: [Range<Int>], account: Int?) {
        var ranges: [Range<Int>] = []
        var account: Int?
        var identified = false
        var awaitsEquals = false
        var index = 0

        func word(_ position: Int) -> String? {
            guard tokens.indices.contains(position), case .word(let word) = tokens[position].token else { return nil }
            return word
        }
        func isSymbol(_ position: Int, _ symbols: StaticString) -> Bool {
            guard tokens.indices.contains(position), case .symbol(let byte) = tokens[position].token else { return false }
            return symbols.description.utf8.contains(byte)
        }
        /// Takes the literals that start at `position`, behind a prefix such
        /// as `N`, `U&` or `_utf8mb4`.
        func take(at position: Int) {
            var position = position
            // SQL Server's `PASSWORD = 0x… HASHED`.
            if let hash = word(position), hash.hasPrefix("0X") {
                ranges.append(tokens[position].start..<tokens[position].start + hash.utf8.count)
                index = position + 1
                return
            }
            if let prefix = word(position), ["N", "E", "U", "X", "B"].contains(prefix) || prefix.hasPrefix("_") {
                position += prefix == "U" && isSymbol(position + 1, "&") ? 2 : 1
            }
            while tokens.indices.contains(position) {
                switch tokens[position].token {
                case .quoted(let range), .dollarQuoted(let range):
                    if !range.isEmpty { ranges.append(range) }
                    position += 1
                    index = position
                default:
                    return
                }
            }
        }

        while index < tokens.count {
            let position = index
            index += 1
            if awaitsEquals, isSymbol(position, "=") {
                awaitsEquals = false
                take(at: position + 1)
                continue
            }
            guard let current = word(position) else { continue }
            if account == nil {
                let previous = word(position - 1)
                let beforePrevious = word(position - 2)
                let opensAccount = Self.accountKinds.contains(current)
                    && Self.opensAccount(after: previous, before: beforePrevious)
                let grants = position == 0 && current == "GRANT"
                let setsPassword = position == 1 && current == "PASSWORD" && previous == "SET"
                guard opensAccount || grants || setsPassword else { continue }
                account = tokens[position].start
                guard setsPassword else { continue }
                if word(position + 1) == "FOR" {
                    awaitsEquals = true
                    continue
                }
            }
            switch current {
            case "PASSWORD", "OLD_PASSWORD":
                take(at: isSymbol(position + 1, "=(") ? position + 2 : position + 1)
            case "IDENTIFIED":
                identified = true
                take(at: position + 1)
            case "BY", "AS", "USING":
                if identified { take(at: position + 1) }
            case "REPLACE":
                take(at: position + 1)
            default:
                break
            }
        }
        return (ranges, account)
    }

    private static let accountKinds: Set<String> = ["USER", "ROLE", "LOGIN", "GROUP"]

    /// Whether the two words before `USER`, `ROLE`, `LOGIN` or `GROUP` make
    /// the statement one that creates or changes an account. Written as a
    /// switch because Swift 6.1 cannot type-check the same rule as a single
    /// Boolean expression in reasonable time.
    private static func opensAccount(after previous: String?, before beforePrevious: String?) -> Bool {
        switch previous {
        case "CREATE", "ALTER":
            return true
        case "REPLACE":
            // `REPLACE user SET password = 'x'` writes a row of a table
            // called user, so REPLACE counts only after CREATE OR.
            return beforePrevious == "OR"
        case "APPLICATION":
            return beforePrevious == "CREATE" || beforePrevious == "ALTER"
        default:
            return false
        }
    }

    // MARK: Bytes

    private static let quote = UInt8(ascii: "'")
    private static let doubleQuote = UInt8(ascii: "\"")
    private static let backtick = UInt8(ascii: "`")
    private static let backslash = UInt8(ascii: "\\")

    private static func isWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x80...0xFF: true
        default: false
        }
    }

    private static func wordEnd(in text: [UInt8], from start: Int) -> Int {
        var end = start
        while end < text.count, isWordByte(text[end]) || text[end] == UInt8(ascii: "$") { end += 1 }
        return end
    }

    /// ASCII letters only, so the result does not depend on a Unicode version.
    private static func uppercased(_ word: ArraySlice<UInt8>) -> String {
        String(decoding: word.map { (0x61...0x7A).contains($0) ? $0 - 0x20 : $0 }, as: UTF8.self)
    }
}
