import BerryDriverKit
import Foundation

/// Masks the passwords SQL text sets, for every place that keeps or shows a
/// statement: query history, a saved replay, a write prompt and the user
/// designer's preview. The server still gets the statement as written.
///
/// A password is the literal that directly follows one of the words that
/// introduce one: `PASSWORD`, with or without `=` or `(`, `IDENTIFIED [WITH
/// plugin] BY` and its `AS` and `USING` forms, MySQL's `REPLACE 'current'`
/// and `SET PASSWORD FOR user =`. After `PASSWORD =` it is also the first
/// argument of a function, as in `password = crypt('…', gen_salt('bf'))`.
/// `SECRET` introduces one in a credential, and so does a parameter such as
/// `@rmtpassword`. A connection string holds one behind `password=` or `Pwd=`
/// or in its address. Comments are read like SQL. Every other literal stays as
/// it is, since history is searched, analysed and run again.
///
/// Only the characters between the quotes are replaced, so the statement
/// keeps its form.
public enum SQLSecretRedactor {
    /// Stands in for a password. `QueryService` refuses a statement that
    /// still holds it where a password belongs.
    public static let mask = "••••••"

    public static func redact(_ text: String, driver: DriverID?) -> String {
        replacing(secrets(in: text, driver: driver).ranges, in: text, over: text.startIndex..<text.endIndex)
    }

    /// `message`, an error the server gave for `statements`, without their
    /// passwords. A server quotes the piece of the statement it stopped at,
    /// and that piece can hold a password without the word before it, as in
    /// MySQL's `near ''secret'' at line 1`, so the passwords are looked up
    /// in the statements and not recognised in the message.
    public static func redact(message: String, of statements: [String], driver: DriverID?) -> String {
        var message = message
        for statement in statements {
            let found = secrets(in: statement, driver: driver)
            for range in found.ranges {
                let written = String(statement.unicodeScalars[range])
                message = masking(written, in: message)
                let value = written.replacingOccurrences(of: "''", with: "'")
                if value != written { message = masking(value, in: message) }
            }
            if found.endIsUncertain { message = cuttingExcerpt(in: message) }
        }
        return message
    }

    /// Whether `range` of `text` can show a password, or a part of one.
    package static func showsPassword(in range: NSRange, of text: String, driver: DriverID?) -> Bool {
        let found = secrets(in: text, driver: driver)
        guard !found.endIsUncertain, let range = Range(range, in: text) else { return true }
        return found.ranges.contains { $0.overlaps(range) }
    }

    /// Whether `sql` sets a password to the mask, as a statement copied from
    /// history does.
    static func setsMask(_ sql: String, driver: DriverID?) -> Bool {
        guard sql.utf8.contains(mask.utf8.first!) else { return false }
        return secrets(in: sql, driver: driver).ranges.contains { sql.unicodeScalars[$0].elementsEqual(mask.unicodeScalars) }
    }

    /// The text from the first of `tokens` to the last, its passwords masked.
    static func redact(_ source: String, tokens: [SQLStatementClassifier.Token]) -> String {
        guard let first = tokens.first, let last = tokens.last else { return source }
        let whole = first.range.lowerBound..<last.range.upperBound
        var found = secrets(in: source, tokens: tokens).ranges
        if mentionsPassword(String(source.unicodeScalars[whole])) {
            found = UnlexedSecretScanner.union(found, commented(between: tokens.map(\.range), in: source, over: whole))
        }
        return replacing(found, in: source, over: whole)
    }

    // MARK: Finding passwords

    private struct Secrets {
        /// Between the quotes of each password, in order, none empty.
        var ranges: [Range<String.Index>] = []
        /// True when the server may have ended a password somewhere else
        /// than the range does, so that its excerpt can start inside it.
        var endIsUncertain = false

        mutating func append(_ other: Secrets) {
            ranges += other.ranges
            endIsUncertain = endIsUncertain || other.endIsUncertain
        }
    }

