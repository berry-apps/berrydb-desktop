import BerryDriverKit

/// One token of SQL text outside comments. The token keeps no copy of its
/// text: `range` points into the text that was lexed.
package struct SQLToken: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case word
        /// `"name"`, `` `name` ``, or `[name]` where the engine reads
        /// brackets as quotes.
        case quotedIdentifier
        /// A string literal, quotes and any `E` prefix included.
        case string
        /// A PostgreSQL dollar-quoted string, both tags included.
        case dollarBody(tag: String)
        /// The opening `/*!` or `/*M!` of a MySQL or MariaDB executable
        /// comment, with its version number when it has one. The text up to
        /// the closing `*/` follows as ordinary tokens, because the server
        /// runs it.
        case executableComment(version: Int?)
        case number
        case punctuation(Unicode.Scalar)
    }

    package let kind: Kind
    package let range: Range<String.Index>
    /// Parentheses open around the token within its statement. A `(` and
    /// its `)` carry the depth outside them.
    package let depth: Int

    package init(kind: Kind, range: Range<String.Index>, depth: Int) {
        self.kind = kind
        self.range = range
        self.depth = depth
    }

    /// The token as written. Slices by Unicode scalar, since a token can
    /// end inside a grapheme cluster, where a `String` subscript rounds.
    package func text(in source: String) -> String {
        String(source.unicodeScalars[range])
    }

    /// The text between the tags of a dollar-quoted string; nil for any
    /// other token.
    package func dollarBodyText(in source: String) -> String? {
        guard case .dollarBody(let tag) = kind else { return nil }
        let delimiter = Array(("$" + tag + "$").unicodeScalars)
        let scalars = Array(source.unicodeScalars[range])
        var body = scalars.dropFirst(delimiter.count)
        // An unterminated quote runs to the end of the text with no closing tag.
        if body.count >= delimiter.count, body.suffix(delimiter.count).elementsEqual(delimiter) {
            body = body.dropLast(delimiter.count)
        }
        return String(String.UnicodeScalarView(body))
    }
}

/// The tokens of one statement, its terminating top-level `;` included.
package struct SQLStatementTokens: Equatable, Sendable {
    package let tokens: [SQLToken]
    /// Indices into `tokens` where a further statement begins with no `;`
    /// before it. SQL Server runs such a batch as several statements
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/transact-sql-syntax-conventions-transact-sql);
    /// on the other engines the same text is one statement or a syntax
    /// error, so a marker there only says the text is unusual.
    package let transactSQLBoundaries: [Int]

    package init(tokens: [SQLToken], transactSQLBoundaries: [Int]) {
        self.tokens = tokens
        self.transactSQLBoundaries = transactSQLBoundaries
    }
}

