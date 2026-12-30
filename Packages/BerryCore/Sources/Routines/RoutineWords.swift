import BerryDriverKit

/// The words that tell in the text of a routine where a name can stand.
enum RoutineWords {
    /// What stands behind a table where an alias without AS could. Only SQL
    /// Server reserves every word that begins a statement: on PostgreSQL a table
    /// can be called `backup`.
    static func afterSource(_ driver: DriverID) -> Set<String> { driver == .sqlserver ? afterSourceOfSQLServer : afterSourceOfOthers }

    private static let afterSourceOfSQLServer = afterSourceOfOthers.union(StatementBoundaryScanner.transactSQLStatementStarters)
    private static let afterSourceOfOthers: Set<String> = SQLFormatterWords.keywords.union([
        "NATURAL", "STRAIGHT_JOIN", "APPLY", "WINDOW", "INTERSECT", "EXCEPT", "MINUS", "FOR", "LOCK", "USE", "FORCE", "IGNORE",
        "INDEXED", "DEFAULT", "OPTION", "OUTPUT", "TABLESAMPLE", "PIVOT", "UNPIVOT", "DO", "LOOP", "REPEAT", "ELSEIF", "ELSIF",
        "UNTIL", "OVERRIDING", "CALL", "PERFORM", "PROCEDURE", "FETCH",
    ])

    /// What a table without quotes is never called: the same word means
    /// something else in nearly every routine.
    static let neverNames: Set<String> = SQLFormatterWords.keywords.union([
        "BEGIN", "CALL", "CONSTRAINT", "DECLARE", "DEFAULT", "EXEC", "EXECUTE", "FOR", "FOREIGN", "FUNCTION", "IF", "LOOP", "MERGE",
        "PRIMARY", "PROCEDURE", "REFERENCES", "RETURN", "TO", "TRIGGER", "UNIQUE", "WHILE",
    ])

    /// Where a statement can begin without a `;` before it, beside the words
    /// that begin one themselves. SQL Server needs no `;` at all, see
    /// `StatementBoundaryScanner.transactSQLStatementStarters`.
    static let blockWords: Set<String> = ["BEGIN", "ELSE", "ELSEIF", "ELSIF", "LOOP", "DO", "REPEAT"]

    /// What an END closes that BEGIN and CASE did not open.
    static let closedByName: Set<String> = ["IF", "LOOP", "WHILE", "REPEAT", "FOR", "CONVERSATION"]
    /// `BEGIN TRANSACTION` and the like of SQL Server open no block.
    static let beginsNoBlock: Set<String> = ["TRAN", "TRANSACTION", "DISTRIBUTED", "DIALOG", "CONVERSATION"]

    static let setOperations: Set<String> = ["UNION", "ALL", "DISTINCT", "INTERSECT", "EXCEPT", "MINUS"]

    /// The clauses behind the list of a FROM.
    static let endsSources: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "WINDOW", "LIMIT", "RETURNING", "VALUES", "UNION", "INTERSECT", "EXCEPT", "OUTPUT",
    ]

    /// Between INSERT, UPDATE, DELETE, REPLACE or MERGE and the table.
    static let modifiers: Set<String> = ["LOW_PRIORITY", "HIGH_PRIORITY", "DELAYED", "QUICK", "IGNORE", "ONLY"]

    /// Before UPDATE or DELETE where these are no statement: `FOR UPDATE`,
    /// `ON DELETE CASCADE`, `ON DUPLICATE KEY UPDATE`.
    static let beforeNoStatement: Set<String> = ["FOR", "KEY", "ON", "AFTER", "BEFORE", "OF"]

    static let fetchDirections: Set<String> = [
        "NEXT", "PRIOR", "FIRST", "LAST", "ABSOLUTE", "RELATIVE", "FORWARD", "BACKWARD", "ALL",
    ]

    /// SQL Server still takes hints in parentheses without WITH
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table).
    static let tableHints: Set<String> = [
        "NOLOCK", "READUNCOMMITTED", "READCOMMITTED", "READCOMMITTEDLOCK", "REPEATABLEREAD", "SERIALIZABLE", "HOLDLOCK", "READPAST",
        "ROWLOCK", "PAGLOCK", "TABLOCK", "TABLOCKX", "UPDLOCK", "XLOCK", "NOWAIT", "SNAPSHOT", "NOEXPAND", "INDEX", "FORCESEEK",
        "FORCESCAN",
    ]

    static let routineKinds: Set<String> = ["FUNCTION", "PROCEDURE", "PROC", "TRIGGER"]
}