    private static func secrets(in text: String, driver: DriverID?) -> Secrets {
        guard mentionsPassword(text) else { return Secrets() }
        let (readings, areProven) = SQLLexer.readings(text, driver: driver)
        var steps = 0
        if !areProven || readings.contains(where: { SQLStatementClassifier.isAmbiguous($0, driver: driver, steps: &steps) }) {
            let found = UnlexedSecretScanner.secrets(in: Array(text.utf8))
            return Secrets(ranges: found.ranges.map { indices($0, in: text) }, endIsUncertain: found.endIsUncertain)
        }
        var found = Secrets()
        for statement in readings.flatMap(\.statements) {
            found.append(secrets(in: text, tokens: statement.tokens.compactMap { token in
                // The opener of an executable comment stands between the
                // word that introduces a password and the password.
                if case .executableComment = token.kind { return nil }
                return SQLStatementClassifier.Token(token, in: text)
            }))
        }
        for reading in readings {
            let tokens = reading.statements.flatMap(\.tokens).map(\.range)
            found.ranges += commented(between: tokens, in: text, over: text.startIndex..<text.endIndex)
        }
        found.ranges = UnlexedSecretScanner.union(found.ranges, [])
        if readings.count > 1 {
            // Two readings can see one password, or end it differently.
            found.endIsUncertain = !found.ranges.isEmpty
        }
        return found
    }