/// A form the supported engines lex differently, or that one engine lexes
/// differently depending on its settings. The lexer reads each one the way
/// the engine it was given does, and records it here regardless, so a
/// caller that needs one reading for every engine can refuse the text.
package enum PortabilityHazard: Hashable, Sendable {
    /// MySQL strings, and PostgreSQL `E''` strings, treat a backslash as an
    /// escape; MySQL stops under `NO_BACKSLASH_ESCAPES`
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
    /// https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE).
    case backslash
    /// MySQL starts a `--` comment only before whitespace or a control
    /// character (https://dev.mysql.com/doc/refman/8.4/en/comments.html).
    case dashDashWithoutWhitespace
    /// A comment in MySQL, a temporary-object or parameter prefix in SQL
    /// Server and SQLite, an operator in PostgreSQL.
    case hashMark
    /// `/*!` or `/*M!`: code to MySQL or MariaDB, a comment to the others.
    case executableComment
    /// An executable comment that servers may end or number differently, or
    /// that decides where a word or a statement ends: one opened inside
    /// another, a sixth version digit that only MariaDB counts, any `/*` in
    /// one that is skipped, and a `;` inside, or a word on both sides of,
    /// one that a server may skip.
    case ambiguousExecutableComment
    /// `/*` inside a block comment opens a nested comment in PostgreSQL and
    /// SQL Server
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-COMMENTS,
    /// https://learn.microsoft.com/en-us/sql/t-sql/language-elements/slash-star-comment-transact-sql)
    /// and is plain comment text in MySQL and SQLite.
    case nestedBlockComment
    /// A `$` that opens a token: a PostgreSQL dollar quote or parameter, a
    /// MySQL identifier, a SQL Server money literal, a SQLite parameter.
    case dollarOpensToken
    /// A `[` whose contents could quote or comment: a SQL Server or SQLite
    /// identifier ends at the first `]`, a PostgreSQL subscript does not.
    case ambiguousBracket
    /// `@name(` or `:name(`: SQLite reads a parameter's parenthesized suffix
    /// up to the first `)` or whitespace regardless of quotes
    /// (https://www.sqlite.org/c3ref/bind_blob.html; `sqlite3GetToken` in
    /// https://sqlite.org/src/file/src/tokenize.c).
    case sqliteParameterSuffix
    /// A carriage return without a line feed ends a `--` comment only in
    /// PostgreSQL.
    case loneCarriageReturn
    /// A control character or a Unicode line separator, where an engine
    /// could see a separator the lexer did not.
    case controlCharacter
    /// A non-ASCII character outside a literal that is not a letter, mark
    /// or digit.
    case nonWordCharacter
    /// A string, quoted name, comment or dollar quote that never closes.
    case unterminated
}

package struct SQLLexResult: Sendable {
    /// The text that was lexed; every token range points into it.
    package let text: String
    /// Split at each `;` outside parentheses, literals and comments.
    package let statements: [SQLStatementTokens]
    package let hazards: Set<PortabilityHazard>
    /// The executable comments that some servers skip, in the order they
    /// open.
    let skippableComments: [SkippableComment]
    /// Scalar reads made to lex the text.
    let reads: Int
}

/// An executable comment that a server may skip, by scalar offsets.
struct SkippableComment: Equatable, Sendable {
    let opener: ExecutableComment
    let start: Int
    /// The offset after its `*/`; nil when it never closes.
    var end: Int?
}

