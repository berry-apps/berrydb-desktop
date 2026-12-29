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
/// or in its address, and one of a SPIDER table behind `password "`. OPENROWSET
/// takes one as its fourth literal. A literal joined to one of these with `||`,
/// `+` or CONCAT is a part of the password. Comments are read like SQL. Every
/// other literal stays as it is, since history is searched, analysed and run
/// again.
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

    /// Whether `redact` would change `text`, without a copy of it: an editor
    /// asks after each pause in typing.
    package static func holdsPassword(_ text: String, driver: DriverID?) -> Bool {
        secrets(in: text, driver: driver).ranges.contains { !isMask(text.unicodeScalars[$0]) }
    }

    /// The comment of a column or another text that is no statement, read like
    /// what stands inside a literal, and as plain words.
    ///
    /// A mask can change where the quotes around it seem to open, so the text
    /// is read again until it stays the same: what was masked once is stored,
    /// masked again and compared.
    public static func redact(prose text: String) -> String {
        var masked = text
        for _ in 0..<mostReadings {
            let whole = masked.startIndex..<masked.endIndex
            let connecting = mentionsPassword(masked) ? secretsOfProse(in: whole, source: masked) : []
            let ranges = UnlexedSecretScanner.union(connecting, ProsePasswords.ranges(in: masked))
            guard ranges.contains(where: { !isMask(masked.unicodeScalars[$0]) }) else { break }
            masked = replacing(ranges, in: masked, over: whole)
        }
        return masked
    }

    /// Two are enough for a text that a person would write.
    private static let mostReadings = 16

    /// What `body` holds read as SQL. There `"password": …` has a literal
    /// behind the word, from the quote that ends the name to the next one or to
    /// the end of the text. Its sign says that it is none, and what follows
    /// the sign is the password. What stands behind that is read by itself, a
    /// limited number of times, and then all of the literal is taken.
    private static func secretsOfProse(in body: Range<String.Index>, source: String) -> [Range<String.Index>] {
        let scalars = source.unicodeScalars
        var found: [Range<String.Index>] = [], unread = [body]
        for reading in 1...mostEntries {
            var rest: [Range<String.Index>] = []
            for part in unread {
                for range in secrets(in: part, source: source).ranges {
                    guard reading < mostEntries,
                          let sign = scalars[range].first(where: { !$0.properties.isWhitespace }), sign == ":" || sign == "=",
                          let quote = scalars.index(range.lowerBound, offsetBy: -1, limitedBy: part.lowerBound), quote > part.lowerBound,
                          "'\"".unicodeScalars.contains(scalars[quote]), continuesWord(scalars[scalars.index(before: quote)]),
                          let entry = ProsePasswords.entry(in: scalars[range].drop { $0.properties.isWhitespace })
                    else {
                        found.append(range)
                        continue
                    }
                    if let value = entry.value { found.append(value) }
                    if entry.end < range.upperBound { rest.append(entry.end..<range.upperBound) }
                }
            }
            if rest.isEmpty { break }
            unread = rest
        }
        return found
    }

    private static let mostEntries = 8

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
        return secrets(in: sql, driver: driver).ranges.contains { isMask(sql.unicodeScalars[$0]) }
    }

    private static func isMask(_ written: Substring.UnicodeScalarView) -> Bool { written.elementsEqual(mask.unicodeScalars) }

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
                guard first == 0x70 || first == 0x69 || first == 0x73 || first == 0x6F || first == 0x3A else { continue }
                for word in hints where word.utf8Start[0] == first && index + word.utf8CodeUnitCount <= bytes.count {
                    var offset = 1
                    while offset < word.utf8CodeUnitCount, bytes[index + offset] | 0x20 == word.utf8Start[offset] { offset += 1 }
                    if offset == word.utf8CodeUnitCount { return true }
                }
            }
            return false
        }
    }

    private static let hints: [StaticString] = ["password", "passwd", "pwd", "identified", "secret", "openrowset", "://"]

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
        let commas = concatenatingCommas(tokens)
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
                    if let next = joined(tokens, at: index, commas: commas),
                       literal(tokens, at: next, source: source, acceptsQuotedName: false) != nil,
                       UnlexedSecretScanner.endsInPassword(Array(source.utf8[text])) {
                        index = appendJoined(tokens, at: index, commas: commas, source: source, to: &found)
                    }
                }
                continue
            }
            let expected: SecretWords.Expected
            if let word = token.word ?? tableOption(token, in: source) {
                // With no engine named, the `@` of a parameter stands alone.
                let isParameter = index > 1 && tokens[index - 2].kind == .punctuation("@")
                expected = words.read(isParameter ? "@" + word : word)
            } else if token.kind == .punctuation("=") {
                expected = words.readEquals()
            } else {
                continue
            }
            guard expected != .nothing else { continue }
            if expected == .rowsetArguments {
                if let password = rowsetPassword(tokens, at: index, source: source), !password.isEmpty {
                    found.ranges.append(password)
                }
                continue
            }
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
                index = appendJoined(tokens, at: after, commas: commas, source: source, to: &found)
                if index > after { break }
            }
        }
        return found
    }

    /// Adds the literals joined to the one before `index`, and returns the
    /// index behind the last of them.
    private static func appendJoined(
        _ tokens: [SQLStatementClassifier.Token], at index: Int, commas: Set<Int>, source: String, to found: inout Secrets
    ) -> Int {
        var index = index
        while let start = joined(tokens, at: index, commas: commas),
              let (range, after) = literal(tokens, at: start, source: source, acceptsQuotedName: false) {
            if !range.isEmpty { found.ranges.append(range) }
            index = after
        }
        return index
    }

    /// Where the value goes on that is joined to the literal before `index`:
    /// behind an operator, a comma of CONCAT, or at once. PostgreSQL shows an
    /// expression with a cast at each literal and with parentheses around each
    /// operator, as in `(('a'::text || 'b'::text) || 'c'::text)`.
    private static func joined(_ tokens: [SQLStatementClassifier.Token], at index: Int, commas: Set<Int>) -> Int? {
        func isPunctuation(_ index: Int, _ scalar: Unicode.Scalar) -> Bool {
            index < tokens.count && tokens[index].kind == .punctuation(scalar)
        }
        var next = index
        for _ in 0..<SecretWords.mostParentheses {
            if isPunctuation(next, ")") {
                next += 1
            } else if isPunctuation(next, ":"), isPunctuation(next + 1, ":") {
                next += 2
                let limit = min(next + SecretWords.wordsOfAType, tokens.count)
                while next < limit, tokens[next].word != nil { next += 1 }
            } else {
                break
            }
        }
        let start: Int
        if isPunctuation(next, "+") || commas.contains(next) {
            start = next + 1
        } else if isPunctuation(next, "|"), isPunctuation(next + 1, "|") {
            start = next + 2
        } else {
            return next > index || next >= tokens.count ? nil : next
        }
        return (start..<min(start + SecretWords.mostParentheses, tokens.count)).first { !isPunctuation($0, "(") }
    }

    /// The commas between the arguments of CONCAT and CONCAT_WS.
    private static func concatenatingCommas(_ tokens: [SQLStatementClassifier.Token]) -> Set<Int> {
        var commas: Set<Int> = []
        var concatenates: [Bool] = []
        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .punctuation("("):
                concatenates.append(index > 0 && tokens[index - 1].word.map(SecretWords.concatenates) == true)
            case .punctuation(")"):
                _ = concatenates.popLast()
            case .punctuation(",") where concatenates.last == true:
                commas.insert(index)
            default:
                break
            }
        }
        return commas
    }

    /// The option of a SPIDER table that holds a password. MariaDB writes the
    /// options of a table in the quotes of a name, as `` `REMOTE_PASSWORD`='…' ``
    /// (`append_create_options` in `sql/sql_show.cc`).
    private static func tableOption(_ token: SQLStatementClassifier.Token, in source: String) -> String? {
        guard token.kind == .quotedIdentifier else { return nil }
        let name = SQLStatementClassifier.unquoted(token.text(in: source)).uppercased()
        return name == SecretWords.tableOption ? name : nil
    }

    /// The password among the arguments of OPENROWSET that open at `start`:
    /// `('provider', 'server';'user';'password', …)`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/openrowset-transact-sql).
    private static func rowsetPassword(
        _ tokens: [SQLStatementClassifier.Token], at start: Int, source: String
    ) -> Range<String.Index>? {
        guard start < tokens.count, tokens[start].kind == .punctuation("(") else { return nil }
        var index = start + 1
        for separator in SecretWords.rowsetSeparators {
            guard let (_, after) = literal(tokens, at: index, source: source, acceptsQuotedName: true),
                  after < tokens.count, tokens[after].kind == .punctuation(Unicode.Scalar(separator))
            else { return nil }
            index = after + 1
        }
        return literal(tokens, at: index, source: source, acceptsQuotedName: true)?.0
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
        // A `UnicodeScalarView` is copied as a whole each time it grows.
        var result = ""
        var cursor = whole.lowerBound
        for range in ranges {
            result += String(scalars[cursor..<range.lowerBound])
            result += mask
            cursor = range.upperBound
        }
        result += String(scalars[cursor..<whole.upperBound])
        return result
    }

    /// Masks `secret` where `message` quotes it, or has it in an address or a
    /// connection string, behind `:` or `=`. Any other match is left alone: a
    /// password such as `user` is also a word of the message. A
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
            let opener = text[index - 1]
            let isInAddress = opener == ":" || opener == "="
            guard isInAddress || ["'", "\"", "`", "$"].contains(opener) else { continue }
            var matched = 0
            while matched < secret.count, index + matched < text.count, text[index + matched] == secret[matched] { matched += 1 }
            let rest = text[(index + matched)...]
            let whole = matched == secret.count && !(rest.first.map(continuesWord) ?? false)
            // MySQL cuts a connection string it quotes after 64 characters.
            let isCut = rest.starts(with: excerptEnd) || (isInAddress && rest.first == "'")
            guard matched > 0, whole || matched >= 8 || isCut else { continue }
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
struct SecretWords {
    enum Expected {
        case nothing
        /// The next token is the password when it is a literal.
        case literal
        /// The same, after one `=` or `(` when there is one.
        case literalOrOperator
        /// The arguments of OPENROWSET follow.
        case rowsetArguments
    }