    /// A cheap test made before any lexing, since every recorded statement
    /// passes through here and few of them set a password.
    private static func mentionsPassword(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            for (index, byte) in bytes.enumerated() {
                let first = byte | 0x20
                guard first == 0x70 || first == 0x69 || first == 0x73 || first == 0x3A else { continue }
                for word in hints where word.utf8Start[0] == first && index + word.utf8CodeUnitCount <= bytes.count {
                    var offset = 1
                    while offset < word.utf8CodeUnitCount, bytes[index + offset] | 0x20 == word.utf8Start[offset] { offset += 1 }
                    if offset == word.utf8CodeUnitCount { return true }
                }
            }
            return false
        }
    }

    private static let hints: [StaticString] = ["password", "passwd", "pwd", "identified", "secret", "://"]

    /// The passwords in comments, which are the text between the tokens.
    private static func commented(
        between tokens: [Range<String.Index>], in source: String, over whole: Range<String.Index>
    ) -> [Range<String.Index>] {
        let starts = [whole.lowerBound] + tokens.map(\.upperBound), ends = tokens.map(\.lowerBound) + [whole.upperBound]
        var found: [Range<String.Index>] = []
        for (start, end) in zip(starts, ends) where start < end && source.utf8.distance(from: start, to: end) > 3 {
            guard mentionsPassword(String(source.unicodeScalars[start..<end])) else { continue }
            found += secrets(in: start..<end, source: source).ranges
        }
        return found
    }

    private static func secrets(in source: String, tokens: [SQLStatementClassifier.Token]) -> Secrets {
        var found = Secrets()
        var words = SecretWords()
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            if case .dollarBody(let tag) = token.kind {
                // The body of a DO block or a function is SQL of its own.
                found.append(secrets(in: body(of: token, tag: tag, in: source), source: source))
                continue
            }
            if token.kind == .string {
                if let text = quoted(token, in: source) {
                    found.append(secrets(in: text, source: source, isSQL: words.runsText))
                }
                continue
            }
            let expected: SecretWords.Expected
            if let word = token.word {
                // With no engine named, the `@` of a parameter stands alone.
                let isParameter = index > 1 && tokens[index - 2].kind == .punctuation("@")
                expected = words.read(isParameter ? "@" + word : word)
            } else if token.kind == .punctuation("=") {
                expected = words.readEquals()
            } else {
                continue
            }
            guard expected != .nothing else { continue }
            var next = index
            if expected == .literalOrOperator, next < tokens.count,
               tokens[next].kind == .punctuation("=") || tokens[next].kind == .punctuation("(") {
                let assigns = tokens[next].kind == .punctuation("=")
                next += 1
                while assigns, next + 1 < tokens.count, tokens[next].word != nil, tokens[next + 1].kind == .punctuation("(") {
                    next += 2
                }
            }
            // MySQL and PostgreSQL join literals that follow each other into
            // one value
            // (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
            // https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-CONSTANTS).
            while let (range, after) = literal(tokens, at: next, source: source, acceptsQuotedName: words.changesAccount) {
                if !range.isEmpty { found.ranges.append(range) }
                next = after
                index = after
            }
        }
        return found
    }

    /// The literal at `index`, behind a prefix such as `N`, `U&` or
    /// `_utf8mb4`, and the index after it.
    private static func literal(
        _ tokens: [SQLStatementClassifier.Token], at index: Int, source: String, acceptsQuotedName: Bool
    ) -> (Range<String.Index>, Int)? {
        var index = index
        if index + 1 < tokens.count, let prefix = tokens[index].word, SecretWords.isLiteralPrefix(prefix) {
            index += 1
            if prefix == "U", tokens[index].kind == .punctuation("&") { index += 1 }
        }
        guard index < tokens.count else { return nil }
        let token = tokens[index]
        let scalars = source.unicodeScalars
        switch token.kind {
        case .string:
            break
        case .quotedIdentifier where acceptsQuotedName && scalars[token.range.lowerBound] == "\"":
            break
        case .dollarBody(let tag):
            return (body(of: token, tag: tag, in: source), index + 1)
        case .number:
            // `0x…` lexes as a number and the word that touches it.
            guard index + 1 < tokens.count, tokens[index].text(in: source) == "0",
                  tokens[index + 1].range.lowerBound == token.range.upperBound,
                  tokens[index + 1].word?.hasPrefix("X") == true
            else { return nil }
            return (token.range.lowerBound..<tokens[index + 1].range.upperBound, index + 2)
        default:
            return nil
        }
        return quoted(token, in: source).map { ($0, index + 1) }
    }

    /// What stands between the quotes of `token`. One that never closes runs
    /// to the end of the token: a write prompt masks each statement before it
    /// knows whether the text is complete.
    private static func quoted(_ token: SQLStatementClassifier.Token, in source: String) -> Range<String.Index>? {
        let scalars = source.unicodeScalars
        // An `E'…'` token starts with its prefix.
        guard let open = scalars[token.range].firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
        let start = scalars.index(after: open)
        let last = scalars.index(before: token.range.upperBound)
        return start..<(last >= start && scalars[last] == scalars[open] ? last : token.range.upperBound)
    }

    /// What stands between the tags of a dollar-quoted string, or after the
    /// first tag when the string never closes.
    private static func body(of token: SQLStatementClassifier.Token, tag: String, in source: String) -> Range<String.Index> {
        let scalars = source.unicodeScalars
        let delimiter = "$\(tag)$".unicodeScalars
        let start = scalars.index(token.range.lowerBound, offsetBy: delimiter.count)
        guard let end = scalars.index(token.range.upperBound, offsetBy: -delimiter.count, limitedBy: start),
              scalars[end..<token.range.upperBound].elementsEqual(delimiter)
        else { return start..<token.range.upperBound }
        return start..<end
    }

    private static func secrets(in body: Range<String.Index>, source: String, isSQL: Bool = true) -> Secrets {
        let start = source.utf8.distance(from: source.startIndex, to: body.lowerBound)
        let found = UnlexedSecretScanner.secrets(in: Array(source.utf8[body]), isSQL: isSQL)
        return Secrets(
            ranges: found.ranges.map { indices(start + $0.lowerBound..<start + $0.upperBound, in: source) },
            endIsUncertain: found.endIsUncertain
        )
    }

    // MARK: Replacing

    private static func indices(_ range: Range<Int>, in text: String) -> Range<String.Index> {
        let utf8 = text.utf8
        return utf8.index(utf8.startIndex, offsetBy: range.lowerBound)..<utf8.index(utf8.startIndex, offsetBy: range.upperBound)
    }

    private static func replacing(
        _ ranges: [Range<String.Index>], in text: String, over whole: Range<String.Index>
    ) -> String {
        let scalars = text.unicodeScalars
        var result = String.UnicodeScalarView()
        var cursor = whole.lowerBound
        for range in ranges {
            result.append(contentsOf: scalars[cursor..<range.lowerBound])
            result.append(contentsOf: mask.unicodeScalars)
            cursor = range.upperBound
        }
        result.append(contentsOf: scalars[cursor..<whole.upperBound])
        return String(result)
    }

    /// Masks `secret` where `message` quotes it. An unquoted match is left
    /// alone: a password such as `user` is also a word of the message. A
    /// server cuts a long excerpt short, so the start of a password counts
    /// too when it is long, or when the excerpt ends with it, as MySQL's
    /// does before `' at line`.
    private static func masking(_ secret: String, in message: String) -> String {
        let secret = Array(secret.unicodeScalars)
        let text = Array(message.unicodeScalars)
        guard !secret.isEmpty, secret != Array(mask.unicodeScalars) else { return message }
        let excerptEnd = Array("' at line ".unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < text.count {
            result.append(text[index])
            index += 1
            // `$` closes the tag of a dollar-quoted string.
            guard ["'", "\"", "`", "$"].contains(text[index - 1]) else { continue }
            var matched = 0
            while matched < secret.count, index + matched < text.count, text[index + matched] == secret[matched] { matched += 1 }
            let rest = text[(index + matched)...]
            let whole = matched == secret.count && !(rest.first.map(continuesWord) ?? false)
            guard matched > 0, whole || matched >= 8 || rest.starts(with: excerptEnd) else { continue }
            result.append(contentsOf: mask.unicodeScalars)
            index += matched
        }
        return String(result)
    }

    private static func continuesWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
    }

    /// Drops what follows `near` in `message`. Used when the server may end
    /// a password elsewhere, so the excerpt can start anywhere inside it.
    private static func cuttingExcerpt(in message: String) -> String {
        guard let near = message.range(of: " near ", options: .caseInsensitive) else { return message }
        return message[..<near.upperBound] + "'\(mask)'"
    }
}