/// Splits SQL text into statements and tokens. With a driver it reads
/// that engine's quoting and comment rules; with none it reads the rules
/// the engines share and records every form they do not share.
package enum SQLLexer {
    package static func lex(_ text: String, driver: DriverID?) -> SQLLexResult {
        lex(text, driver: driver, skipping: [])
    }

    /// `text` as each kind of server reads it. The first reading, the only
    /// one for most texts, takes every executable comment as code. Where
    /// some server skips one, a reading for each kind that does follows.
    ///
    /// `areProven` is false when a server may read the text in a way that is
    /// not among them: there are too many versions to try, or a comment does
    /// not end at the same place run and skipped. A server that skips one
    /// sees no strings in it. It ends the comment at the first `*/`, or at a
    /// later one after a `/*`, both inside a string too (checked on servers
    /// by `MySQLSkippedCommentServerTests`).
    ///
    /// With `noBackslashEscapes`, as a MySQL session under the `sql_mode` of
    /// that name reads it; the other engines have no such setting.
    static func readings(
        _ text: String, driver: DriverID?, noBackslashEscapes: Bool = false
    ) -> (readings: [SQLLexResult], areProven: Bool) {
        let whole = lex(text, driver: driver, skipping: [], noBackslashEscapes: noBackslashEscapes)
        guard driver == .mysql else { return ([whole], true) }
        let (skipped, isComplete) = ExecutableComment.skippedSets(of: Set(whole.skippableComments.map(\.opener)))
        let others = skipped.map { lex(text, driver: driver, skipping: $0, noBackslashEscapes: noBackslashEscapes) }
        let endsAgree = others.allSatisfy { $0.skippableComments == whole.skippableComments }
        let all = [whole] + others
        let isAmbiguous = all.contains { $0.hazards.contains(.ambiguousExecutableComment) }
        return (all, isComplete && endsAgree && !isAmbiguous)
    }

    /// Scalar reads made while lexing `text`. Statements are classified on
    /// the main actor before any query timeout applies, so tests hold this
    /// linear in the length of the text.
    package static func scalarReads(_ text: String, driver: DriverID?) -> Int {
        lex(text, driver: driver).reads
    }

    private static func lex(
        _ text: String, driver: DriverID?, skipping skipped: Set<ExecutableComment>, noBackslashEscapes: Bool = false
    ) -> SQLLexResult {
        var rules = LexRules(driver: driver)
        if noBackslashEscapes { rules.backslashEscapesInStrings = false }
        var scanner = Scanner(text, rules: rules, skipping: skipped)
        let raw = scanner.scan()
        let statements = assemble(raw, in: text, driver: driver)
        return SQLLexResult(
            text: text, statements: statements, hazards: scanner.hazards,
            skippableComments: scanner.skippableComments, reads: scanner.reads
        )
    }

    /// Assigns depths, splits at top-level `;`, and marks statement starts
    /// that have no `;` before them.
    private static func assemble(_ raw: [RawToken], in text: String, driver: DriverID?) -> [SQLStatementTokens] {
        var offsets = Array(text.unicodeScalars.indices)
        offsets.append(text.unicodeScalars.endIndex)
        var statements: [SQLStatementTokens] = []
        var current: [SQLToken] = []
        var depth = 0

        func finish() {
            guard !current.isEmpty else { return }
            let boundaries = StatementBoundaryScanner(tokens: current, source: text, driver: driver).boundaries()
            statements.append(SQLStatementTokens(tokens: current, transactSQLBoundaries: boundaries))
            current = []
            depth = 0
        }

        for token in raw {
            let range = offsets[token.start]..<offsets[token.end]
            switch token.kind {
            case .punctuation("("):
                current.append(SQLToken(kind: token.kind, range: range, depth: depth))
                depth += 1
            case .punctuation(")"):
                depth = max(0, depth - 1)
                current.append(SQLToken(kind: token.kind, range: range, depth: depth))
            case .punctuation(";") where depth == 0:
                current.append(SQLToken(kind: token.kind, range: range, depth: depth))
                finish()
            default:
                current.append(SQLToken(kind: token.kind, range: range, depth: depth))
            }
        }
        finish()
        return statements
    }
}

// MARK: - Engine rules

private enum BracketRule {
    /// `[` is punctuation: a PostgreSQL subscript, or the shared reading.
    case punctuation
    /// A name that ends at `]`, where `]]` stands for one `]`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
    case transactSQL
    /// A name that ends at the first `]` (`sqlite3GetToken`, `CC_QUOTE2`).
    case sqlite
}

/// How one engine reads the forms the engines disagree on.
private struct LexRules {
    var backslashEscapesInStrings = false
    var escapeStringPrefix = false
    var hashComments = false
    var dashDashNeedsWhitespace = false
    var nestedBlockComments = false
    var dollarQuotes = false
    var executableComments = false
    var doubleQuotedStrings = false
    var lineCommentEndsAtCarriageReturn = false
    var brackets = BracketRule.punctuation
    /// Characters that open a variable or temporary-object name.
    var namePrefixes: Set<Unicode.Scalar> = []
    var sqliteVariables = false