    /// https://mariadb.com/kb/en/spider-table-parameters/
    static let tableOption = "REMOTE_PASSWORD"
    /// What stands behind each literal before the password of OPENROWSET.
    static let rowsetSeparators = [UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: ";")]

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
        case "OLD_PASSWORD", "SOURCE_PASSWORD", "MASTER_PASSWORD", Self.tableOption:
            return .literalOrOperator
        // An option of a user mapping
        // (https://www.postgresql.org/docs/current/postgres-fdw.html).
        case "SSLPASSWORD":
            return .literal
        case "OPENROWSET":
            return .rowsetArguments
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

    /// The most words in the name of a type for text, `character varying`.
    static let wordsOfAType = 2
    /// How many parentheses and casts are passed on the way from one literal
    /// to the next, so that a text full of them is not read over and over.
    static let mostParentheses = 16

    /// Whether `word` is a function that joins its arguments into one text.
    static func concatenates(_ word: String) -> Bool { word == "CONCAT" || word == "CONCAT_WS" }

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
    private let passed = Passed()
    /// Whether the string behind a quote starts with a name and `=`, kept
    /// since every word of the string can ask.
    private var pair: (quote: Int?, first: Int, isPair: Bool)?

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

    /// Whether the value `text` ends inside the password of a connection
    /// string, or right before it, as `host=db password=` does.
    static func endsInPassword(_ text: [UInt8]) -> Bool {
        var scanner = UnlexedSecretScanner(text: text, backslashEscapes: false, isSQL: false)
        while scanner.position < text.count {
            guard isWordByte(text[scanner.position]) else {
                scanner.position += 1
                continue
            }
            let start = scanner.position
            let word = scanner.readWord()
            if scanner.connectionPassword(word, at: start, after: nil) != nil { return true }
        }
        return false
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
                if let secret = connectionPassword(word, at: start, after: quote) {
                    if !secret.isEmpty { found.append(secret) }
                    let end = secret.upperBound
                    if end >= position, end < text.count, appendJoined(after: end + 1, to: &found, quote: &quote) { continue }
                    if !secret.isEmpty {
                        position = end
                        continue
                    }
                }
                if let secret = addressPassword(word, after: quote) ?? parameterPassword(word, at: start) {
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
            if expected == .rowsetArguments {
                if let password = rowsetPassword(at: position), !password.isEmpty { found.append(password) }
                continue
            }
            var next = afterBlanks(position)
            // The name of a table option stands in quotes.
            if expected == .literalOrOperator, next < text.count, text[next] == UInt8(ascii: "`") {
                let sign = afterBlanks(next + 1)
                if sign < text.count, text[sign] == UInt8(ascii: "=") { next = sign }
            }
            if expected == .literalOrOperator, next < text.count, [UInt8(ascii: "="), UInt8(ascii: "(")].contains(text[next]) {
                let assigns = text[next] == UInt8(ascii: "=")
                next = afterBlanks(next + 1)
                while assigns, let argument = firstArgument(at: next) { next = argument }
            }
            var end: Int?
            while let (range, after) = literal(at: next) {
                if !range.isEmpty { found.append(range) }
                position = after
                end = after
                if Self.isQuote(text[after - 1]) { quote = after - 1 }
                next = afterBlanks(after)
                // The end of the executable comment that held the literal.
                // A server that skips the comment reads the one behind it.
                if text[next...].starts(with: Self.commentEnd) { next = afterBlanks(next + Self.commentEnd.count) }
                // A quote that touches the literal is not another literal:
                // it ends the string that holds this one.
                guard next > after else { break }
            }
            if let end { _ = appendJoined(after: end, to: &found, quote: &quote) }
        }
        // The password of OPENROWSET is found before what stands in front of it.
        return Self.union(found, [])
    }

    /// Adds the literals joined to the one that ends at `end` and moves behind
    /// them. False when there is none.
    private mutating func appendJoined(after end: Int, to found: inout [Range<Int>], quote: inout Int?) -> Bool {
        var end = end
        var isJoined = false
        while let start = joined(after: end), let (range, after) = literal(at: start) {
            if !range.isEmpty { found.append(range) }
            if Self.isQuote(text[after - 1]) { quote = after - 1 }
            position = after
            end = after
            isJoined = true
        }
        return isJoined
    }

    /// Where the value goes on that is joined to the literal that ends at
    /// `end`: behind an operator, a comma of CONCAT, or after blanks.
    private func joined(after end: Int) -> Int? {
        var next = afterBlanks(end)
        var hasPassed = false
        for _ in 0..<SecretWords.mostParentheses where next < text.count {
            if text[next] == UInt8(ascii: ")") {
                next = afterBlanks(next + 1)
            } else if text[next...].starts(with: "::".utf8) {
                next = afterBlanks(next + 2)
                for _ in 0..<SecretWords.wordsOfAType where next < text.count && Self.isWordByte(text[next]) {
                    next = afterBlanks(text[next...].firstIndex { !Self.isWordByte($0) } ?? text.count)
                }
            } else {
                break
            }
            hasPassed = true
        }
        guard next < text.count else { return nil }
        var start: Int
        switch text[next] {
        case UInt8(ascii: "+"): start = afterBlanks(next + 1)
        case UInt8(ascii: "|") where text[next...].starts(with: "||".utf8): start = afterBlanks(next + 2)
        case UInt8(ascii: ",") where concatenatingCommas().contains(next): start = afterBlanks(next + 1)
        // A quote that touches the literal belongs to the string around it.
        default: return next > end && !hasPassed ? next : nil
        }
        for _ in 0..<SecretWords.mostParentheses where start < text.count && text[start] == UInt8(ascii: "(") {
            start = afterBlanks(start + 1)
        }
        return start
    }

    /// The commas between the arguments of CONCAT and CONCAT_WS. Behind a quote
    /// that never closes nothing tells which commas these are, and none is
    /// taken for one: a person who approves the statement has to see the
    /// values in it that are no password.
    private func concatenatingCommas() -> Set<Int> {
        if let known = passed.commas { return known }
        var commas: Set<Int> = []
        addCommas(in: 0..<text.count, isComment: false, to: &commas)
        passed.commas = commas
        return commas
    }

    /// A comment is read like SQL, with parentheses of its own.
    private func addCommas(in range: Range<Int>, isComment: Bool, to commas: inout Set<Int>) {
        var concatenates: [Bool] = []
        var isBehindName = false
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = text[index]
            let following = index + 1 < range.upperBound ? text[index + 1] : 0
            if Self.blanks.contains(byte) {
                index += 1
                continue
            }
            if Self.isWordByte(byte) {
                let end = text[index..<range.upperBound].firstIndex { !Self.isWordByte($0) } ?? range.upperBound
                isBehindName = SecretWords.concatenates(String(decoding: text[index..<end], as: UTF8.self).uppercased())
                index = end
                continue
            }
            if !isComment, byte == UInt8(ascii: "#") || (byte == UInt8(ascii: "-") && following == byte) {
                let end = lineEnd(from: index)
                addCommas(in: index + 1..<end, isComment: true, to: &commas)
                index = end
                continue
            }
            if !isComment, byte == UInt8(ascii: "/"), following == UInt8(ascii: "*") {
                let end = commentClose(from: index + 2)
                addCommas(in: index + 2..<end, isComment: true, to: &commas)
                index = min(end + Self.commentEnd.count, text.count)
                continue
            }
            if Self.isQuote(byte) || byte == UInt8(ascii: "`") {
                let close = stringEnd(from: index)
                guard close < range.upperBound else { return }
                index = close
            } else if byte == UInt8(ascii: "(") {
                concatenates.append(isBehindName)
            } else if byte == UInt8(ascii: ")") {
                _ = concatenates.popLast()
            } else if byte == UInt8(ascii: ","), concatenates.last == true {
                commas.insert(index)
            }
            isBehindName = false
            index += 1
        }
    }

    /// The password among the arguments of OPENROWSET that open at `start`.
    private func rowsetPassword(at start: Int) -> Range<Int>? {
        let open = afterBlanks(start)
        guard open < text.count, text[open] == UInt8(ascii: "(") else { return nil }
        var index = afterBlanks(open + 1)
        for separator in SecretWords.rowsetSeparators {
            guard let (_, after) = literal(at: index) else { return nil }
            let end = afterBlanks(after)
            guard end < text.count, text[end] == separator else { return nil }
            index = afterBlanks(end + 1)
        }
        return literal(at: index)?.0
    }

    /// The value of `word` in a connection string, as in `host=db password=…`,
    /// `Server=db;Pwd=…` or `jdbc:mysql://db/shop?user=ann&password=…`. It can hold blanks and separators, so it goes on
    /// to the end of the string, which begins behind `quote` or with the text.
    /// It is empty when the string ends behind the `=`.
    private mutating func connectionPassword(_ word: String, at start: Int, after quote: Int?) -> Range<Int>? {
        func afterEquals(_ index: Int) -> Int? {
            let index = skip(Self.blanks, from: index)
            return index < text.count && text[index] == UInt8(ascii: "=") ? skip(Self.blanks, from: index + 1) : nil
        }
        guard SecretWords.namesPassword(word), !word.hasPrefix("@"), let value = afterEquals(position) else { return nil }
        if pair == nil || pair?.quote != quote {
            let first = skip(Self.blanks, from: quote.map { $0 + 1 } ?? 0)
            let name = text[first...].firstIndex { !Self.isWordByte($0) } ?? text.count
            pair = (quote, first, name > first && afterEquals(name) != nil)
        }
        guard let (_, first, isPair) = pair else { return nil }
        let isParameter = (quote != nil || !isSQL) && start > first && "?&".utf8.contains(text[start - 1])
        let before = text[first..<start].last { !Self.blanks.contains($0) }
        guard isPair || isParameter || before == UInt8(ascii: ";") else { return nil }
        let close = end(after: quote)
        return min(value, close)..<close
    }

    /// The password of an address such as `postgresql://ann:…@db/shop`, whose
    /// first word has been read.
    ///
    /// MySQL's FEDERATED, MariaDB's CONNECT and libpq end the password at the
    /// first `@` and refuse only a `/` in it, so it can hold `?`, `#` and blanks
    /// (`parse_url` in `storage/federated/ha_federated.cc`).
    private func addressPassword(_ scheme: String, after quote: Int?) -> Range<Int>? {
        guard text[position...].starts(with: "://".utf8) else { return nil }
        let start = position + 3
        let rest = text[start..<max(start, end(after: quote))]
        let address = rest.prefix { !Self.blanks.contains($0) && !"/?#".utf8.contains($0) }
        if let password = Self.password(in: address, endingAt: address.lastIndex(of: UInt8(ascii: "@"))) { return password }
        guard Self.databaseSchemes.contains(scheme) else { return nil }
        let account = rest.prefix { $0 != UInt8(ascii: "/") && $0 != 0x0A }
        return Self.password(in: account, endingAt: account.firstIndex(of: UInt8(ascii: "@")))
    }

    private static let databaseSchemes: Set<String> = ["MYSQL", "MARIADB", "POSTGRES", "POSTGRESQL"]

    private static func password(in address: ArraySlice<UInt8>, endingAt at: Int?) -> Range<Int>? {
        guard let at, let colon = address.firstIndex(of: UInt8(ascii: ":")), colon + 1 < at else { return nil }
        return colon + 1..<at
    }

    /// The value of `word` among the parameters of a SPIDER table, which stand
    /// in its comment or its connection string as `user "ann", password "…"`
    /// (https://mariadb.com/kb/en/spider-table-parameters/). It can hold escaped
    /// quotes, so it goes on to the end of the string.
    private func parameterPassword(_ word: String, at start: Int) -> Range<Int>? {
        guard !isSQL, SecretWords.namesPassword(word), !word.hasPrefix("@") else { return nil }
        let before = text[..<start].last { !Self.blanks.contains($0) }
        guard before == nil || before == UInt8(ascii: ",") else { return nil }
        var open = skip(Self.blanks, from: position)
        if open < text.count, text[open] == UInt8(ascii: "\\") { open += 1 }
        guard open < text.count, Self.isQuote(text[open]) else { return nil }
        var value = open + 1
        // In a literal of single quotes, two stand for one.
        if text[open] == UInt8(ascii: "'"), value < text.count, text[value] == text[open] { value += 1 }
        guard value < text.count, text[value] != text[open] else { return nil }
        return value..<text.count
    }

    /// Where the string behind `quote` ends, or the text.
    private func end(after quote: Int?) -> Int {
        guard let quote, Self.isQuote(text[quote]) else { return text.count }
        return stringEnd(from: quote)
    }

    /// Where the string that opens at `open` ends, or the text. A quote inside
    /// a string that was read, doubled or escaped, has the same end. Only the
    /// first of two has to be read from again.
    private func stringEnd(from open: Int) -> Int {
        let quote = text[open]
        if let known = passed.strings[quote], known.contains(open),
           open == known.lowerBound || open + 1 >= text.count || text[open + 1] != quote {
            return known.upperBound
        }
        let end = closingQuote(from: open) ?? text.count
        passed.strings[quote] = open..<end
        return end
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
        var opened: [Int] = []
        defer { for comment in opened { passed.following[comment] = index } }
        while index < text.count {
            let following = index + 1 < text.count ? text[index + 1] : 0
            switch text[index] {
            case 0x09...0x0D, 0x20:
                index += 1
            case UInt8(ascii: "-") where following == UInt8(ascii: "-"), UInt8(ascii: "#"):
                if let known = passed.following[index] {
                    index = known
                    return index
                }
                opened.append(index)
                index = lineEnd(from: index)
            case UInt8(ascii: "/") where following == UInt8(ascii: "*"):
                if let known = passed.following[index] {
                    index = known
                    return index
                }
                opened.append(index)
                if let literal = literalOpening(commentAt: index) {
                    index = literal
                    return index
                }
                index = min(commentClose(from: index + 2) + Self.commentEnd.count, text.count)
            default:
                return index
            }
        }
        return index
    }

    /// What was found in the text before. Many words, literals and comments of
    /// it ask for what follows them, and most get the same answer.
    private final class Passed {
        /// What follows the comment that starts at an offset.
        var following: [Int: Int] = [:]
        /// The latest stretches without a line end and without a `*/`.
        var line = 0..<0
        var block = 0..<0
        /// The latest string of each kind of quote.
        var strings: [UInt8: Range<Int>] = [:]
        var commas: Set<Int>?
        /// Where each dollar tag starts, in order.
        var tags: [ArraySlice<UInt8>: [Int]]?
    }

    private func lineEnd(from start: Int) -> Int {
        if !passed.line.contains(start) { passed.line = start..<(text[start...].firstIndex(of: 0x0A) ?? text.count) }
        return passed.line.upperBound
    }

    /// The offset of the next `*/`, or the end of the text.
    private func commentClose(from start: Int) -> Int {
        if !passed.block.contains(start) {
            var end = start
            while end < text.count, !text[end...].starts(with: Self.commentEnd) { end += 1 }
            passed.block = start..<end
        }
        return passed.block.upperBound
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
        guard let close = dollarTag(text[start...tagEnd], from: tagEnd + 1) else { return (tagEnd + 1..<text.count, text.count) }
        return (tagEnd + 1..<close, close + tagEnd + 1 - start)
    }

    /// Where `tag`, such as `$a$`, stands from `start` on.
    private func dollarTag(_ tag: ArraySlice<UInt8>, from start: Int) -> Int? {
        if passed.tags == nil {
            var tags: [ArraySlice<UInt8>: [Int]] = [:]
            var open: Int?
            for index in text.indices where text[index] == UInt8(ascii: "$") || !Self.isWordByte(text[index]) {
                let isDollar = text[index] == UInt8(ascii: "$")
                if isDollar, let open { tags[text[open...index], default: []].append(open) }
                open = isDollar ? index : nil
            }
            passed.tags = tags
        }
        guard let places = passed.tags?[tag] else { return nil }
        var range = places.startIndex..<places.endIndex
        while !range.isEmpty {
            let middle = range.lowerBound + range.count / 2
            range = places[middle] < start ? middle + 1..<range.upperBound : range.lowerBound..<middle
        }
        return range.lowerBound < places.endIndex ? places[range.lowerBound] : nil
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