/// The words that introduce a password, read one at a time.
private struct SecretWords {
    enum Expected {
        case nothing
        /// The next token is the password when it is a literal.
        case literal
        /// The same, after one `=` or `(` when there is one.
        case literalOrOperator
    }

    /// Set once the statement creates or alters an account, where a password
    /// in double quotes is a password and not a column name.
    private(set) var changesAccount = false
    /// Set once the statement runs SQL held in a string, as `EXEC('…')`,
    /// `EXEC sp_executesql N'…'` and `PREPARE name FROM '…'` do.
    private(set) var runsText = false
    /// Set once the statement creates or alters a credential of SQL Server.
    private var changesCredential = false
    private var identified = false
    private var awaitsEquals = false
    private var previous = ""
    private var beforePrevious = ""

    mutating func read(_ word: String) -> Expected {
        defer {
            beforePrevious = previous
            previous = word
        }
        switch word {
        case "PASSWORD":
            if previous == "SET" { changesAccount = true }
            return .literalOrOperator
        // SQL Server's ALTER LOGIN, and the replication statements of MySQL
        // and MariaDB
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-login-transact-sql,
        // https://dev.mysql.com/doc/refman/8.4/en/change-replication-source-to.html).
        case "OLD_PASSWORD", "SOURCE_PASSWORD", "MASTER_PASSWORD":
            return .literalOrOperator
        // https://learn.microsoft.com/en-us/sql/t-sql/statements/create-credential-transact-sql
        case "CREDENTIAL":
            if ["CREATE", "ALTER", "SCOPED"].contains(previous) { changesCredential = true }
            return .nothing
        case "SECRET":
            return changesCredential ? .literalOrOperator : .nothing
        case "IDENTIFIED":
            return .literal
        case "BY", "WITH", "VIA":
            if previous == "IDENTIFIED" {
                identified = true
                changesAccount = true
            }
            return identified && word == "BY" ? .literal : .nothing
        case "AS", "USING":
            return identified ? .literal : .nothing
        case "REPLACE":
            // `REPLACE 'current'` names the password being replaced
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html).
            return changesAccount ? .literal : .nothing
        case "FOR":
            // `SET PASSWORD FOR user = 'new'`
            // (https://dev.mysql.com/doc/refman/8.4/en/set-password.html).
            if previous == "PASSWORD", beforePrevious == "SET" { awaitsEquals = true }
            return .nothing
        case "EXEC", "EXECUTE", "PREPARE":
            runsText = true
            return .nothing
        case "USER", "ROLE", "LOGIN", "GROUP":
            if ["CREATE", "ALTER", "REPLACE", "APPLICATION"].contains(previous) { changesAccount = true }
            return .nothing
        default:
            // A parameter of a procedure.
            return word.hasPrefix("@") && Self.namesPassword(word) ? .literalOrOperator : .nothing
        }
    }

    /// `rmtpassword`, `sslpassword`, `passwd` or `Pwd`.
    static func namesPassword(_ word: String) -> Bool {
        word.hasSuffix("PASSWORD") || word.hasSuffix("PASSWD") || word.hasSuffix("PWD")
    }

    mutating func readEquals() -> Expected {
        guard awaitsEquals else { return .nothing }
        awaitsEquals = false
        return .literal
    }

    /// National, escape, Unicode, hexadecimal and bit prefixes, and MySQL's
    /// character set introducers.
    static func isLiteralPrefix(_ word: String) -> Bool {
        ["N", "E", "U", "X", "B"].contains(word) || word.hasPrefix("_")
    }
}