    init(driver: DriverID?) {
        switch driver {
        case .mysql:
            // https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
            // https://dev.mysql.com/doc/refman/8.4/en/comments.html; `@` opens
            // a user variable and `$` may open a name
            // (https://dev.mysql.com/doc/refman/8.4/en/user-variables.html,
            // https://dev.mysql.com/doc/refman/8.4/en/identifiers.html).
            backslashEscapesInStrings = true
            hashComments = true
            dashDashNeedsWhitespace = true
            executableComments = true
            doubleQuotedStrings = true
            namePrefixes = ["@", "$"]
        case .postgres:
            // https://www.postgresql.org/docs/current/sql-syntax-lexical.html;
            // the server's scanner ends a `--` comment at `\r` as well as
            // `\n` (`non_newline` in src/backend/parser/scan.l).
            escapeStringPrefix = true
            nestedBlockComments = true
            dollarQuotes = true
            lineCommentEndsAtCarriageReturn = true
        case .sqlserver:
            // `@` opens a variable and `#` a temporary object
            // (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
            nestedBlockComments = true
            brackets = .transactSQL
            namePrefixes = ["@", "#"]
        case .sqlite, .libsql:
            brackets = .sqlite
            sqliteVariables = true
        case nil:
            // No engine known: dollar quotes and executable comments are
            // read the way the one engine that has them does, which keeps
            // their contents visible to a classifier.
            dollarQuotes = true
            executableComments = true
        default:
            break
        }
    }
}

// MARK: - Scanner

private struct RawToken {
    let kind: SQLToken.Kind
    let start: Int
    let end: Int
}

/// The text a lexer reads. Its scalars are reachable only through
/// `at(_:)`, which counts every read, so a loop that rescans the text is
/// counted however it is written and cannot slip past the linear bound the
/// tests hold.
private struct CountedScalars {
    private let storage: [Unicode.Scalar]
    private(set) var reads = 0

    init(_ text: String) { storage = Array(text.unicodeScalars) }

    var count: Int { storage.count }

    mutating func at(_ position: Int) -> Unicode.Scalar? {
        reads += 1
        return storage.indices.contains(position) ? storage[position] : nil
    }
}

private struct Scanner {
    private var text: CountedScalars
    private let rules: LexRules
    /// The executable comments to read as plain ones.
    private let skipped: Set<ExecutableComment>
    private var index = 0
    private var tokens: [RawToken] = []
    private var insideExecutableComment = false
    /// Whether SQLite's parameter scan reaches a `(` from each position
    /// with no name characters read yet; see `computeParameterSuffixes`.
    private var suffixAfterEmptyName: [Bool]?
    private(set) var hazards: Set<PortabilityHazard> = []
    private(set) var skippableComments: [SkippableComment] = []

    init(_ sql: String, rules: LexRules, skipping skipped: Set<ExecutableComment>) {
        text = CountedScalars(sql)
        self.rules = rules
        self.skipped = skipped
    }

    var reads: Int { text.reads }

    private mutating func at(_ position: Int) -> Unicode.Scalar? { text.at(position) }

    private mutating func emit(_ kind: SQLToken.Kind, from start: Int) {
        tokens.append(RawToken(kind: kind, start: start, end: min(index, text.count)))
    }

    mutating func scan() -> [RawToken] {
        recordControlCharacters()
        while let scalar = at(index) {
            switch scalar {
            case " ", "\t", "\n", "\r":
                index += 1
            case "-" where at(index + 1) == "-":
                scanDashDash()
            case "#":
                scanHash()
            case "/" where at(index + 1) == "*":
                scanBlockCommentOrExecutable()
            case "*" where insideExecutableComment && at(index + 1) == "/":
                insideExecutableComment = false
                index += 2
                closeSkippableComment()
            case ";" where isInsideSkippableComment:
                hazards.insert(.ambiguousExecutableComment)
                emitPunctuation(scalar)
            case "'":
                scanQuoted(scalar, kind: .string, from: index)
            case "\"":
                scanQuoted(scalar, kind: rules.doubleQuotedStrings ? .string : .quotedIdentifier, from: index)
            case "`":
                scanQuoted(scalar, kind: .quotedIdentifier, from: index)
            case "[":
                scanBracket()
            case "@", ":":
                if opensSQLiteParameterSuffix(at: index) { hazards.insert(.sqliteParameterSuffix) }
                scanPrefixedName(scalar)
            case "$":
                hazards.insert(.dollarOpensToken)
                scanDollar()
            case "\\":
                hazards.insert(.backslash)
                emitPunctuation(scalar)
            case "0"..."9":
                let start = index
                while let digit = at(index), isASCIIDigit(digit) { index += 1 }
                emit(.number, from: start)
            default:
                scanWordOrPunctuation(scalar)
            }
        }
        if insideExecutableComment { hazards.insert(.unterminated) }
        return tokens
    }