/// The tokens of a text as a routine means them, from `SQLLexer`.
struct RoutineTokens {
    /// The settings of a routine that change how its text is read.
    struct Settings {
        /// `ANSI_QUOTES` of MySQL and MariaDB: `"orders"` is a name
        /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_ansi_quotes).
        var quotesNames = false
        /// `NO_BACKSLASH_ESCAPES` of the same.
        var keepsBackslashes = false
        /// `QUOTED_IDENTIFIER OFF` of SQL Server: `"orders"` is a text
        /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-quoted-identifier-transact-sql).
        var quotesTexts = false

        init(_ settings: [String], driver: DriverID) {
            let settings = settings.map { $0.uppercased() }
            quotesNames = driver == .mysql && settings.contains { $0.contains("ANSI_QUOTES") }
            keepsBackslashes = driver == .mysql && settings.contains { $0.contains("NO_BACKSLASH_ESCAPES") }
            quotesTexts = driver == .sqlserver && settings.contains { $0.hasPrefix("QUOTED_IDENTIFIER") && $0.hasSuffix("OFF") }
        }
    }

    enum Kind: Equatable {
        /// Without quotes, so it can be a keyword. A variable is one too.
        case word
        case quotedName
        case string
        case number
        case sign(Unicode.Scalar)
    }

    struct Item {
        let kind: Kind
        fileprivate let range: Range<String.Index>
        /// The text of a word in capitals, empty for every other kind.
        let word: String
        fileprivate let token: SQLToken
        /// Where nothing more has to be said about a name that stands here.
        var isPlaced = false
    }

    let text: String
    let driver: DriverID
    let settings: Settings
    var items: [Item] = []
    /// The place of the `)` for each `(` that has one.
    private(set) var closings: [Int: Int] = [:]
    /// A quote, a comment or a parenthesis never closes.
    private(set) var isCut: Bool
    /// What the lexer read, for the bound that the tests hold.
    let reads: Int

    init(_ text: String, driver: DriverID, settings: Settings) {
        self.text = text
        self.driver = driver
        self.settings = settings
        let lexed = settings.keepsBackslashes
            ? SQLLexer.readings(text, driver: driver, noBackslashEscapes: true).readings[0] : SQLLexer.lex(text, driver: driver)
        reads = lexed.reads
        isCut = lexed.hazards.contains(.unterminated)
        for statement in lexed.statements {
            // No parenthesis goes on behind a `;`.
            var open: [Int] = []
            for token in statement.tokens {
                if case .executableComment = token.kind { continue }
                append(token)
                switch token.kind {
                case .punctuation("("): open.append(items.count - 1)
                case .punctuation(")"): if let start = open.popLast() { closings[start] = items.count - 1 }
                case .punctuation(";"):
                    if !open.isEmpty { isCut = true }
                    open = []
                default: break
                }
            }
            if !open.isEmpty { isCut = true }
        }
    }

    private mutating func append(_ token: SQLToken) {
        var range = token.range
        let kind: Kind
        switch token.kind {
        case .word: kind = .word
        case .quotedIdentifier: kind = settings.quotesTexts && isDoubleQuoted(token) ? .string : .quotedName
        case .string: kind = settings.quotesNames && isDoubleQuoted(token) ? .quotedName : .string
        case .dollarBody: kind = .string
        case .number: kind = .number
        case .punctuation(let scalar): kind = .sign(scalar)
        case .executableComment: return
        }
        // `N'…'` and `_utf8mb4'…'` are one text, `U&"…"` is one name.
        if kind == .string, let last = items.last, last.kind == .word, last.range.upperBound == range.lowerBound,
           ["N", "B", "X", "U"].contains(last.word) || last.word.hasPrefix("_") {
            items.removeLast()
            range = last.range.lowerBound..<range.upperBound
        } else if driver == .postgres, items.count > 1, items[items.count - 1].kind == .sign("&"),
                  items[items.count - 1].range.upperBound == range.lowerBound, items[items.count - 2].word == "U",
                  kind == .quotedName || kind == .string {
            range = items[items.count - 2].range.lowerBound..<range.upperBound
            items.removeLast(2)
        }
        let word = kind == .word ? token.text(in: text).uppercased() : ""
        items.append(Item(kind: kind, range: range, word: word, token: token))
    }

    private func isDoubleQuoted(_ token: SQLToken) -> Bool { text.unicodeScalars[token.range.lowerBound] == "\"" }

    /// The language and the body of the statement of PostgreSQL that begins at
    /// `start`. The places in it count from there.
    func routineText(from start: Int) -> PostgresRoutineText {
        PostgresRoutineText(items[start...].lazy.map(\.token), in: text)
    }

    // MARK: Reading one

    func word(_ index: Int) -> String? { items.indices.contains(index) && items[index].kind == .word ? items[index].word : nil }

    func isSign(_ scalar: Unicode.Scalar, at index: Int) -> Bool { items.indices.contains(index) && items[index].kind == .sign(scalar) }

    func isString(_ index: Int) -> Bool { items.indices.contains(index) && items[index].kind == .string }

    func isName(_ index: Int) -> Bool {
        items.indices.contains(index) && (items[index].kind == .word || items[index].kind == .quotedName)
    }

    /// `@total` is never a table of the database.
    func isVariable(_ index: Int) -> Bool { word(index)?.first == "@" }

    /// Whether the text at `index` is all of its expression, not a part of one
    /// that the server puts together.
    func isWhole(_ index: Int) -> Bool {
        guard isString(index) else { return false }
        let joining: [Unicode.Scalar] = ["|", "+", "%"]
        return !joining.contains { isSign($0, at: index + 1) } && !isString(index + 1)
    }

    /// A name without its quotes, or what a text says.
    func value(_ index: Int) -> String {
        let item = items[index]
        if let body = item.token.dollarBodyText(in: text) { return body }
        let written = item.token.text(in: text)
        switch item.kind {
        case .quotedName: return SQLStatementClassifier.unquoted(written)
        case .string:
            let first = written.unicodeScalars.first
            let escapes = driver == .mysql ? !settings.keepsBackslashes : first == "E" || first == "e"
            guard escapes, written.unicodeScalars.contains("\\") else { return SQLStatementClassifier.unquoted(written) }
            return Self.withoutEscapes(written)
        default: return written
        }
    }

    /// Only a line break matters among the characters that a letter stands
    /// for: it parts two words
    /// (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html,
    /// https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-STRINGS-ESCAPE).
    private static func withoutEscapes(_ literal: String) -> String {
        var result = String.UnicodeScalarView()
        var rest = literal.unicodeScalars[...]
        while let first = rest.first, first != "'", first != "\"" { rest.removeFirst() }
        guard let quote = rest.popFirst() else { return literal }
        while let scalar = rest.popFirst() {
            if scalar == "\\", let next = rest.popFirst() {
                result.append(["n", "r", "t"].contains(next) ? "\n" : next)
            } else if scalar != quote {
                result.append(scalar)
            } else if rest.popFirst() != nil {
                // Only a doubled one stands before the end.
                result.append(quote)
            }
        }
        return String(result)
    }
}