/// Finds passwords in text the lexer cannot read one way: a backslash before
/// a quote, which ends the literal or not by a server setting, a quote that
/// never closes, or a MySQL comment that a server may end elsewhere. It
/// looks for the words that introduce a password everywhere, inside quotes
/// and comments too, since what looks quoted may not be.
private struct UnlexedSecretScanner {
    private let text: [UInt8]
    /// Whether a backslash escapes the character after it.
    private let backslashEscapes: Bool
    /// False for a value, in which only a connection string is looked for.
    private let isSQL: Bool
    private var position = 0

    /// UTF-8 offsets between the quotes of each password.
    static func secrets(in text: [UInt8], isSQL: Bool = true) -> (ranges: [Range<Int>], endIsUncertain: Bool) {
        let escaped = UnlexedSecretScanner(text: text, backslashEscapes: true, isSQL: isSQL)
        let plain = UnlexedSecretScanner(text: text, backslashEscapes: false, isSQL: isSQL)
        switch (escaped.closesEveryQuote(), plain.closesEveryQuote()) {
        // One reading closes every quote, but a server that reads the other
        // way refuses the text at a point inside the password.
        case (true, false), (false, true):
            let ranges = (escaped.closesEveryQuote() ? escaped : plain).scan()
            return (ranges, !ranges.isEmpty)
        // Both readings are possible, so what either calls a password is one.
        case (true, true):
            let (first, second) = (escaped.scan(), plain.scan())
            return (union(first, second), first != second)
        case (false, false):
            // No reading says where a password ends.
            let starts = (escaped.scan() + plain.scan()).map(\.lowerBound)
            guard let first = starts.min(), first < text.count else { return ([], false) }
            return ([first..<text.count], true)
        }
    }

    private init(text: [UInt8], backslashEscapes: Bool, isSQL: Bool) {
        self.text = text
        self.backslashEscapes = backslashEscapes
        self.isSQL = isSQL
    }