    private mutating func emitPunctuation(_ scalar: Unicode.Scalar) {
        let start = index
        index += 1
        emit(.punctuation(scalar), from: start)
    }

    /// Control characters are hazards wherever they appear, inside
    /// literals and comments too, so they are found in a pass of their own.
    private mutating func recordControlCharacters() {
        var position = 0
        while let scalar = at(position) {
            position += 1
            switch scalar.value {
            case 0x09, 0x0A: continue
            case 0x0D where at(position) == "\n": continue
            case 0x0D: hazards.insert(.loneCarriageReturn)
            case 0x00...0x1F, 0x7F, 0x85, 0x2028, 0x2029: hazards.insert(.controlCharacter)
            default: continue
            }
        }
    }

    private mutating func scanDashDash() {
        if let follower = at(index + 2), !" \t\n\r".unicodeScalars.contains(follower) {
            hazards.insert(.dashDashWithoutWhitespace)
            if rules.dashDashNeedsWhitespace, follower.value >= 0x20, follower.value != 0x7F {
                emitPunctuation("-")
                return
            }
        }
        index += 2
        skipToEndOfLine()
    }

    private mutating func skipToEndOfLine() {
        while let scalar = at(index), scalar != "\n" {
            if scalar == "\r", rules.lineCommentEndsAtCarriageReturn { return }
            index += 1
        }
    }

    private mutating func scanHash() {
        hazards.insert(.hashMark)
        if rules.hashComments {
            index += 1
            skipToEndOfLine()
        } else {
            scanPrefixedName("#")
        }
    }

    private mutating func scanBlockCommentOrExecutable() {
        let mariaDB = at(index + 2) == "M"
        if at(index + 2) == "!" || (mariaDB && at(index + 3) == "!") {
            hazards.insert(.executableComment)
            if insideExecutableComment {
                hazards.insert(.ambiguousExecutableComment)
            } else if rules.executableComments, scanExecutableCommentOpener(bang: index + (mariaDB ? 3 : 2)) {
                return
            }
        }
        index += 2
        var open = 1
        while true {
            guard let current = at(index), let following = at(index + 1) else {
                hazards.insert(.unterminated)
                index = text.count
                return
            }
            if current == "/", following == "*" {
                hazards.insert(.nestedBlockComment)
                // Not run, so this is a skippable comment being skipped.
                if !insideExecutableComment, isInsideSkippableComment { hazards.insert(.ambiguousExecutableComment) }
                if rules.nestedBlockComments {
                    open += 1
                    index += 2
                    continue
                }
            }
            if current == "*", following == "/" {
                open -= 1
                index += 2
                if open == 0 {
                    if !insideExecutableComment { closeSkippableComment() }
                    return
                }
                continue
            }
            index += 1
        }
    }

    private var isInsideSkippableComment: Bool {
        guard let last = skippableComments.last else { return false }
        return last.end == nil
    }

    /// Notes that the skippable comment that is open, if one is, ends here.
    private mutating func closeSkippableComment() {
        guard isInsideSkippableComment else { return }
        let start = skippableComments[skippableComments.count - 1].start
        skippableComments[skippableComments.count - 1].end = index
        if start > 0, let before = at(start - 1), let after = at(index), isWordContinuation(before), isWordContinuation(after) {
            hazards.insert(.ambiguousExecutableComment)
        }
    }