    static func union<Bound>(_ first: [Range<Bound>], _ second: [Range<Bound>]) -> [Range<Bound>] {
        var merged: [Range<Bound>] = []
        for range in (first + second).sorted(by: { ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound) }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private func closesEveryQuote() -> Bool {
        var index = 0
        while index < text.count {
            guard Self.isQuote(text[index]) || text[index] == UInt8(ascii: "`") else {
                index += 1
                continue
            }
            guard let close = closingQuote(from: index) else { return false }
            index = close + 1
        }
        return true
    }

    /// The offset of the quote that closes the one at `open`.
    private func closingQuote(from open: Int) -> Int? {
        let quote = text[open]
        let escapes = backslashEscapes && quote != UInt8(ascii: "`")
        var index = open + 1
        while index < text.count {
            if escapes, text[index] == UInt8(ascii: "\\") {
                index += 2
            } else if text[index] != quote {
                index += 1
            } else if index + 1 < text.count, text[index + 1] == quote {
                index += 2
            } else {
                return index
            }
        }
        return nil
    }

    private func scan() -> [Range<Int>] {
        var scanner = self
        return scanner.collect()
    }

    private mutating func collect() -> [Range<Int>] {
        var found: [Range<Int>] = []
        var words = SecretWords()
        // Where the latest quote stands, which opens a string or closes one,
        // or the end of the latest dollar tag.
        var quote: Int?
        while position < text.count {
            let expected: SecretWords.Expected
            if text[position] == UInt8(ascii: "=") {
                position += 1
                expected = words.readEquals()
            } else if Self.isWordByte(text[position]) || text[position] == UInt8(ascii: "@") {
                var start = position
                let word = readWord()
                if isSQL, word.hasPrefix("$"), let tag = text[start + 1..<position].lastIndex(of: UInt8(ascii: "$")) {
                    quote = tag
                    start = tag + 1
                }
                if let secret = connectionPassword(word, at: start, after: quote) ?? addressPassword(after: quote) {
                    found.append(secret)
                    position = secret.upperBound
                    continue
                }
                expected = isSQL ? words.read(word) : .nothing
            } else {
                if isSQL, Self.isQuote(text[position]) { quote = position }
                position += 1
                continue
            }
            guard expected != .nothing else { continue }
            var next = afterBlanks(position)
            if expected == .literalOrOperator, next < text.count, [UInt8(ascii: "="), UInt8(ascii: "(")].contains(text[next]) {
                let assigns = text[next] == UInt8(ascii: "=")
                next = afterBlanks(next + 1)
                while assigns, let argument = firstArgument(at: next) { next = argument }
            }
            while let (range, after) = literal(at: next) {
                if !range.isEmpty { found.append(range) }
                position = after
                if Self.isQuote(text[after - 1]) { quote = after - 1 }
                next = afterBlanks(after)
                // The end of the executable comment that held the literal.
                // A server that skips the comment reads the one behind it.
                if text[next...].starts(with: Self.commentEnd) { next = afterBlanks(next + Self.commentEnd.count) }
                // A quote that touches the literal is not another literal:
                // it ends the string that holds this one.
                guard next > after else { break }
            }
        }
        return found
    }

    /// The value of `word` in a connection string, as in `host=db password=…`
    /// or `Server=db;Pwd=…`. It can hold blanks and separators, so it goes on
    /// to the end of the string, which begins behind `quote` or with the text.
    private func connectionPassword(_ word: String, at start: Int, after quote: Int?) -> Range<Int>? {
        func afterEquals(_ index: Int) -> Int? {
            let index = skip(Self.blanks, from: index)
            return index < text.count && text[index] == UInt8(ascii: "=") ? skip(Self.blanks, from: index + 1) : nil
        }
        guard SecretWords.namesPassword(word), !word.hasPrefix("@"), let value = afterEquals(position) else { return nil }
        let first = skip(Self.blanks, from: quote.map { $0 + 1 } ?? 0)
        let name = text[first...].firstIndex { !Self.isWordByte($0) } ?? text.count
        let isPair = name > first && afterEquals(name) != nil
        guard isPair || text[first..<start].last(where: { !Self.blanks.contains($0) }) == UInt8(ascii: ";") else { return nil }
        let close = end(after: quote)
        return value < close ? value..<close : nil
    }

    /// The password of an address such as `postgresql://ann:…@db/shop`, whose
    /// first word has been read.
    private func addressPassword(after quote: Int?) -> Range<Int>? {
        guard text[position...].starts(with: "://".utf8) else { return nil }
        let start = position + 3
        let address = text[start..<max(start, end(after: quote))].prefix { !Self.blanks.contains($0) && !"/?#".utf8.contains($0) }
        guard let colon = address.firstIndex(of: UInt8(ascii: ":")), let at = address.lastIndex(of: UInt8(ascii: "@")), colon < at
        else { return nil }
        return colon + 1 < at ? colon + 1..<at : nil
    }

    /// Where the string behind `quote` ends, or the text.
    private func end(after quote: Int?) -> Int {
        guard let quote, Self.isQuote(text[quote]) else { return text.count }
        return closingQuote(from: quote) ?? text.count
    }

    private func skip(_ bytes: Set<UInt8>, from index: Int) -> Int { text[index...].firstIndex { !bytes.contains($0) } ?? text.count }

    /// The word at the position, with the `@` of a parameter.
    private mutating func readWord() -> String {
        let start = position
        if position < text.count, text[position] == UInt8(ascii: "@") { position += 1 }
        while position < text.count, Self.isWordByte(text[position]) { position += 1 }
        return String(decoding: text[start..<position], as: UTF8.self).uppercased()
    }

    /// Where the first argument of the function call at `start` begins, nil
    /// when there is no call there.
    private func firstArgument(at start: Int) -> Int? {
        guard start < text.count, Self.isWordByte(text[start]) else { return nil }
        let open = afterBlanks(text[start...].firstIndex { !Self.isWordByte($0) } ?? text.count)
        return open < text.count && text[open] == UInt8(ascii: "(") ? afterBlanks(open + 1) : nil
    }

    private static let commentEnd = Array("*/".utf8)

    /// The offset of the literal that the text of an executable comment of
    /// MySQL or MariaDB begins with, nil when the comment at `start` is not
    /// one or begins with anything else.
    private func literalOpening(commentAt start: Int) -> Int? {
        let bang = start + 2 < text.count && text[start + 2] == UInt8(ascii: "M") ? start + 3 : start + 2
        guard bang < text.count, text[bang] == UInt8(ascii: "!") else { return nil }
        let opening = skip(Self.blanks, from: skip(Self.digits, from: bang + 1))
        var scanner = self
        scanner.position = opening
        let word = scanner.readWord()
        if word.hasPrefix("0X") { return opening }
        guard word.isEmpty || SecretWords.isLiteralPrefix(word) else { return nil }
        let quote = skip(Self.blanks, from: scanner.position)
        guard quote < text.count, Self.isQuote(text[quote]) || text[quote] == UInt8(ascii: "\\") else { return nil }
        return opening
    }

    private static let digits = Set("0123456789".utf8)
    private static let blanks: Set<UInt8> = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20]