    /// Emits the opener of an executable comment, with its version when it
    /// has one, and leaves the text after it to be lexed as code. False,
    /// with nothing consumed, for a comment to be skipped.
    ///
    /// The rule is MySQL's, from state `MY_LEX_LONG_COMMENT` in
    /// `sql/sql_lex.cc` of `mysql/mysql-server`, branch 8.4. Five digits
    /// after `/*!` are a version, and a sixth digit joins it only when a
    /// whitespace character follows that digit: `my_isspace`, which in the
    /// `ctype_utf8mb4` table of `strings/ctype-utf8.cc` accepts space, tab,
    /// line feed, vertical tab, form feed and carriage return. Without five
    /// digits the comment has no version, and the server lexes everything
    /// after `/*!`, digits included, as code: `/*!1 OR */` adds `1 OR` to
    /// the statement.
    ///
    /// `/*M!` is MariaDB's alone, with a capital `M`: MySQL reads it, and
    /// both servers read `/*m!`, as a plain comment. The same state in
    /// `sql/sql_lex.cc` of `MariaDB/server`, branch 11.8, takes a sixth
    /// digit whatever follows it, so the server reads `/*M!123456*/` as
    /// version 123456, and that rule applies after `/*M!`. One driver
    /// serves both servers, so after `/*!` the MySQL rule applies to both:
    /// `/*!123456*/` reads as version 12345 followed by the number 6, where
    /// MariaDB reads one six-digit version. Either server skips the text of
    /// a comment whose version is above its own, and MariaDB also skips
    /// `/*!` versions 50700 to 99999. Which server runs the text is unknown
    /// here, so it is lexed as code unless the caller asks for the reading
    /// that skips it (`SQLLexer.readings`), and the comment is a hazard.
    private mutating func scanExecutableCommentOpener(bang: Int) -> Bool {
        let start = index
        let mariaDB = bang == start + 3
        let first = bang + 1
        var digits = 0
        while digits < 6, let scalar = at(first + digits), isASCIIDigit(scalar) { digits += 1 }
        var versionDigits = 0
        if digits == 6, mariaDB || at(first + 6).map(isSpace) == true {
            versionDigits = 6
        } else if digits >= 5 {
            versionDigits = 5
        }
        var version: Int?
        if versionDigits > 0 {
            var value = 0
            for offset in 0..<versionDigits {
                value = value * 10 + Int(at(first + offset)!.value - 0x30)
            }
            version = value
        }
        if digits > versionDigits, versionDigits > 0 { hazards.insert(.ambiguousExecutableComment) }
        let opener = ExecutableComment(isMariaDBOnly: mariaDB, version: version)
        if opener.isSkippable { skippableComments.append(SkippableComment(opener: opener, start: start)) }
        guard !skipped.contains(opener) else { return false }
        index = first + versionDigits
        emit(.executableComment(version: version), from: start)
        insideExecutableComment = true
        return true
    }

    /// A string or quoted name. A doubled quote stands for one quote in
    /// every engine; a backslash escapes only where the engine says so.
    private mutating func scanQuoted(_ quote: Unicode.Scalar, kind: SQLToken.Kind, from start: Int,
                                     backslashEscapes: Bool? = nil) {
        let escapes = backslashEscapes ?? (rules.backslashEscapesInStrings && quote != "`")
        index += 1
        while true {
            guard let current = at(index) else {
                hazards.insert(.unterminated)
                break
            }
            if current == "\\" {
                hazards.insert(.backslash)
                if escapes {
                    index += 2
                    continue
                }
            }
            if current == quote {
                if at(index + 1) == quote {
                    index += 2
                    continue
                }
                index += 1
                break
            }
            index += 1
        }
        emit(kind, from: start)
    }

    private mutating func scanBracket() {
        if !bracketIsUnambiguous(from: index) { hazards.insert(.ambiguousBracket) }
        let start = index
        switch rules.brackets {
        case .punctuation:
            emitPunctuation("[")
        case .transactSQL, .sqlite:
            index += 1
            while true {
                guard let current = at(index) else {
                    hazards.insert(.unterminated)
                    break
                }
                index += 1
                if current == "]" {
                    if rules.brackets == .transactSQL, at(index) == "]" {
                        index += 1
                        continue
                    }
                    break
                }
            }
            emit(.quotedIdentifier, from: start)
        }
    }

    /// True when the `[` at `open` closes before anything inside it could
    /// open a quote or a comment, and not with SQL Server's `]]` escape.
    private mutating func bracketIsUnambiguous(from open: Int) -> Bool {
        var position = open + 1
        var previous: Unicode.Scalar = " "
        while let scalar = at(position) {
            if scalar == "]" { return at(position + 1) != "]" }
            if Self.bracketBreakers.contains(scalar) { return false }
            if previous == "-", scalar == "-" { return false }
            if previous == "/", scalar == "*" { return false }
            previous = scalar
            position += 1
        }
        return false
    }

    private static let bracketBreakers: Set<Unicode.Scalar> = ["'", "\"", "`", "[", "#", "$", "\\", ";"]

    /// `@`, `:`, `#` or `$` at `index`: a variable or temporary-object name
    /// where the engine reads one, else punctuation.
    private mutating func scanPrefixedName(_ prefix: Unicode.Scalar) {
        if rules.sqliteVariables, prefix != ":" || at(index + 1) != ":" {
            if scanSQLiteVariable() { return }
            emitPunctuation(prefix)
            return
        }
        guard rules.namePrefixes.contains(prefix) else {
            emitPunctuation(prefix)
            return
        }
        let start = index
        index += 1
        while at(index) == prefix { index += 1 }
        while let scalar = at(index), isWordContinuation(scalar) { index += 1 }
        if index == start + 1 {
            emit(.punctuation(prefix), from: start)
        } else {
            emit(.word, from: start)
        }
    }

    /// SQLite's variable token: a prefix, name characters with `::` allowed
    /// among them, and an optional `(...)` suffix that ends at `)` or
    /// whitespace (`sqlite3GetToken`, `CC_VARALPHA` and `CC_DOLLAR`). False,
    /// with nothing consumed, when no name character follows the prefix.
    private mutating func scanSQLiteVariable() -> Bool {
        let start = index
        var position = index + 1
        var nameCharacters = 0
        while let scalar = at(position) {
            if !scalar.isASCII || isWordContinuation(scalar) {
                nameCharacters += 1
                position += 1
            } else if scalar == "(", nameCharacters > 0 {
                position += 1
                while let inner = at(position), inner != ")", !isSpace(inner) { position += 1 }
                if at(position) == ")" { position += 1 }
                break
            } else if scalar == ":", at(position + 1) == ":" {
                position += 2
            } else {
                break
            }
        }
        guard nameCharacters > 0 else { return false }
        index = position
        emit(.word, from: start)
        return true
    }

    private mutating func scanDollar() {
        if rules.dollarQuotes, let tagEnd = dollarTagEnd(from: index) {
            scanDollarBody(tagEnd: tagEnd)
            return
        }
        if rules.sqliteVariables {
            if scanSQLiteVariable() { return }
        } else if rules.namePrefixes.contains("$") {
            scanPrefixedName("$")
            return
        }
        emitPunctuation("$")
    }