    /// The first offset from `start` on that is neither a blank nor inside a
    /// comment, or where the literal starts that an executable comment
    /// begins with.
    private func afterBlanks(_ start: Int) -> Int {
        var index = start
        while index < text.count {
            let following = index + 1 < text.count ? text[index + 1] : 0
            switch text[index] {
            case 0x09...0x0D, 0x20:
                index += 1
            case UInt8(ascii: "-") where following == UInt8(ascii: "-"), UInt8(ascii: "#"):
                while index < text.count, text[index] != 0x0A { index += 1 }
            case UInt8(ascii: "/") where following == UInt8(ascii: "*"):
                if let literal = literalOpening(commentAt: index) { return literal }
                index += 2
                while index < text.count, !text[index...].starts(with: [UInt8(ascii: "*"), UInt8(ascii: "/")]) { index += 1 }
                index = min(index + 2, text.count)
            default:
                return index
            }
        }
        return index
    }

    /// The literal at `start`: what stands between its quotes, and the
    /// offset after it. One that never closes runs to the end of the text.
    private func literal(at start: Int) -> (Range<Int>, Int)? {
        var index = start
        var scanner = self
        scanner.position = start
        if index < text.count, Self.isWordByte(text[index]) {
            let word = scanner.readWord()
            if word.hasPrefix("0X") { return (start..<scanner.position, scanner.position) }
            if word.hasPrefix("$") { return dollarLiteral(at: start) }
            guard SecretWords.isLiteralPrefix(word) else { return nil }
            index = scanner.position
            if word == "U", index < text.count, text[index] == UInt8(ascii: "&") { index += 1 }
            index = afterBlanks(index)
        }
        if let nested = nestedLiteral(at: index) { return nested }
        guard index < text.count, Self.isQuote(text[index]) else { return nil }
        guard let close = closingQuote(from: index) else { return (index + 1..<text.count, text.count) }
        return (index + 1..<close, close + 1)
    }

    /// A literal inside a string that holds SQL, as in `EXECUTE 'CREATE ROLE
    /// a PASSWORD ''…'''`: its quotes are doubled or escaped, and a quote in
    /// its value is doubled or escaped once more. An empty literal also opens
    /// with two quotes, but a blank, a separator or the end follows it.
    private func nestedLiteral(at start: Int) -> (Range<Int>, Int)? {
        guard start + 1 < text.count, Self.isQuote(text[start + 1]) else { return nil }
        let quote = text[start + 1]
        if text[start] == UInt8(ascii: "\\") {
            var index = start + 2
            while index + 1 < text.count {
                if text[index] != UInt8(ascii: "\\") {
                    index += 1
                } else if text[index + 1] == quote {
                    return (start + 2..<index, index + 2)
                } else {
                    // `\\\'` is an escaped quote of the value.
                    index += 2
                    if index + 1 < text.count, text[index] == UInt8(ascii: "\\"), text[index + 1] == quote { index += 2 }
                }
            }
            return (start + 2..<text.count, text.count)
        }
        guard text[start] == quote else { return nil }
        let opening = quotes(at: start)
        let following = start + opening < text.count ? text[start + opening] : UInt8(ascii: " ")
        guard opening % 4 == 2, following > 0x20, ![UInt8(ascii: ";"), UInt8(ascii: ","), UInt8(ascii: ")")].contains(following)
        else { return nil }
        var index = start + opening
        while index < text.count {
            let run = text[index] == quote ? quotes(at: index) : 0
            // Four stand for a quote of the value.
            let value = run / 4 * 4
            if run > value { return (start + 2..<index + value, index + value + min(run - value, 2)) }
            index += max(run, 1)
        }
        return (start + 2..<text.count, text.count)
    }

    /// How many times the quote at `start` stands there in a row.
    private func quotes(at start: Int) -> Int {
        text[start...].prefix { $0 == text[start] }.count
    }

    private func dollarLiteral(at start: Int) -> (Range<Int>, Int)? {
        guard let tagEnd = text[(start + 1)...].firstIndex(of: UInt8(ascii: "$")),
              text[(start + 1)..<tagEnd].allSatisfy(Self.isWordByte)
        else { return nil }
        let tag = text[start...tagEnd]
        var index = tagEnd + 1
        while index + tag.count <= text.count {
            if text[index] == UInt8(ascii: "$"), text[index..<index + tag.count].elementsEqual(tag) {
                return (tagEnd + 1..<index, index + tag.count)
            }
            index += 1
        }
        return (tagEnd + 1..<text.count, text.count)
    }

    private static func isQuote(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"")
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x24, 0x80...0xFF: true
        default: false
        }
    }
}