    /// The position of the closing `$` of a dollar-quote tag opening at
    /// `start`. A tag follows the rules of an unquoted name without `$`,
    /// and `$` before a digit is a positional parameter
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-DOLLAR-QUOTING).
    private mutating func dollarTagEnd(from start: Int) -> Int? {
        var position = start + 1
        while let scalar = at(position) {
            if scalar == "$" { return position }
            guard isWordCharacter(scalar), position > start + 1 || !isASCIIDigit(scalar) else { return nil }
            position += 1
        }
        return nil
    }

    /// The closing tag is compared in place. Only its first and last
    /// scalars are `$`, so the scalars a failed candidate matched after its
    /// opening `$` cannot start the closing tag, and the search resumes at
    /// the scalar that differed.
    private mutating func scanDollarBody(tagEnd: Int) {
        let start = index
        var tag: [Unicode.Scalar] = []
        for position in start...tagEnd {
            if let scalar = at(position) { tag.append(scalar) }
        }
        index = tagEnd + 1
        var closed = false
        while let scalar = at(index) {
            guard scalar == "$" else {
                index += 1
                continue
            }
            var matched = 1
            while matched < tag.count, let next = at(index + matched), next == tag[matched] {
                matched += 1
            }
            index += matched
            if matched == tag.count {
                closed = true
                break
            }
        }
        if !closed { hazards.insert(.unterminated) }
        let name = String(String.UnicodeScalarView(tag.dropFirst().dropLast()))
        emit(.dollarBody(tag: name), from: start)
    }

    private mutating func scanWordOrPunctuation(_ scalar: Unicode.Scalar) {
        let start = index
        if isWordCharacter(scalar) {
            while let character = at(index), isWordContinuation(character) { index += 1 }
            // PostgreSQL reads backslash escapes in a string written E'...'.
            if rules.escapeStringPrefix, index == start + 1, scalar == "E" || scalar == "e", at(index) == "'" {
                scanQuoted("'", kind: .string, from: start, backslashEscapes: true)
                return
            }
            emit(.word, from: start)
        } else if scalar.isASCII {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                index += 1
            } else {
                emitPunctuation(scalar)
            }
        } else if [0x85, 0x2028, 0x2029].contains(scalar.value) {
            index += 1
        } else {
            hazards.insert(.nonWordCharacter)
            emitPunctuation(scalar)
        }
    }

    /// Mirrors SQLite's tokenizer for `@`/`:` parameters: a name of
    /// identifier characters (any non-ASCII character among them, `::`
    /// allowed inside) followed directly by `(`.
    private mutating func opensSQLiteParameterSuffix(at start: Int) -> Bool {
        if suffixAfterEmptyName == nil { computeParameterSuffixes() }
        return suffixAfterEmptyName?[start + 1] ?? true
    }

    /// Fills the scan's outcome for every position in one pass from the
    /// end, with no name characters read yet and with some. Scanning
    /// forward from every `:` instead revisits the whole rest of a
    /// `x::a::a…` cast chain once per colon.
    private mutating func computeParameterSuffixes() {
        let count = text.count
        var afterEmptyName = [Bool](repeating: false, count: count + 2)
        var afterName = [Bool](repeating: false, count: count + 2)
        var position = count - 1
        while position >= 0, let scalar = at(position) {
            if !scalar.isASCII || isWordContinuation(scalar) {
                afterEmptyName[position] = afterName[position + 1]
                afterName[position] = afterName[position + 1]
            } else if scalar == "(" {
                afterName[position] = true
            } else if scalar == ":", at(position + 1) == ":" {
                afterEmptyName[position] = afterEmptyName[position + 2]
                afterName[position] = afterName[position + 2]
            }
            position -= 1
        }
        suffixAfterEmptyName = afterEmptyName
    }
}

private func isSpace(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar {
    case " ", "\t", "\n", "\r", "\u{0B}", "\u{0C}": true
    default: false
    }
}

private func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value >= 0x30 && scalar.value <= 0x39
}

private func isWordContinuation(_ scalar: Unicode.Scalar) -> Bool {
    scalar == "$" || isWordCharacter(scalar)
}

/// ASCII letters, digits and `_`, and non-ASCII letters, marks and digits.
/// A word never starts with an ASCII digit: digits lex as a number, so
/// `1DELETE` still exposes the keyword.
private func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
    if scalar.isASCII {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return true
        default: return false
        }
    }
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
         .nonspacingMark, .spacingMark, .enclosingMark,
         .decimalNumber, .letterNumber, .otherNumber:
        return true
    default:
        return false
    }
}
