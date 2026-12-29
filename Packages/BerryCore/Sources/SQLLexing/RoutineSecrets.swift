import BerryDriverKit

/// Finds the values that the text of a function, procedure or trigger gives to
/// a secret, beside those that `SecretWords` finds in every statement.
///
/// In a query `token = 'x'` looks for a row. In a routine the same words keep
/// a password in the code: `v_password := 'x'`, `DECLARE @pwd … = N'x'`,
/// `IF p_token <> 'x'`, `f(secret_key => 'x')`, the column of an `INSERT`, and
/// the phrase handed to `pgp_sym_encrypt`. `SecretNames` says what names a
/// secret. Text in quotes is read as plain words and as a statement, since a
/// routine builds statements in it.
///
/// Only literals are masked, and of a text only the part that is a secret, so
/// that the routine can still be read. NULL, an empty literal, a variable and a
/// column stay. A value is told by the name it is given to. That of a setting
/// needs no quotes: `SET app.api_key TO x`.
struct RoutineSecrets {
    typealias Token = SQLStatementClassifier.Token

    /// What the text of one routine says for each of its statements.
    struct Routine {
        /// Of the statement that creates it.
        fileprivate var first = 0
        /// Names, as `plain` writes them, of what an encryption function takes
        /// for its key.
        fileprivate var keys: Set<String> = []
        /// Whether it is a function named for a secret, as `get_api_key`.
        fileprivate var returnsSecret = false
    }

    private let source: String
    private let tokens: [Token]
    private let groups: Groups
    /// The commas between the arguments of CONCAT.
    private let joiningCommas: Set<Int>
    private var routine: Routine
    /// How many texts in quotes stand around this one.
    private let nesting: Int
    /// Whether a value in double quotes is a text and no name. SQLite takes it
    /// for one where no column has the name
    /// (https://www.sqlite.org/quirks.html#double_quoted_string_literals_are_accepted),
    /// SQL Server by a setting
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-quoted-identifier-transact-sql).
    private let takesQuotedNames: Bool
    /// The language of a PostgreSQL routine, in upper case.
    private let language: String?
    private let body: PostgresRoutineText.Body?
    /// Whether this is the statement whose rows a function in SQL returns.
    private var returnsRows = false
    /// Whether `SET a = b` gives a setting of PostgreSQL a value.
    private var changesSettings: Bool
    private var found: [Range<String.Index>] = []
    /// How many more expressions of a secret start than end at each token, so
    /// that one inside another costs no second pass over its tokens.
    private var expressions: [Int]
    /// The columns that the latest INSERT fills from a SELECT.
    private var selected = Columns()
    /// The rows of the latest list whose columns are known.
    private var rows = 0..<0
    /// Whether one of them names a secret.
    private var rowsNameSecret = false
    /// The arguments of the latest procedure that is called without parentheses.
    private var arguments = 0..<0
    /// Behind the latest `OPTIONS (…)`, or `WITH (…)` of a COPY.
    private var options = 0
    private var isCopy = false
    /// The latest SELECT whose values can go into variables.
    private var select: Int?
    /// The names behind its INTO.
    private var receivers = 0..<0
    /// Behind the latest value without quotes.
    private var endOfBare: String.Index
    /// Behind the latest value of a setting that can have another SET in it.
    private var endOfSetting = 0
    /// Behind the latest statement that was handed to `sp_executesql`.
    private var endOfStatement = 0
    /// The latest EXECUTE whose text can still have a target or arguments.
    private var executed: (index: Int, takesArguments: Bool)?
    private var update = Update()
    private var known: [String: Bool] = [:]
    /// How many more bytes of the templates that stand in others are read with
    /// those around them.
    private var restOfNested: Int

    private init(
        _ tokens: [Token], in source: String, of routine: Routine = Routine(), nesting: Int = 0, takesQuotedNames: Bool = true
    ) {
        self.source = source
        self.tokens = tokens
        self.routine = routine
        self.nesting = nesting
        endOfBare = source.startIndex
        let length = tokens.last.map { source.utf8.distance(from: tokens[0].range.lowerBound, to: $0.range.upperBound) } ?? 0
        restOfNested = Self.mostReadingsOfNested * length
        groups = Groups(tokens)
        joiningCommas = SQLSecretRedactor.concatenatingCommas(tokens)
        expressions = [Int](repeating: 0, count: tokens.count + 1)
        let text = PostgresRoutineText(tokens.lazy.map { SQLToken(kind: $0.kind, range: $0.range, depth: $0.depth) }, in: source)
        language = text.language?.uppercased()
        body = text.body
        changesSettings = text.body != nil || tokens.first?.word == "ALTER"
        // A function of PostgreSQL has a LANGUAGE, and there it is a name. MySQL
        // has one too, and no body that `PostgresRoutineText` knows.
        self.takesQuotedNames = takesQuotedNames && (nesting > 0 || language == nil || text.body == nil)
    }

    // MARK: Which statements

    /// A quick test, since every recorded statement asks. A DO block has one of
    /// the last two.
    static let hints: [StaticString] = ["function", "proc", "trigger", "event", "package", "begin", "language"]

    /// The routine that each statement of `lexed` belongs to, and nothing when
    /// none has one. A body is cut at each `;`, so the statements behind the one
    /// that creates a routine can belong to it, unless it `isWhole`.
    /// - Parameter isRoutine: Whether the text belongs to one without saying so.
    static func routines(in lexed: SQLLexResult, driver: DriverID?, isRoutine: Bool = false) -> [Routine?] {
        guard isRoutine || SQLSecretRedactor.mentions(hints, in: lexed.text) else { return [] }
        var routines: [Routine?] = []
        /// What a statement behind a whole routine belongs to.
        func outside(from first: Int) -> Routine? {
            var routine = Routine()
            routine.first = first
            return isRoutine ? routine : nil
        }
        var latest = outside(from: 0)
        /// Whether `latest` has a body that END closes.
        var isAtomic = false
        /// `latest` ends in front of the statement at `end`.
        func finish(_ end: Int) {
            for statement in lexed.statements[routines.count..<end] where latest != nil {
                latest?.keys.formUnion(keys(of: code(statement.tokens, in: lexed.text), in: lexed.text))
            }
            routines += repeatElement(latest, count: end - routines.count)
        }
        for (index, statement) in lexed.statements.enumerated() {
            if var next = created(by: statement, in: lexed.text) {
                finish(index)
                next.first = index
                latest = next
                let tokens = code(statement.tokens, in: lexed.text)
                isAtomic = driver == .postgres && hasAtomicBody(tokens)
                guard !isAtomic, isWhole(tokens, driver: driver) else { continue }
            } else {
                guard isAtomic, code(statement.tokens.prefix(1), in: lexed.text).first?.word == "END" else { continue }
                isAtomic = false
            }
            finish(index + 1)
            latest = outside(from: index + 1)
        }
        finish(lexed.statements.count)
        return routines.contains { $0 != nil } ? routines : []
    }

    /// `BEGIN ATOMIC …; END`, the only body of PostgreSQL that is no literal
    /// (https://www.postgresql.org/docs/current/sql-createfunction.html).
    private static func hasAtomicBody(_ tokens: [Token]) -> Bool {
        zip(tokens, tokens.dropFirst()).contains { $0.word == "BEGIN" && $1.word == "ATOMIC" }
    }

    /// Whether a routine ends with the statement that creates it, since its body
    /// is a literal: a DO block, and on PostgreSQL each one without an atomic
    /// body. With no engine known a literal behind AS has to tell, but for the
    /// account behind EXECUTE AS, which `PostgresRoutineText` does not know.
    ///
    /// A routine of MySQL, MariaDB or SQLite lasts to the next CREATE, ALTER or
    /// DO, since nothing here tells which END closes it: a value behind it in
    /// the same text is then masked rather than shown.
    private static func isWhole(_ tokens: [Token], driver: DriverID?) -> Bool {
        if tokens.first?.word == "DO" || driver == .postgres { return true }
        guard driver == nil else { return false }
        let hasLanguage = tokens.contains { $0.depth == 0 && $0.word == "LANGUAGE" }
        for index in tokens.indices.dropFirst() where tokens[index].depth == 0 {
            // From here on `AS 'x'` names a column.
            if let word = tokens[index].word, ["BEGIN", "SELECT"].contains(word) { return false }
            // `EXECUTE AS 'dbo'` of SQL Server names an account.
            guard tokens[index - 1].word == "AS", index < 2 || !["EXEC", "EXECUTE"].contains(tokens[index - 2].word ?? "") else { continue }
            switch tokens[index].kind {
            case .dollarBody: return true
            case .string where hasLanguage: return true
            default: break
            }
        }
        return false
    }

    private static func created(by statement: SQLStatementTokens, in source: String) -> Routine? {
        for start in [0] + statement.transactSQLBoundaries {
            let head = statement.tokens[start...].prefix(mostOfAHead)
            // Most begin with another word, and a script has many.
            guard let first = code(head.prefix(1), in: source).first?.word, heads.contains(first) else { continue }
            if let routine = created(by: code(head, in: source), in: source) { return routine }
        }
        return nil
    }

    /// The first word of what creates a routine.
    static let heads = ["ALTER", "CREATE", "DO"]
    /// Enough for an account, options and a name in front of the parameters.
    private static let mostOfAHead = 40

    /// `CreatedObject` reads the head without its quotes and brackets, which
    /// are not the same on every engine.
    private static func created(by head: [Token], in source: String) -> Routine? {
        if head.first?.word == "DO" {
            guard head.count > 1 else { return nil }
            switch head[1].kind {
            case .string, .dollarBody: return Routine()
            default: return head[1].word == "LANGUAGE" ? Routine() : nil
            }
        }
        var words: [String] = [], isInBrackets = false
        for token in head {
            switch token.kind {
            // Where a bracket is no quote, `[Api Key]` is two words.
            case .punctuation("["):
                isInBrackets = true
                words.append("")
            case .punctuation("]"): isInBrackets = false
            case .word where isInBrackets, .quotedIdentifier where isInBrackets:
                words[words.count - 1] += oneWord(token, in: source, isName: true)
            case .word where token.word == "PACKAGE" && words.last != "=" && words.last != ".":
                // MariaDB keeps routines in packages
                // (https://mariadb.com/kb/en/create-package-body/).
                words.append("PROCEDURE")
            case .word, .quotedIdentifier: words.append(oneWord(token, in: source))
            case .punctuation(let sign): words.append(String(sign))
            default: words.append("x")
            }
        }
        guard let name = CreatedObject(words.joined(separator: " "), driver: nil)?.name,
              ["FUNCTION ", "PROCEDURE ", "TRIGGER ", "EVENT "].contains(where: { name.hasPrefix($0) })
        else { return nil }
        var routine = Routine()
        if name.hasPrefix("FUNCTION "), let last = name.split(whereSeparator: { $0 == "." || $0 == " " }).last {
            let isAboutOne = SecretNames.parts(of: last.unicodeScalars).dropLast().contains { verbs.contains($0) }
            routine.returnsSecret = !isAboutOne && SecretNames.namesSecret([last.unicodeScalars])
        }
        return routine
    }

    /// In the name of a function that says something about a secret or makes a
    /// new one, as `check_password`, `is_valid_token` or `generate_password`.
    private static let verbs: Set<String> = [
        "change", "check", "clear", "compare", "create", "decrypt", "delete", "disable", "enable", "encrypt", "expire", "generate", "has",
        "hash", "is", "make", "mask", "match", "matches", "needs", "new", "random", "refresh", "reset", "revoke", "set", "update", "valid",
        "validate", "verify",
    ]

    /// A name in quotes as a word that is none of SQL.
    private static func oneWord(_ token: Token, in source: String, isName: Bool = false) -> String {
        let text = token.text(in: source)
        guard isName || token.kind == .quotedIdentifier else {
            return text.unicodeScalars.first.map { $0 == "_" || $0.properties.isAlphabetic } == true ? text : "x"
        }
        var word = String.UnicodeScalarView()
        for scalar in SQLStatementClassifier.unquoted(text).unicodeScalars.prefix(longestName) {
            word.append(scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) ? scalar : "_")
        }
        return "_" + String(word) + "_"
    }

    private static let longestName = 128

    /// The tokens without the openers of executable comments, which stand
    /// between a name and its value.
    static func code(_ tokens: some Sequence<SQLToken>, in source: String) -> [Token] {
        tokens.compactMap { token in
            if case .executableComment = token.kind { return nil }
            return Token(token, in: source)
        }
    }

    // MARK: Ways to read a text

    /// `lexed`, what `driver` makes of `text`, and what a server makes of it
    /// that takes a backslash in front of a quote the other way.
    static func readings(of text: String, driver: DriverID?, beside lexed: [SQLLexResult]) -> [SQLLexResult] {
        guard let driver else {
            let isCertain = lexed.allSatisfy { $0.hazards.subtracting([.nonWordCharacter]).isEmpty }
            guard !isCertain else { return lexed }
            let others: [SQLLexResult] = [DriverID.mysql, .postgres, .sqlserver].flatMap { SQLLexer.readings(text, driver: $0).readings }
            return lexed + others + SQLLexer.readings(text, driver: .mysql, noBackslashEscapes: true).readings
        }
        var steps = 0
        guard lexed.contains(where: {
            $0.hazards.contains(.backslash) && SQLStatementClassifier.isAmbiguous($0, driver: driver, steps: &steps)
        }) else { return lexed }
        switch driver {
        case .mysql: return lexed + SQLLexer.readings(text, driver: driver, noBackslashEscapes: true).readings
        // The only rules by which a backslash escapes in every literal.
        case .postgres: return lexed + [SQLLexer.lex(text, driver: .mysql)]
        default: return lexed
        }
    }

    /// False when `text` or the body in it has a quote or a comment that never
    /// closes, however it is read.
    static func closesEveryQuote(_ text: String, driver: DriverID?) -> Bool {
        readings(of: text, driver: driver, beside: SQLLexer.readings(text, driver: driver).readings).contains { lexed in
            guard !lexed.hazards.contains(.unterminated) else { return false }
            return lexed.statements.allSatisfy { statement in
                let part = RoutineSecrets(code(statement.tokens, in: text), in: text)
                // Another language has other quotes, and is read as words too.
                guard part.isSQL, case .text(let index)? = part.body else { return true }
                let bodies = part.parts(at: index, isBody: true)
                return bodies.isEmpty || bodies.contains { body in
                    let lexed = SQLLexer.lex(body.text, driver: .postgres)
                    return readings(of: body.text, driver: .postgres, beside: [lexed]).contains { !$0.hazards.contains(.unterminated) }
                }
            }
        }
    }

    // MARK: Results

    /// Between the quotes of each value in one statement of a routine, in no
    /// order. Two can overlap.
    static func ranges(_ tokens: [Token], in source: String, of routine: Routine) -> [Range<String.Index>] {
        var secrets = RoutineSecrets(tokens, in: source, of: routine)
        return secrets.collect()
    }

    /// The place of the literal that holds the body, where the body is in SQL or
    /// PL/pgSQL.
    static func sqlBody(_ tokens: [Token], in source: String) -> Int? {
        let secrets = RoutineSecrets(tokens, in: source)
        guard secrets.isSQL, case .text(let index)? = secrets.body else { return nil }
        return index
    }

    /// `found` without the code between two texts of a body.
    ///
    /// Whoever reads the words of a body cannot tell the quote that closes
    /// `'password'` from one that opens a literal, and takes the code behind it
    /// for the value. It can be the value: in `'… PASSWORD 'x' LOGIN'` the quotes
    /// inside the text are not doubled. So a range is left out only where
    /// `isCode` knows each of its words, and its statements behind the first one
    /// only where `isCode(statements:)` knows them. A body that can be read in
    /// two ways keeps all of them.
    /// - Parameters:
    ///   - found: In order, and none overlaps another.
    ///   - quote: What stands around the body, and twice in it for once.
    /// - Returns: The ranges that stay, and the words that a server can name by
    ///   themselves from those it reads as code.
    static func values(
        among found: [Range<String.Index>], inBody range: Range<String.Index>, quote: UInt8?, of source: String
    ) -> (ranges: [Range<String.Index>], words: [Range<String.Index>]) {
        // A mask outside quotes would make the body one that can be read in two
        // ways, and a text that was masked before has them.
        let body = Part(range, of: source, quote: quote), lexed = SQLLexer.lex(body.text, driver: .postgres)
        var steps = 0
        guard !SQLStatementClassifier.isAmbiguous(lexed, driver: .postgres, steps: &steps),
              quote == nil || !lexed.hazards.contains(.backslash)
        else { return (found, []) }
        let read = lexed.statements.flatMap(\.tokens)
        let tokens = zip(read, body.inSource(read.map(\.range), source)).map { token, range in
            Token(SQLToken(kind: token.kind, range: range, depth: token.depth), in: source)
        }
        var ranges: [Range<String.Index>] = [], words: [Range<String.Index>] = [], next = 0
        let settings = settingNames(in: tokens)
        func add(_ value: Range<String.Index>) {
            ranges.append(value)
            // PL/pgSQL has each statement parsed before the first one runs
            // (`check_sql_expr` in
            // https://github.com/postgres/postgres/blob/REL_16_STABLE/src/pl/plpgsql/src/pl_gram.y),
            // so the server can name a word of any.
            words += SQLSecretRedactor.words(in: value, of: source).filter { !isWordOfCode(source.utf8[$0]) && !settings.contains($0.lowerBound) }
        }
        for place in found {
            while next < tokens.count, tokens[next].range.upperBound < place.lowerBound { next += 1 }
            guard next < tokens.count, tokens[next].kind == .string else {
                ranges.append(place)
                continue
            }
            guard tokens[next].range.upperBound == place.lowerBound else {
                if quote == nil, place.upperBound == source.utf8.index(before: tokens[next].range.upperBound),
                   let end = UndoubledQuotes.end(of: tokens[next], in: source) {
                    add(place.lowerBound..<min(end, range.upperBound))
                } else {
                    ranges.append(place)
                }
                continue
            }
            var end = next + 1
            while end < tokens.count, tokens[end].range.upperBound <= place.upperBound { end += 1 }
            hidden(in: place, behind: tokens[next], tokens[(next + 1)..<end], isLast: place.upperBound == range.upperBound, of: source)
                .forEach(add)
        }
        return (ranges, words)
    }

    /// Where the parts of the names stand that SET gives a value to. A message
    /// about such a value says which setting it is for.
    private static func settingNames(in tokens: [Token]) -> Set<String.Index> {
        var names: Set<String.Index> = []
        for index in tokens.indices where tokens[index].word == "SET" {
            var next = index + 1, parts: [String.Index] = []
            if next < tokens.count, tokens[next].word == "LOCAL" || tokens[next].word == "SESSION" { next += 1 }
            while next < tokens.count, tokens[next].word != nil, parts.count < mostQualifiers {
                parts.append(tokens[next].range.lowerBound)
                next += 1
                guard next + 1 < tokens.count, tokens[next].kind == .punctuation(".") else { break }
                next += 1
            }
            if next < tokens.count, tokens[next].word == "TO" || tokens[next].kind == .punctuation("=") { names.formUnion(parts) }
        }
        return names
    }

    /// What of `range`, which starts behind the literal `text` and has `tokens`
    /// in it, can be a value: nothing, all of it, or its first statement and the
    /// values in the others.
    private static func hidden(
        in range: Range<String.Index>, behind text: Token, _ tokens: ArraySlice<Token>, isLast: Bool, of source: String
    ) -> [Range<String.Index>] {
        guard !isCode(range, behind: text, tokens, isLast: isLast, in: source) else { return [] }
        let scalars = source.unicodeScalars, start = tokens.startIndex
        func isSign(_ index: Int, _ sign: Unicode.Scalar) -> Bool { tokens.indices.contains(index) && tokens[index].kind == .punctuation(sign) }
        func isBlank(from start: String.Index, to end: String.Index) -> Bool { start <= end && scalars[start..<end].allSatisfy(\.properties.isWhitespace) }
        let isMasked = scalars[range].starts(with: SQLSecretRedactor.mask.unicodeScalars)
        // The comma of `concat('… PASSWORD ', quote_literal(p_pwd))`.
        let isNext = isSign(start, ",") && tokens[start].range.upperBound < range.upperBound
            && scalars[tokens[start].range.upperBound].properties.isWhitespace
        let isJoined = isNext || (isSign(start, "|") && isSign(start + 1, "|"))
        let isBehindWord = scalars[text.range].dropLast().last.map(SQLSecretRedactor.continuesWord) == true
            && scalars[range].first.map { $0.properties.isWhitespace || openingSigns.contains($0) } == true
        guard isMasked || isJoined || isBehindWord,
              let end = tokens.indices.first(where: { index in
                  let behind = tokens[index].range.upperBound
                  if isSign(index, ";") { return behind == range.upperBound || scalars[behind].properties.isWhitespace }
                  return tokens[index].word == "THEN" && isBlank(from: scalars.index(before: tokens[index].range.lowerBound), to: tokens[index].range.lowerBound)
              }),
              isCode(statements: tokens[end...], to: range.upperBound, isLast: isLast, in: source)
        else { return [range] }
        // A comment in front of it is hidden with the first statement.
        let last = end > start ? tokens[end - 1].range.upperBound : range.lowerBound, sign = tokens[end].range.lowerBound
        let first = range.lowerBound..<(isBlank(from: last, to: sign) ? last : sign)
        let isKnown = first.isEmpty || isCode(first, behind: text, tokens[..<end], isLast: true, in: source)
        // `N'` and `U&'` begin the next literal.
        var statements = tokens[end...], place = range.upperBound
        while let last = statements.last, last.range.upperBound == place, last.kind == .punctuation("&") || ["B", "N", "U", "X"].contains(last.word) {
            place = last.range.lowerBound
            statements.removeLast()
        }
        return (isKnown ? [] : [first]) + values(inStatements: statements, to: place, of: source)
    }

    /// Whether each statement of `tokens` begins as one of PL/pgSQL and none of
    /// them ends in a word that touches the quote at `end`. The rest of a value
    /// with a `;` in it does not look like that.
    private static func isCode(statements tokens: ArraySlice<Token>, to end: String.Index, isLast: Bool, in source: String) -> Bool {
        if !isLast, let last = tokens.last, last.range.upperBound == end, last.kind == .number || last.word.map(SecretWords.isLiteralPrefix) == false {
            return false
        }
        var isBeginning = true
        for index in tokens.indices {
            let word = tokens[index].word
            if case .dollarBody = tokens[index].kind { return false }
            if tokens[index].kind == .punctuation(";") {
                isBeginning = true
            } else if isBeginning, !blockWords.contains(word ?? "") {
                guard word.map(statementWords.contains) == true || assignedValue(in: tokens, at: index) != nil else { return false }
                isBeginning = false
            }
        }
        return true
    }

    /// Where the value of the assignment starts whose name is at `start`.
    private static func assignedValue(in tokens: ArraySlice<Token>, at start: Int) -> Int? {
        func isSign(_ index: Int, _ sign: Unicode.Scalar) -> Bool { index < tokens.endIndex && tokens[index].kind == .punctuation(sign) }
        var index = start
        while index < tokens.endIndex, tokens[index].word != nil || tokens[index].kind == .quotedIdentifier {
            index += 1
            // `v_list[i] := …`.
            if isSign(index, "["), let close = tokens[index...].prefix(mostInBrackets).firstIndex(where: { $0.kind == .punctuation("]") }) {
                index = close + 1
            }
            if isSign(index, ":"), isSign(index + 1, "=") { return index + 2 }
            if isSign(index, "="), !isSign(index + 1, ">") { return index + 1 }
            guard isSign(index, ".") else { return nil }
            index += 1
        }
        return nil
    }

    private static let mostInBrackets = 8

    /// In code behind a text that ends in a password: what of its statements can
    /// be a value, and its comments.
    private static func values(
        inStatements tokens: ArraySlice<Token>, to end: String.Index, of source: String
    ) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = [], start = tokens.startIndex, cases = 0
        for index in tokens.indices {
            let word = tokens[index].word, isEnd = tokens[index].kind == .punctuation(";")
            if isEnd {
                cases = 0
            } else if word == "CASE" {
                // One that begins a statement has statements in it.
                if index > start { cases += 1 }
            } else if word == "END" {
                cases = max(cases - 1, 0)
            }
            // THEN and ELSE of any other have a value behind them.
            guard isEnd || (cases == 0 && blockWords.contains(word ?? "")) else { continue }
            // `END LOOP a`. Behind the END of a CASE a LOOP begins its statements.
            if word == "LOOP", index == start + 1, tokens[start].word == "END" { continue }
            found += values(inStatement: tokens[start..<index], to: tokens[index].range.lowerBound, isLast: false, of: source)
            start = index + 1
        }
        found += values(inStatement: tokens[start...], to: end, isLast: true, of: source)
        for (index, token) in zip(tokens.indices, tokens) {
            let behind = token.range.upperBound, next = index + 1 < tokens.endIndex ? tokens[index + 1].range.lowerBound : end
            guard behind < next else { continue }
            for line in source.utf8[behind..<next].split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) {
                func isAround(_ byte: UInt8) -> Bool { byte <= 0x20 || "-/*".utf8.contains(byte) }
                var comment = line.drop(while: isAround)
                while let last = comment.last, isAround(last) { comment.removeLast() }
                if !comment.isEmpty { found.append(comment.startIndex..<comment.endIndex) }
            }
        }
        return found
    }

    /// Of a statement that `BareWords` does not know, as one about an account, all
    /// but the word that says what it does.
    private static func values(
        inStatement tokens: ArraySlice<Token>, to end: String.Index, isLast: Bool, of source: String
    ) -> [Range<String.Index>] {
        guard !tokens.isEmpty else { return [] }
        let first = tokens[tokens.startIndex].word ?? ""
        let value = assignedValue(in: tokens, at: tokens.startIndex)
        let isKnown = value != nil || statementWords.contains(first) || (first == "DO" && tokens.dropFirst().first?.word == "NOTHING")
        if isKnown, isCode(tokens, isLast: isLast) { return BareWords.values(in: tokens, to: end, of: source) }
        let rest = tokens[(value ?? (knownWords.contains(first) ? tokens.startIndex + 1 : tokens.startIndex))...]
        guard let start = rest.first?.range.lowerBound, let last = rest.last?.range.upperBound else { return [] }
        return [start..<last]
    }

    /// Whether each parenthesis of `statement` closes, no word touches a number,
    /// as in `a(1b`, and nothing but an operator or a sign that ends a part
    /// touches a `)`, unlike in `a(1)b` and `a(1)!b`.
    /// - Parameter isLast: Whether a text goes on with it.
    private static func isCode(_ statement: ArraySlice<Token>, isLast: Bool) -> Bool {
        var open = 0, latest: Token?
        for (index, token) in zip(statement.indices, statement) {
            if let latest, latest.range.upperBound == token.range.lowerBound {
                if latest.kind == .number, token.word != nil { return false }
                if latest.kind == .punctuation(")"), goesOn(at: index, in: statement) { return false }
            }
            if token.kind == .punctuation("(") { open += 1 }
            if token.kind == .punctuation(")") { open = max(open - 1, 0) }
            latest = token
        }
        return isLast || open == 0
    }

    /// Whether what touches the `)` in front of `index` makes one value with it.
    /// `%` and `^` are operators there, as in `f(a)%2`.
    private static func goesOn(at index: Int, in statement: ArraySlice<Token>) -> Bool {
        switch statement[index].kind {
        case .word, .number, .quotedIdentifier, .punctuation("?"), .punctuation("@"), .punctuation("#"): return true
        case .punctuation("!"):
            guard index + 1 < statement.endIndex else { return true }
            return statement[index + 1].kind != .punctuation("=") && statement[index + 1].kind != .punctuation("~")
        default: return false
        }
    }

    /// Reads the words of one statement of PL/pgSQL.
    ///
    /// When it names a secret or gives a variable its value, each word can be
    /// that value, but for those that say what the statement does, and for a name
    /// that its place tells: of a table and its alias, of a column in a list or in
    /// front of a sign, and of a variable behind INTO. What is handed to a call
    /// stays as well, since PostgreSQL takes a word without quotes for a name
    /// there, but not what an argument with a name gets.
    private struct BareWords {
        /// `value` is a call as well, in which an argument with a name gets one.
        private enum Group { case call, value, columns, other }
        private enum Names { case tables, variables }

        private let tokens: ArraySlice<Token>
        private let end: String.Index
        private let source: String
        private var groups: [Group] = []
        /// How many of `groups` are calls.
        private var calls = 0
        /// Behind INSERT or UPDATE. There a secret is named by the column that
        /// gets it, and not by the variable it is taken from.
        private var isWrite = false
        /// Whether the next list has the columns of an INSERT.
        private var awaitsColumns = false
        /// Behind UPDATE, WHERE or ON, where a name in front of `=` is a column.
        private var hasColumns = false
        /// What the names that follow each other here belong to.
        private var names: Names?
        /// Behind the name of a secret or a sign, where another such name is a
        /// value.
        private var isBehindName = false
        private var namesSecret = false
        /// What is hidden when the statement names a secret.
        private var words: [Range<String.Index>] = []
        /// What is hidden in any case.
        private var found: [Range<String.Index>] = []
        /// Behind what was read last for a value.
        private var endOfWord: String.Index

        static func values(in tokens: ArraySlice<Token>, to end: String.Index, of source: String) -> [Range<String.Index>] {
            var statement = BareWords(tokens, to: end, of: source)
            statement.read()
            return statement.found + (statement.namesSecret ? statement.words : [])
        }

        private init(_ tokens: ArraySlice<Token>, to end: String.Index, of source: String) {
            self.tokens = tokens
            self.end = end
            self.source = source
            endOfWord = source.startIndex
        }

        private mutating func read() {
            var index = tokens.startIndex
            let isReturn = word(index) == "RETURN" && word(index + 1) != "QUERY"
            if let value = isReturn ? index + 1 : RoutineSecrets.assignedValue(in: tokens, at: index) {
                let name = tokens[index..<value].last(where: { $0.word != nil || $0.kind == .quotedIdentifier })
                // The values of a CASE stay, as in any other statement.
                let isCase = value < tokens.endIndex && tokens[value].word == "CASE"
                namesSecret = !isCase || name.map(isSecret) == true
                isBehindName = true
                index = value
            }
            while index < tokens.endIndex { index = read(at: index) }
        }

        /// - Returns: The index behind what was read.
        private mutating func read(at index: Int) -> Int {
            let token = tokens[index]
            if let written = maskedPart(of: token) {
                found.append(written)
                return index + 1
            }
            switch token.kind {
            case .word, .quotedIdentifier: return readName(at: index)
            case .number: hide(from: index)
            case .punctuation("("), .punctuation("["): open(at: index)
            case .punctuation(")"), .punctuation("]"):
                if let group = groups.popLast(), group == .call || group == .value { calls -= 1 }
            case .punctuation(","):
                if groups.last == .value { groups[groups.count - 1] = .call }
            case .punctuation(let sign):
                if isOperator(at: index) {
                    isBehindName = true
                } else if "!#%?@^".unicodeScalars.contains(sign), !touchesWord(index) {
                    hide(from: index)
                }
            default: break
            }
            if token.kind != .punctuation(",") { names = nil }
            return index + 1
        }

        /// Whether a word that stands here can be a value.
        private var takesValues: Bool { calls == 0 || groups.last == .value || groups.last == .other }

        private mutating func open(at index: Int) {
            let isList = tokens[index].kind == .punctuation("(") && calls == 0
            if isList, awaitsColumns || (isWrite && word(index - 1) == "SET") || ["AS", "RECURSIVE", "WITH"].contains(word(index - 2) ?? "") {
                awaitsColumns = false
                groups.append(.columns)
            } else if !takesValues || isCalled(index - 1) || (!isList && (isSign(index - 1, "]") || isSign(index - 1, ")"))) {
                calls += 1
                groups.append(.call)
            } else {
                groups.append(.other)
            }
        }

        private mutating func readName(at index: Int) -> Int {
            var last = index
            while isSign(last + 1, "."), isName(last + 2) { last += 2 }
            let next = last + 1
            if groups.last == .call, let value = argument(named: last) {
                groups[groups.count - 1] = .value
                return value
            }
            guard takesValues else { return next }
            if last == index, isKnownWord(index), let word = word(index) {
                readKeyword(word, at: index)
                return next
            }
            if isSign(next, "("), isCalled(last) { return next }
            let isColumn = groups.last == .columns, hasSign = isOperator(at: next), isOfSecret = isSecret(tokens[last])
            let isNamed = isOfSecret && calls == 0
            if isNamed, isWrite ? isColumn || hasSign : names != .tables { namesSecret = true }
            let isKnown = isColumn || names != nil || (hasSign && (isOfSecret || hasColumns)) || (isNamed && !isBehindName)
            if !isKnown { hide(from: index) }
            if isNamed { isBehindName = true }
            var behind = next
            if names == .tables {
                let alias = word(next) == "AS" ? next + 1 : next
                if isName(alias), !isKnownWord(alias) { behind = alias + 1 }
            }
            if !isSign(behind, ",") { names = nil }
            return behind
        }

        private mutating func readKeyword(_ word: String, at index: Int) {
            let before = self.word(index - 1)
            if isOperator(at: index) { isBehindName = true }
            switch word {
            case "ONLY", "STRICT": return
            case "INSERT":
                isWrite = true
                awaitsColumns = true
            case "UPDATE":
                isWrite = true
                hasColumns = true
            case "WHERE", "ON": hasColumns = true
            case "SELECT", "VALUES":
                awaitsColumns = false
                isBehindName = isBehindName || isWrite
            default: break
            }
            names = switch word {
            case "UPDATE", "JOIN": .tables
            case "FROM": before == "DISTINCT" ? nil : .tables
            case "INTO": before == "INSERT" || before == "MERGE" ? .tables : .variables
            default: nil
            }
        }

        /// Where the value of `f(p_token => x)` or `f(a := x)` starts.
        private func argument(named name: Int) -> Int? {
            let sign = name + 1
            if isSign(sign, ":"), isSign(sign + 1, "=") { return sign + 2 }
            guard isSign(sign, "="), isSecret(tokens[name]) else { return nil }
            return isSign(sign + 1, ">") ? sign + 2 : sign + 1
        }

        private mutating func hide(from index: Int) {
            let start = tokens[index].range.lowerBound
            guard takesValues, start >= endOfWord else { return }
            guard let written = value(from: index) else {
                // Signs that begin no value are not read again at each of them.
                endOfWord = source.utf8[start..<end].firstIndex { $0 <= 0x20 || "\"`".utf8.contains($0) || SecretWords.isWordByte($0) } ?? end
                return
            }
            if calls > 0 { found.append(written) } else { words.append(written) }
            endOfWord = written.upperBound
        }

        /// What starts at `index`, up to the next blank. A short number is a flag
        /// or a length.
        private func value(from index: Int) -> Range<String.Index>? {
            guard tokens[index].kind != .quotedIdentifier else { return inside(tokens[index]) }
            guard let value = SecretWords.bareValue(in: source.utf8[tokens[index].range.lowerBound..<end]) else { return nil }
            let written = source.utf8[value]
            return written.prefix(4).count <= 3 && written.allSatisfy { (0x30...0x39).contains($0) } ? nil : value
        }

        /// The mask, where `token` is nothing else, also in the quotes of a name.
        private func maskedPart(of token: Token) -> Range<String.Index>? {
            guard let range = token.kind == .quotedIdentifier ? inside(token) : token.range else { return nil }
            return source.unicodeScalars[range].elementsEqual(SQLSecretRedactor.mask.unicodeScalars) ? range : nil
        }

        private func inside(_ name: Token) -> Range<String.Index>? {
            let start = source.utf8.index(after: name.range.lowerBound), last = source.utf8.index(before: name.range.upperBound)
            return start < last ? start..<last : nil
        }

        private func isSecret(_ name: Token) -> Bool {
            let range = name.kind == .quotedIdentifier ? inside(name) ?? name.range : name.range
            return SecretNames.namesSecret([source.unicodeScalars[range]])
        }

        // MARK: Neighbours

        private func word(_ index: Int) -> String? { tokens.indices.contains(index) ? tokens[index].word : nil }

        private func isName(_ index: Int) -> Bool {
            tokens.indices.contains(index) && (tokens[index].word != nil || tokens[index].kind == .quotedIdentifier)
        }

        private func isSign(_ index: Int, _ sign: Unicode.Scalar) -> Bool {
            tokens.indices.contains(index) && tokens[index].kind == .punctuation(sign)
        }

        private func touchesWord(_ index: Int) -> Bool {
            isName(index - 1) && tokens[index - 1].range.upperBound == tokens[index].range.lowerBound
        }

        /// Whether a `(` behind the name at `index` calls it.
        private func isCalled(_ index: Int) -> Bool { isName(index) && !isKnownWord(index) }

        private func isKnownWord(_ index: Int) -> Bool { word(index).map(RoutineSecrets.knownWords.contains) == true }

        /// Whether what stands at `index` compares the name in front of it or
        /// gives it a value.
        private func isOperator(at index: Int) -> Bool {
            guard tokens.indices.contains(index) else { return false }
            switch tokens[index].kind {
            case .punctuation("="), .punctuation("<"), .punctuation(">"), .punctuation("~"): return true
            case .punctuation(":"): return isSign(index + 1, "=")
            case .punctuation("!"): return isSign(index + 1, "=") || isSign(index + 1, "~")
            case .word:
                let isNegated = word(index) == "NOT" || word(index) == "IS"
                let last = isNegated ? word(index + 1) == "NOT" ? index + 2 : index + 1 : index
                guard let comparison = word(last) else { return false }
                return RoutineSecrets.comparisons.contains(comparison) || comparison == "TO" || (isNegated && comparison == "DISTINCT")
            default: return false
            }
        }
    }

    /// Whether `range`, which starts behind the literal `text` and has `tokens`
    /// in it, is code and holds nothing that can be a value.
    /// - Parameter isLast: Whether the body ends with it, and no quote follows.
    private static func isCode(
        _ range: Range<String.Index>, behind text: Token, _ tokens: ArraySlice<Token>, isLast: Bool, in source: String
    ) -> Bool {
        let scalars = source.unicodeScalars
        func isSign(_ index: Int, _ sign: Unicode.Scalar) -> Bool { tokens.indices.contains(index) && tokens[index].kind == .punctuation(sign) }
        // More than blanks between two tokens is a comment.
        let gaps = zip([range.lowerBound] + tokens.map(\.range.upperBound), tokens.map(\.range.lowerBound) + [range.upperBound])
        guard gaps.allSatisfy({ $0 <= $1 && scalars[$0..<$1].allSatisfy(\.properties.isWhitespace) }) else { return false }
        // `'… PASSWORD ' || quote_literal(` has no word of its own in it.
        let start = tokens.startIndex
        if isSign(start, "|"), isSign(start + 1, "|"), tokens.dropFirst(2).allSatisfy({ token in
            token.kind == .punctuation("(") || token.word.map(quotingFunctions.contains) == true
        }) { return true }
        // Behind `'password'` the text says no more. Behind `'… PASSWORD '` and
        // `'… password='` it goes on with the value.
        guard scalars[text.range].dropLast().last.map(SQLSecretRedactor.continuesWord) == true else { return false }
        // The value touches the quote in front of it or the one behind it.
        guard let first = scalars[range].first, first.properties.isWhitespace || openingSigns.contains(first),
              isLast || tokens.last.map({ $0.word != nil && $0.range.upperBound == range.upperBound }) != true
        else { return false }
        return tokens.indices.allSatisfy { index in
            switch tokens[index].kind {
            case .punctuation(let sign):
                return openingSigns.contains(sign) || (index > start && "([=".unicodeScalars.contains(sign))
            case .word:
                if let word = tokens[index].word, wordsOfCode.contains(word) { return true }
                // A function that is called, and what gets a value. One that
                // touches the first sign can be the value with that sign.
                guard index > start, index > start + 1 || tokens[start].range.upperBound < tokens[index].range.lowerBound else { return false }
                return isSign(index + 1, "(") || (isSign(index + 1, ":") && isSign(index + 2, "="))
            default:
                return false
            }
        }
    }

    private static let quotingFunctions: Set<String> = ["QUOTE_LITERAL", "QUOTE_NULLABLE"]
    /// What can stand behind a text that ends.
    private static let openingSigns: Set<Unicode.Scalar> = [",", ")", ";", "|", ":", "]"]
    /// Words of PL/pgSQL that are no value. Any other can be one: in
    /// `f('password', x)` it lacks its quotes. SET is not among them, since it
    /// takes a value without quotes.
    private static let wordsOfCode: Set<String> = [
        "AND", "BEGIN", "ELSE", "ELSIF", "END", "EXECUTE", "IF", "LOOP", "NEW", "NULL", "OLD", "OR", "PERFORM", "RAISE", "RETURN", "SELECT",
        "THEN", "WHEN",
    ]

    private static func isWordOfCode(_ word: Substring.UTF8View) -> Bool {
        word.count <= longestWordOfCode && wordsOfCode.contains(String(decoding: word, as: UTF8.self).uppercased())
    }

    private static let longestWordOfCode = 7

    /// Words that begin a statement of PL/pgSQL. SET and what changes an account
    /// or reads a file are not among them, since they take a value without quotes.
    private static let statementWords: Set<String> = [
        "ANALYZE", "ASSERT", "CALL", "CASE", "CLOSE", "COMMIT", "CONTINUE", "DELETE", "DROP", "ELSIF", "END", "EXCEPTION", "EXECUTE", "EXIT",
        "FETCH", "FOR", "FOREACH", "GET", "IF", "INSERT", "LOCK", "MERGE", "MOVE", "NOTIFY", "NULL", "OPEN", "PERFORM", "RAISE", "REFRESH", "REINDEX",
        "RESET", "RETURN", "ROLLBACK", "SELECT", "TRUNCATE", "UPDATE", "WHEN", "WHILE", "WITH",
    ]
    /// Words with a statement behind them.
    private static let blockWords: Set<String> = ["BEGIN", "ELSE", "LOOP", "THEN"]
    /// What says what a statement of PL/pgSQL does, and is neither a name nor a
    /// value in it. A `(` behind one of these calls nothing. LEFT and RIGHT are
    /// taken for the parts of a join, so what they are handed is hidden.
    private static let knownWords = wordsOfCode.union(statementWords).union(blockWords).union([
        "ALL", "ALTER", "ANY", "ARRAY", "AS", "ASC", "BETWEEN", "BY", "CONFLICT", "CREATE", "CROSS", "DEFAULT", "DESC", "DISTINCT", "DO", "ESCAPE",
        "EXCEPT", "EXISTS", "FALSE", "FROM", "FULL", "GRANT", "GROUP", "HAVING", "ILIKE", "IN", "INNER", "INTERSECT", "INTO", "IS",
        "JOIN", "LATERAL", "LEFT", "LIKE", "LIMIT", "MATCHED", "NEXT", "NOT", "NOTHING", "OFFSET", "ON", "ONLY", "ORDER", "OUTER", "QUERY",
        "RETURNING", "RIGHT", "ROW", "SET", "SIMILAR", "SOME", "STRICT", "TABLE", "TO", "TRUE", "UNION", "USING", "VALUES", "WHERE",
    ])

    /// `ranges` for the statements of `lexed`, whose `routines` were asked for,
    /// and for the comments around them.
    static func ranges(in lexed: SQLLexResult, of routines: [Routine?], isRoutine: Bool) -> [Range<String.Index>] {
        zip(lexed.statements, routines).flatMap { statement, routine in
            routine.map { ranges(code(statement.tokens, in: lexed.text), in: lexed.text, of: $0) } ?? []
        } + comments(in: lexed, of: routines, isRoutine: isRoutine)
    }

    /// What the comments of `lexed` say of secrets. Those in front of a routine
    /// belong to it.
    static func comments(in lexed: SQLLexResult, of routines: [Routine?], isRoutine: Bool) -> [Range<String.Index>] {
        let text = lexed.text
        if lexed.statements.isEmpty {
            return isRoutine ? comments(between: [], in: text, over: text.startIndex..<text.endIndex, of: Routine()) : []
        }
        var found: [Range<String.Index>] = [], next = 0
        while next < routines.endIndex {
            let first = next
            let end = routines[first...].firstIndex { $0?.first != routines[first]?.first } ?? routines.endIndex
            next = end
            // Behind a whole routine can stand other statements.
            guard let routine = routines[first] else { continue }
            let start = first > 0 ? lexed.statements[first - 1].tokens.last?.range.upperBound : nil
            let last = end < routines.endIndex ? lexed.statements[end - 1].tokens.last?.range.upperBound : nil
            let tokens = lexed.statements[first..<end].flatMap(\.tokens).map(\.range)
            found += comments(between: tokens, in: text, over: (start ?? text.startIndex)..<(last ?? text.endIndex), of: routine)
        }
        return found
    }

    static func comments(
        between tokens: [Range<String.Index>], in source: String, over whole: Range<String.Index>, of routine: Routine
    ) -> [Range<String.Index>] {
        SQLSecretRedactor.gaps(between: tokens, in: source, over: whole).flatMap { gap in
            let part = Part(gap, of: source)
            return part.inSource(words(of: part.text), source) + codeInComment(gap, of: source, routine)
        }
    }

    /// `-- IF p_token <> 'x' THEN`. Each line is read by itself, so that an
    /// apostrophe opens nothing behind it.
    private static func codeInComment(
        _ gap: Range<String.Index>, of source: String, _ routine: Routine
    ) -> [Range<String.Index>] {
        source.utf8[gap].split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }).flatMap { line -> [Range<String.Index>] in
            guard line.contains(0x27) else { return [] }
            let code = line.drop { "-/*#! \t".utf8.contains($0) }
            let part = Part(code.startIndex..<code.endIndex, of: source)
            return part.inSource(nested(SQLLexer.lex(part.text, driver: nil), of: routine, nesting: 1, takesQuotedNames: false), source)
        }
    }

    private mutating func collect() -> [Range<String.Index>] {
        // First the body, which tells the keys among the parameters.
        if case .text(let index)? = body { readBody(at: index) }
        if returnsRows, let select = tokens.indices.first(where: { tokens[$0].word == "SELECT" && tokens[$0].depth == 0 }) {
            readReturnedRow(from: select + 1)
        }
        for index in tokens.indices {
            switch tokens[index].kind {
            case .word:
                readName(at: index)
                readKeyword(at: index)
            case .quotedIdentifier:
                readName(at: index)
                readCall(at: index)
                // A text of MySQL, when the engine is not known. A name has no
                // sign that gives a value.
                if source.utf8[tokens[index].range].contains(UInt8(ascii: "=")) { readText(at: index) }
            case .string:
                guard !isBody(at: index) else { continue }
                readText(at: index)
                readPair(at: index)
            case .dollarBody:
                if !isBody(at: index) { readText(at: index) }
            default:
                break
            }
        }
        readExpressions()
        return found.filter { !$0.isEmpty }
    }

    /// The literals in what `mark` was given.
    private mutating func readExpressions() {
        var open = 0, asides: [(open: Int, end: Int)] = []
        for index in tokens.indices {
            open += expressions[index]
            while let last = asides.last, last.end <= index { asides.removeLast() }
            if groups.endOfAside[index] > index { asides.append((open, groups.endOfAside[index])) }
            guard open > (asides.last?.open ?? 0), tokens[index].word == nil, let (range, _) = literal(at: index) else { continue }
            if let end = UndoubledQuotes.end(of: tokens[index], in: source) {
                add(bare: range.lowerBound..<end)
            } else if !isQuotes(range), tokens[index].depth == 0 || !isFormat(range) {
                found.append(range)
            }
        }
    }

    /// A value that a server can take for code, of which it names one word.
    private mutating func add(bare value: Range<String.Index>) {
        found.append(value)
        found += SQLSecretRedactor.words(in: value, of: source)
        endOfBare = max(endOfBare, value.upperBound)
    }

    private func isFormat(_ range: Range<String.Index>) -> Bool {
        source.utf8[range].count <= 8 && Self.formats.contains(source[range].lowercased())
    }

    /// What `encode`, `digest` and `gen_salt` take beside a secret.
    private static let formats: Set<String> = [
        "base64", "bf", "escape", "hex", "md5", "sha1", "sha2_256", "sha2_512", "sha224", "sha256", "sha384", "sha512", "utf-8", "utf8",
    ]

    /// Quotes that a routine puts around a value itself, and the `%` of LIKE.
    private func isQuotes(_ range: Range<String.Index>) -> Bool { source.utf8[range].allSatisfy { "'\"`% ".utf8.contains($0) } }

    // MARK: Neighbours

    private func isPunctuation(_ index: Int, _ sign: Unicode.Scalar) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .punctuation(sign)
    }

    private func word(_ index: Int) -> String? { tokens.indices.contains(index) ? tokens[index].word : nil }

    private func touches(_ index: Int) -> Bool {
        tokens.indices.contains(index) && index > 0 && tokens[index - 1].range.upperBound == tokens[index].range.lowerBound
    }

    private func literal(at index: Int, acceptsQuotedName: Bool = false) -> (Range<String.Index>, Int)? {
        SQLSecretRedactor.literal(tokens, at: index, source: source, acceptsQuotedName: acceptsQuotedName)
    }

    private func isName(_ index: Int) -> Bool {
        word(index) != nil || (tokens.indices.contains(index) && tokens[index].kind == .quotedIdentifier)
    }

    /// The index behind the casts, collations and, with `closing`, the closing
    /// parentheses at `start`.
    private func passed(_ start: Int, closing: Bool) -> Int { SQLSecretRedactor.passed(tokens, from: start, closing: closing) }

    /// Where the text that ends in front of `index` goes on.
    private func joined(behind index: Int) -> Int? {
        guard let next = SQLSecretRedactor.joined(tokens, at: index, commas: joiningCommas), next > index || literal(at: next) != nil else {
            return nil
        }
        return next
    }

    /// Whether a text stands in quotes among the tokens of `range`.
    private func holdsText(_ range: Range<Int>) -> Bool { groups.texts[range.upperBound] > groups.texts[range.lowerBound] }

    /// The items at `positions`, which rise, of the list that starts at `start`.
    private func items(from start: Int, _ positions: some Sequence<Int>) -> [(position: Int, range: Range<Int>)] {
        var items: [(position: Int, range: Range<Int>)] = [], start = start, position = 0
        for wanted in positions {
            while position < wanted {
                guard start < tokens.count, isPunctuation(groups.separator[start], ",") else { return items }
                start = groups.separator[start] + 1
                position += 1
            }
            guard start < tokens.count else { return items }
            items.append((wanted, start..<groups.separator[start]))
        }
        return items
    }

    // MARK: Names

    /// The index behind the name that ends at `index`. Where a bracket is no
    /// quote, `[Api Key]` is two words between two signs.
    private func behindName(at index: Int) -> Int { isPunctuation(index + 1, "]") ? index + 2 : index + 1 }

    /// The first index of the name that ends at `index`, with its qualifiers.
    private func startOfName(at index: Int) -> Int {
        var start = index
        func passBracket(closedAt close: Int) {
            guard isPunctuation(close, "]") else { return }
            var open = close - 1
            while open > 0, close - open <= Self.mostWordsInBrackets, word(open) != nil { open -= 1 }
            if isPunctuation(open, "[") { start = open }
        }
        passBracket(closedAt: index + 1)
        for _ in 0..<Self.mostQualifiers where start >= 2 && isPunctuation(start - 1, ".") {
            start -= 2
            passBracket(closedAt: start)
        }
        while start > 0, isPunctuation(start - 1, "@") { start -= 1 }
        return start
    }

    private static let mostWordsInBrackets = 4
    /// Server, database, schema and table.
    private static let mostQualifiers = 4

    /// Whether the last part of the name at `index` names a secret. `Api Key`
    /// and `app.api_key` in quotes are two words each.
    private mutating func namesSecret(at index: Int) -> Bool {
        let start = tokens[index].kind == .word && isPunctuation(index + 1, "]") ? startOfWords(endingAt: index) : index
        if start < index {
            return SecretNames.namesSecret((start...index).map { Substring(tokens[$0].text(in: source)).unicodeScalars })
        }
        let written = tokens[index].text(in: source)
        if !routine.keys.isEmpty, !isPunctuation(index - 1, "."), routine.keys.contains(plain(at: index)) { return true }
        if let answer = known[written] { return answer }
        let name = tokens[index].kind == .quotedIdentifier ? SQLStatementClassifier.unquoted(written) : written
        let words = Substring(name).unicodeScalars.split { $0 == "." || "@#:$".unicodeScalars.contains($0) || $0.properties.isWhitespace }
        // The phrase that a symmetric key is made from
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-symmetric-key-transact-sql).
        let answer = SecretNames.namesSecret(words) || tokens[index].word == "KEY_SOURCE"
        known[written] = answer
        return answer
    }

    /// The first of the words between a `[` and the word at `index`.
    private func startOfWords(endingAt index: Int) -> Int {
        var start = index
        while start > 0, index - start < Self.mostWordsInBrackets, word(start - 1) != nil { start -= 1 }
        return isPunctuation(start - 1, "[") ? start : index
    }

    /// The name at `index` in upper case, without its quotes and its `@`.
    private func plain(at index: Int) -> String {
        let written = tokens[index].text(in: source)
        let name = tokens[index].kind == .quotedIdentifier ? SQLStatementClassifier.unquoted(written) : written
        return name.drop { $0 == "@" }.uppercased()
    }

    private mutating func readName(at index: Int) {
        let behind = behindName(at: index)
        // The part behind the period is the name, and `(` calls a function.
        guard !isPunctuation(behind, "."), !isPunctuation(behind, "("), namesSecret(at: index) else { return }
        var start = startOfName(at: index), end = behind
        // `EXEC @token = dbo.f 'x'`: the procedure gives the value.
        if let word = self.word(start - 1), ["EXEC", "EXECUTE"].contains(word) { return }
        if namesSetting(from: start, sign: behind) { readSetting(from: behind + 1) }
        // `CASE p_token WHEN 'x'` compares it with each value.
        if word(start - 1) == "CASE", word(behind) == "WHEN" { mark(caseAt: start - 1, behind: ["WHEN"]) }
        // `OPTIONS (user 'a', password 'x')`.
        if index < options, behind < tokens.count {
            let first = isPunctuation(behind, "=") && behind + 1 < tokens.count ? behind + 1 : behind
            if literal(at: behind) != nil {
                mark(expressionFrom: behind)
            } else if literal(at: first) == nil, tokens[first].range.lowerBound >= endOfBare,
                      let value = SecretWords.bareValue(in: source.utf8[tokens[first].range.lowerBound...]) {
                add(bare: value)
            }
        }
        // `ISNULL(@token, '') <> 'x'` compares the token.
        for _ in 0..<Self.mostPassed {
            let open = isPunctuation(start - 1, ",") ? groups.opener[start - 1] : start - 1
            guard isPunctuation(open, "("), let function = word(open - 1) else { break }
            // A length says nothing of what it is compared with.
            if Self.lengths.contains(function) { return }
            if Self.fallbacks.contains(function) {
                mark(open..<groups.behind[open])
            } else if open < start - 1 || !Self.forms.contains(function) {
                break
            }
            start = open - 1
            end = groups.behind[open]
        }
        if let value = operatorEnd(at: passed(end, closing: true)) {
            let isOrder = isPunctuation(value - 1, "=") && (isPunctuation(value - 2, "<") || isPunctuation(value - 2, ">"))
            mark(expressionFrom: value, takesNumbers: !isOrder)
        } else if let value = declaredValue(from: behind) {
            mark(expressionFrom: value)
        }
        readValue(before: start)
    }

    /// Whether the name at `start` is that of a setting that gets a value, as in
    /// `SET LOCAL app.api_key TO x`, which PostgreSQL takes without quotes
    /// (https://www.postgresql.org/docs/current/sql-set.html). In front of `=`
    /// it can be a column or a variable, and then the word behind is a name.
    private func namesSetting(from start: Int, sign: Int) -> Bool {
        let verb = ["LOCAL", "SESSION"].contains(word(start - 1) ?? "") ? start - 2 : start - 1
        guard word(verb) == "SET" else { return false }
        if word(sign) == "TO" { return true }
        let isVariable = source.utf8[tokens[start].range].first == UInt8(ascii: "@")
        return isPunctuation(sign, "=") && changesSettings && update.set == nil && !isVariable
    }

    /// The values of a setting from `start` on, as `'x', y z`. In the head of a
    /// function another part of it can follow, and elsewhere another SET.
    private mutating func readSetting(from start: Int) {
        // In `SET a TO x, SET b TO y` the value of the first goes on to the end.
        guard start >= endOfSetting else { return }
        let isHead = tokens.first?.word == "CREATE"
        var item = start
        while item < tokens.count {
            var end = item
            while end < tokens.count, !isPunctuation(end, ";"), !isHead || end == item || touches(end) {
                // One that touches both sides is a part of the value.
                if isPunctuation(end, ","), end == item || !touches(end) || !touches(end + 1) { break }
                if end > item, word(end) == "SET", !touches(end) { break }
                end += 1
            }
            if end > item { readSetting(item..<end) }
            if end > item + 1, literal(at: item) == nil { endOfSetting = end }
            guard isPunctuation(end, ",") else { return }
            item = end + 1
        }
    }

    private mutating func readSetting(_ value: Range<Int>) {
        if literal(at: value.lowerBound) != nil {
            mark(value)
        } else if value.count > 1 {
            add(bare: tokens[value.lowerBound].range.lowerBound..<tokens[value.upperBound - 1].range.upperBound)
        } else if let word = self.word(value.lowerBound) {
            if !SecretWords.noValues.contains(word) { add(bare: tokens[value.lowerBound].range) }
        } else if tokens[value.lowerBound].kind == .number {
            mark(operand: value)
        } else if let (range, _) = literal(at: value.lowerBound, acceptsQuotedName: true) {
            found.append(range)
        }
    }

    private static let lengths: Set<String> = [
        "BIT_LENGTH", "CHARACTER_LENGTH", "CHAR_LENGTH", "DATALENGTH", "LEN", "LENGTH", "OCTET_LENGTH",
    ]
    /// Functions that give one of their arguments, or compare them.
    private static let fallbacks: Set<String> = ["COALESCE", "IFNULL", "ISNULL", "NULLIF", "NVL", "STRCMP"]
    /// Functions that give their first argument, or a part of it, in another form.
    private static let forms: Set<String> = [
        "CAST", "DIGEST", "ENCODE", "LEFT", "LOWER", "LTRIM", "MD5", "RIGHT", "RTRIM", "SHA1", "SHA2", "SUBSTR", "SUBSTRING", "TRIM", "UPPER",
    ]

    /// `'x' = p_token`, `SELECT 'x' INTO v_token` and `'x' AS token`.
    private mutating func readValue(before start: Int) {
        var last = start - 1
        // By its place in the list.
        if receivers.contains(start) { return }
        if word(last) == "INTO" || word(last) == "AS" {
            // `EXECUTE 'SELECT …' INTO v_token` runs the text.
            guard executed == nil || word(last) == "AS" else { return }
            last -= 1
        } else {
            guard isPunctuation(last, "=") || (isPunctuation(last, ">") && isPunctuation(last - 1, "<")) else { return }
            while last > 0, start - last <= 3, ["=", "<", ">", "!"].contains(where: { isPunctuation(last, $0) }) { last -= 1 }
        }
        for _ in 0..<Self.mostPassed where last >= 0 {
            if isPunctuation(last, ")") {
                let open = groups.opener[last]
                // What is looked up is no value.
                guard open < 0 || (word(open + 1) != "SELECT" && !Self.lookups.contains(word(open - 1) ?? "")) else { return }
                last -= 1
            } else if tokens[last].word != nil, isPunctuation(last - 1, ":"), isPunctuation(last - 2, ":") {
                last -= 3
            } else if tokens[last].word != nil, word(last - 1) != nil, isPunctuation(last - 2, ":"), isPunctuation(last - 3, ":") {
                last -= 4
            } else {
                if literal(at: last) != nil { mark(last..<last + 1) }
                return
            }
        }
    }

    /// Functions that read a setting by its name.
    fileprivate static let lookups: Set<String> = ["CURRENT_SETTING", "SESSION_CONTEXT"]

    // MARK: From a name to its value

    /// How many functions, parentheses and casts are passed on the way.
    private static let mostPassed = SecretWords.mostParentheses

    /// The index behind the operator at `index` that gives a value or compares
    /// with one, nil when there is none.
    private func operatorEnd(at index: Int) -> Int? {
        switch word(index) {
        case nil: break
        case "NOT": return Self.comparisons.contains(word(index + 1) ?? "") ? operatorEnd(at: index + 1) : nil
        case "IN": return isPunctuation(index + 1, "(") ? index + 1 : nil
        case "SIMILAR": return word(index + 1) == "TO" ? index + 2 : nil
        case "IS":
            let next = word(index + 1) == "NOT" ? index + 2 : index + 1
            return word(next) == "DISTINCT" ? next + 2 : next
        // `SET app.api_key TO 'x'`.
        case "TO": return index + 1
        case let word?: return Self.comparisons.contains(word) ? index + 1 : nil
        }
        var signs = "", end = index
        while end < tokens.count, signs.unicodeScalars.count < 3, case .punctuation(let sign) = tokens[end].kind,
              "=<>!:~*^+|".unicodeScalars.contains(sign), end == index || touches(end) {
            signs.unicodeScalars.append(sign)
            end += 1
        }
        return signs.contains("=") || signs.contains("~") || signs == "<>" ? end : nil
    }

    private static let comparisons: Set<String> = ["IN", "LIKE", "ILIKE", "SIMILAR", "REGEXP", "RLIKE", "GLOB"]

    /// Behind `=`, `:=` or DEFAULT of a declaration such as
    /// `v_token CONSTANT varchar(20) NOT NULL := 'x'`, whose name ends at
    /// `start`. Nil when a word stands there that belongs to no declaration.
    private func declaredValue(from start: Int) -> Int? {
        var index = start, hasType = false
        for _ in 0..<Self.mostOfADeclaration where index < tokens.count {
            switch tokens[index].kind {
            case .punctuation("["):
                hasType = true
                index = groups.behind[index]
            case .punctuation("("):
                // A length, or the values of an ENUM.
                guard index + 1 < tokens.count else { return nil }
                let isLength = tokens[index + 1].kind == .number || word(index + 1) == "MAX"
                guard isLength || tokens[index + 1].kind == .string else { return nil }
                index = groups.behind[index]
            case .punctuation("."), .punctuation("%"):
                index += 2
            case .quotedIdentifier:
                guard !hasType else { return nil }
                hasType = true
                index += 1
            case .word:
                let word = tokens[index].word ?? ""
                if word == "DEFAULT" { return index + 1 }
                if word == "CHARACTER", self.word(index + 1) == "SET" {
                    index += 3
                } else if ["COLLATE", "CHARSET", "CONSTRAINT"].contains(word) {
                    index += 2
                } else {
                    if !Self.partsOfADeclaration.contains(word) {
                        guard !hasType else { return nil }
                        hasType = true
                    }
                    index += 1
                }
            case .punctuation("="), .punctuation(":"):
                return operatorEnd(at: index)
            default:
                return nil
            }
        }
        return nil
    }

    private static let mostOfADeclaration = 24
    /// What stands in front of a type or behind its first word.
    private static let partsOfADeclaration: Set<String> = [
        "AS", "BINARY", "CHAR", "CHARACTER", "CONSTANT", "IN", "INOUT", "KEY", "LOCAL", "NOT", "NULL", "OUT", "OUTPUT", "PRECISION", "PRIMARY",
        "READONLY", "TIME", "UNIQUE", "UNSIGNED", "VARCHAR", "VARYING", "WITH", "WITHOUT", "ZONE",
    ]

    // MARK: Values

    private mutating func mark(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        expressions[range.lowerBound] += 1
        expressions[range.upperBound] -= 1
    }

    /// Every literal of the expression at `start`: of an operand and of those
    /// joined to it. It ends in front of anything else, so a statement behind
    /// it without a `;` stays.
    private mutating func mark(expressionFrom start: Int, takesNumbers: Bool = true) {
        var index = start
        while let end = operandEnd(from: index) {
            mark(operand: index..<end, takesNumbers: takesNumbers)
            index = passed(end, closing: false)
            if let next = SQLSecretRedactor.behindJoin(tokens, at: index) {
                index = next
            } else if literal(at: index) == nil {
                return
            }
        }
    }

    /// In the CASE at `start`, what stands behind each of `words`.
    private mutating func mark(caseAt start: Int, behind words: Set<String>) {
        let end = groups.behind[start]
        var index = start + 1, opened: Int?
        while index < end {
            if let word = self.word(index), ["WHEN", "THEN", "ELSE", "END"].contains(word) {
                if let opened { mark(opened..<index) }
                opened = words.contains(word) ? index + 1 : nil
            }
            index = groups.behind[index]
        }
        if let opened, opened < end { mark(opened..<end) }
    }

    private func isSign(_ index: Int) -> Bool { ["-", "+", "~", "!", "@", "#", ":", "$"].contains { isPunctuation(index, $0) } }

    private func operandEnd(from start: Int) -> Int? {
        var index = start
        while index - start < 4, isSign(index) { index += 1 }
        guard index < tokens.count else { return nil }
        switch tokens[index].kind {
        case .string, .dollarBody:
            return index + 1
        case .number:
            return touches(index + 1) && word(index + 1) != nil ? index + 2 : index + 1
        case .punctuation("("), .punctuation("["):
            index = groups.behind[index]
        case .punctuation("{"):
            // `{Encrypt N'x'}` of sp_setapprole.
            return (index..<min(index + 5, tokens.count)).first { isPunctuation($0, "}") }.map { $0 + 1 }
        case .punctuation("\u{2022}"):
            return bullets(at: index)
        case .word:
            if word(index) == "CASE" { return groups.behind[index] }
            if let (_, end) = literal(at: index) { return end }
            index += 1
            // `date '…'`.
            if index < tokens.count, tokens[index].kind == .string { return index + 1 }
        case .quotedIdentifier:
            index += 1
        default:
            return nil
        }
        // The rest of a name, a call or an element of an array.
        while index < tokens.count {
            if isPunctuation(index, ".") {
                index = min(index + 2, tokens.count)
            } else if isPunctuation(index, "(") || isPunctuation(index, "[") {
                index = groups.behind[index]
            } else {
                break
            }
        }
        return index
    }

    /// Behind the mask of a number, which stands without quotes.
    private func bullets(at start: Int) -> Int? {
        let end = start + SQLSecretRedactor.mask.unicodeScalars.count
        return end <= tokens.count && (start..<end).allSatisfy { isPunctuation($0, "\u{2022}") } ? end : nil
    }

    private mutating func mark(operand range: Range<Int>, takesNumbers: Bool = true) {
        let start = range.first { !isSign($0) } ?? range.lowerBound
        if word(start) == "CASE" {
            mark(caseAt: start, behind: ["THEN", "ELSE"])
            return
        }
        mark(range)
        switch tokens[start].kind {
        // A short number is a flag or a length.
        case .number where takesNumbers && range.upperBound == start + 1 && tokens[start].text(in: source).utf8.count > 3:
            found.append(tokens[start].range)
        case .punctuation("\u{2022}"):
            found.append(tokens[start].range.lowerBound..<tokens[range.upperBound - 1].range.upperBound)
        case .quotedIdentifier where takesQuotedNames && range.upperBound == start + 1:
            if let (range, _) = literal(at: start, acceptsQuotedName: true) { found.append(range) }
        default:
            break
        }
    }

    /// One of a list, whole. A CASE has what it compares beside its values.
    private mutating func mark(item: Range<Int>) {
        if word(item.lowerBound) != "CASE" { mark(item) }
        mark(expressionFrom: item.lowerBound)
    }

    // MARK: Statements

    private mutating func readKeyword(at index: Int) {
        guard let word = tokens[index].word else { return }
        readUpdate(word, at: index)
        switch word {
        case "DECLARE":
            readDeclaredNames(from: index + 1)
        case "INSERT":
            readInsert(from: index + 1)
        case "REPLACE" where !isPunctuation(index + 1, "("):
            readInsert(from: index + 1)
        case "SET" where isPunctuation(index + 1, "("):
            let columns = self.columns(in: index + 1), sign = groups.behind[index + 1]
            guard isPunctuation(sign, "=") else { return }
            let row = self.word(sign + 1) == "ROW" ? sign + 2 : sign + 1
            if isPunctuation(row, "(") { readRow(from: row + 1, of: columns, isList: true) }
        case "VALUES":
            readNamedValues(at: index)
        case "AS":
            readNamedQuery(at: index)
        case "SELECT", "FETCH":
            executed = nil
            // One in parentheses gives its values to the one around it.
            if !isPunctuation(index - 1, "(") { select = word == "SELECT" ? index : nil }
        case "INTO":
            readReceivers(at: index)
        case "COPY":
            isCopy = true
        case "WITH" where isCopy && isPunctuation(index + 1, "("):
            options = groups.behind[index + 1]
        case "UNION", "EXCEPT", "INTERSECT":
            let next = ["ALL", "DISTINCT"].contains(self.word(index + 1) ?? "") ? index + 2 : index + 1
            if self.word(next) == "SELECT" { readSelected(from: next + 1, of: selected) }
        case "EXEC", "EXECUTE":
            executed = (index, true)
            readArguments(from: index + 1)
        case "USING":
            readUsing(at: index)
        case "OPTIONS" where isPunctuation(index + 1, "("):
            options = groups.behind[index + 1]
        case "RETURN" where routine.returnsSecret:
            let next = self.word(index + 1) == "QUERY" ? index + 2 : index + 1
            if self.word(next) == "SELECT" {
                readReturnedRow(from: next + 1)
            } else if self.word(next) != "EXECUTE" {
                mark(expressionFrom: next)
            }
        default:
            readCall(at: index)
        }
    }

    /// `SELECT 'a', 'x' INTO v_name, v_token`, and the names in front of the
    /// values, as PostgreSQL takes them too
    /// (https://www.postgresql.org/docs/current/plpgsql-statements.html#PLPGSQL-STATEMENTS-SQL-ONEROW).
    private mutating func readReceivers(at index: Int) {
        guard let select, tokens[select].depth == tokens[index].depth, !["INSERT", "MERGE"].contains(word(index - 1) ?? "") else { return }
        self.select = nil
        let first = word(index + 1) == "STRICT" ? index + 2 : index + 1
        var columns = Columns(), behind = first
        for _ in 0..<Self.mostColumns {
            var last = behind
            while isPunctuation(last, "@") { last += 1 }
            while isName(last), isPunctuation(last + 1, ".") { last += 2 }
            guard isName(last) else { break }
            if namesSecret(at: last) { columns.secrets.insert(columns.count) }
            columns.count += 1
            behind = last + 1
            guard isPunctuation(behind, ",") else { break }
            behind += 1
        }
        guard columns.count > 1 else { return }
        receivers = first..<max(first, behind)
        guard !columns.secrets.isEmpty else { return }
        readRow(from: select + 1 == index ? behind : behindQuantity(select + 1), of: columns, isList: false)
    }

    /// The columns of the row that a function named for a secret returns.
    private mutating func readReturnedRow(from start: Int) {
        for item in items(from: behindQuantity(start), 0..<Self.mostArguments) { mark(expressionFrom: item.range.lowerBound) }
    }

    /// Behind DISTINCT or `TOP (1)` of a SELECT.
    private func behindQuantity(_ start: Int) -> Int {
        let index = ["ALL", "DISTINCT"].contains(word(start) ?? "") ? start + 1 : start
        guard word(index) == "TOP" else { return index }
        return isPunctuation(index + 1, "(") ? groups.behind[index + 1] : index + 2
    }

    private static let mostArguments = 64

    /// `DECLARE a, v_password varchar(20) DEFAULT 'x'` gives all of them one
    /// value (https://dev.mysql.com/doc/refman/8.4/en/declare-local-variable.html).
    private mutating func readDeclaredNames(from start: Int) {
        var index = start, isSecret = false
        for _ in 0..<Self.mostDeclared where isName(index) {
            isSecret = namesSecret(at: index) || isSecret
            guard isPunctuation(index + 1, ",") else { break }
            index += 2
        }
        if isSecret, index > start, let value = declaredValue(from: index + 1) { mark(expressionFrom: value) }
    }

    private static let mostDeclared = 64

    // MARK: Rows

    /// What the columns of a list say about the values below them.
    private struct Columns {
        var count = 0
        var secrets: Set<Int> = []
        /// Those of a table of settings that have the value.
        var values: [Int] = []
    }

    /// From the table to the columns, which decide about the values.
    private mutating func readInsert(from start: Int) {
        selected = Columns()
        rowsNameSecret = false
        var index = start
        for _ in 0..<Self.mostBeforeColumns where index < tokens.count {
            switch tokens[index].kind {
            case .punctuation("("):
                // `INSERT TOP (5) INTO t WITH (TABLOCK) (…)`.
                if ["WITH", "PARTITION", "TOP"].contains(word(index - 1) ?? "") {
                    index = groups.behind[index]
                    continue
                }
                readValues(from: groups.behind[index], of: columns(in: index))
                return
            case .word where ["VALUES", "VALUE", "SELECT", "SET", "DEFAULT", "EXEC", "EXECUTE"].contains(word(index) ?? ""):
                return
            case .word, .quotedIdentifier, .punctuation("."), .punctuation("@"), .punctuation("#"):
                index += 1
            case .punctuation("["):
                index = groups.behind[index]
            default:
                return
            }
        }
    }

    private static let mostBeforeColumns = 20
    /// `OUTPUT inserted.id INTO @ids` and `OVERRIDING SYSTEM VALUE`.
    private static let mostBeforeValues = 64
    /// More than any engine has.
    private static let mostColumns = 4_096

    private mutating func columns(in open: Int) -> Columns {
        var columns = Columns()
        for (position, item) in items(from: open + 1, 0..<min(Self.mostColumns, groups.behind[open] - open)) {
            columns.count = position + 1
            let last = isPunctuation(item.upperBound - 1, "]") ? item.upperBound - 2 : item.upperBound - 1
            guard item.contains(last), isName(last) else { continue }
            if namesSecret(at: last) { columns.secrets.insert(position) }
            if namesValue(at: last) { columns.values.append(position) }
        }
        return columns
    }

    /// `value`, `setting_value`: the column beside the name of a setting.
    private func namesValue(at index: Int) -> Bool {
        let last = plain(at: index).split(separator: "_").last ?? ""
        return ["CONTENT", "DATA", "SETTING", "V", "VAL", "VALUE"].contains(last)
    }

    private mutating func readValues(from start: Int, of columns: Columns) {
        var index = start
        for _ in 0..<Self.mostBeforeValues where index < tokens.count {
            switch word(index) {
            case "VALUES", "VALUE":
                readRows(from: index + 1, of: columns)
                return
            case "SELECT":
                selected = columns
                readSelected(from: index + 1, of: columns)
                return
            case "INSERT", "SET":
                return
            default:
                // `INSERT INTO t (a) (SELECT …)`, and no `WITH c AS (SELECT …)`.
                let isSource = isPunctuation(index, "(") && word(index - 1) != "AS" && ["SELECT", "VALUES"].contains(word(index + 1) ?? "")
                index = isSource ? index + 1 : groups.behind[index]
            }
        }
    }

    /// `(VALUES ('a', 'x')) AS s (name, api_key)`.
    private mutating func readNamedValues(at index: Int) {
        guard isPunctuation(index - 1, "(") else { return }
        var name = groups.behind[index - 1]
        if word(name) == "AS" { name += 1 }
        guard isName(name), isPunctuation(name + 1, "(") else { return }
        readRows(from: index + 1, of: columns(in: name + 1))
    }

    /// `WITH c (name, api_key) AS (VALUES ('a', 'x'))`, and the same with SELECT.
    private mutating func readNamedQuery(at index: Int) {
        guard isPunctuation(index - 1, ")"), isPunctuation(index + 1, "("), case let open = groups.opener[index - 1], open > 0, isName(open - 1)
        else { return }
        switch word(index + 2) {
        case "VALUES": readRows(from: index + 3, of: columns(in: open))
        case "SELECT": readSelected(from: index + 3, of: columns(in: open))
        default: break
        }
    }

    private mutating func readRows(from start: Int, of columns: Columns) {
        var index = start
        while index < tokens.count {
            if word(index) == "ROW" { index += 1 }
            guard isPunctuation(index, "(") else { break }
            readRow(from: index + 1, of: columns, isList: true)
            index = groups.behind[index]
            guard isPunctuation(index, ",") else { break }
            index += 1
        }
        rows = start..<index
    }

    private mutating func readSelected(from start: Int, of columns: Columns) {
        readRow(from: behindQuantity(start), of: columns, isList: false)
    }

    /// - Parameter isList: Whether a `)` ends the row, so that its last item is
    ///   nothing but the value.
    private mutating func readRow(from start: Int, of columns: Columns, isList: Bool) {
        let items = self.items(from: start, 0..<columns.count)
        for (position, item) in items where columns.secrets.contains(position) {
            if isList { mark(item: item) } else { mark(expressionFrom: item.lowerBound) }
        }
        let names = items.filter { item in
            guard let (_, end) = literal(at: item.range.lowerBound), passed(end, closing: false) == item.range.upperBound else { return false }
            return textNamesSecret(at: item.range.lowerBound)
        }.map(\.position)
        guard !names.isEmpty else { return }
        // `VALUES ('api_key', 'x')`: one column has the name, another the value.
        for position in Set(columns.values.isEmpty ? names.map { $0 + 1 } : columns.values).subtracting(names) where position < items.count {
            mark(expressionFrom: items[position].range.lowerBound)
            rowsNameSecret = true
        }
    }

    // MARK: A name and its value

    /// Whether the text at `index` is nothing but the name of a secret, as
    /// `'app.api_key'`, `'$.api_key'` or `'X-Api-Key'`.
    private func textNamesSecret(at index: Int) -> Bool {
        guard let (range, end) = literal(at: index), tokens[end - 1].kind == .string else { return false }
        let written = source.utf8[range].prefix(Self.longestText + 1)
        func isPart(_ byte: UInt8) -> Bool {
            (0x61...0x7A).contains(byte | 0x20) || (0x30...0x39).contains(byte) || byte == UInt8(ascii: "_")
        }
        guard (3...Self.longestText).contains(written.count), written.allSatisfy({ isPart($0) || ".$-{}\"@:".utf8.contains($0) }) else {
            return false
        }
        return SecretNames.namesSecret(written.split { !isPart($0) }.map { source[$0.startIndex..<$0.endIndex].unicodeScalars })
    }

    private static let longestText = 64

    /// `set_config('app.api_key', 'x')`, `JSON_OBJECT('api_key': 'x')`: a text
    /// that names a secret, and behind it the value.
    private mutating func readPair(at index: Int) {
        let start = touches(index) && word(index - 1).map(SecretWords.isLiteralPrefix) == true ? index - 1 : index
        let end = passed(index + 1, closing: false)
        if let settings = update.settings {
            let isListed = isPunctuation(start - 1, "(") && word(start - 2) == "IN"
            if isListed || isPunctuation(start - 1, "=") || isPunctuation(end, "=") || word(start - 1) == "LIKE", textNamesSecret(at: index) {
                markValues(of: settings)
                update = Update()
                return
            }
        }
        guard isPunctuation(end, ",") || isPunctuation(end, ":") else { return }
        var before = start - 1
        if isPunctuation(before, ">"), isPunctuation(before - 1, "=") {
            // `name => 'api_key'`.
            before = startOfName(at: before - 2) - 1
        } else if isPunctuation(before, "="), arguments.contains(index) {
            before = startOfName(at: before - 1) - 1
        }
        let isComma = isPunctuation(before, ",")
        guard isComma || isPunctuation(before, "(") || arguments.contains(index) else { return }
        if !arguments.contains(index) {
            let open = isComma ? groups.opener[before] : before
            // Rows whose columns are known are read by them.
            let isRow = isPunctuation(open - 1, ",") || ["VALUE", "VALUES", "ROW"].contains(word(open - 1) ?? "")
            guard isCall(open), !isRow || !rows.contains(open) else { return }
            // There every other argument is a name.
            let position = isComma ? groups.position[before] + 1 : 0
            if word(open - 1)?.hasSuffix("OBJECT") == true, isPunctuation(end, ","), position % 2 == 1 { return }
        }
        guard textNamesSecret(at: index) else { return }
        let value = behindArgumentName(end + 1)
        guard literal(at: value) == nil || !textNamesSecret(at: value) else { return }
        mark(expressionFrom: value)
        rowsNameSecret = true
    }

    /// Whether the `(` at `open` starts the arguments of a call or a row of
    /// VALUES, and no list of names.
    private func isCall(_ open: Int) -> Bool {
        guard open > 0, isPunctuation(open, "("), word(open - 2) != "INTO" else { return false }
        switch tokens[open - 1].kind {
        case .word: return !Self.lists.contains(tokens[open - 1].word ?? "")
        case .quotedIdentifier, .punctuation("]"): return true
        // The next row.
        case .punctuation(","): return isPunctuation(open - 2, ")")
        default: return false
        }
    }

    /// What has a parenthesis behind it without a pair of a name and a value.
    /// `format` is read by its text.
    private static let lists: Set<String> = [
        "ALL", "AND", "ANY", "AS", "BY", "CHECK", "CHOOSE", "COALESCE", "COLUMNPROPERTY", "CONCAT", "CONCAT_WS", "ELSE", "ELT", "ENUM", "FIELD",
        "FIND_IN_SET", "FORMAT", "GREATEST", "HAS_COLUMN_PRIVILEGE", "HAS_TABLE_PRIVILEGE", "IF", "IIF", "IN", "INSTR", "JSONB_EXTRACT_PATH",
        "JSONB_EXTRACT_PATH_TEXT", "JSON_EXTRACT", "JSON_EXTRACT_PATH", "JSON_EXTRACT_PATH_TEXT", "LEAST", "LOCATE", "NOT", "NULLIF", "ON", "OR",
        "PG_NOTIFY", "POSITION", "REGEXP_REPLACE", "REPLACE", "RETURN", "SELECT", "SET", "SOME", "THEN", "TRANSLATE", "WHEN", "WHERE",
    ]

    /// Behind `value =>` or `@value =` at `start`.
    private func behindArgumentName(_ start: Int) -> Int {
        var name = start
        while name < start + 2, isPunctuation(name, "@") { name += 1 }
        guard isName(name), isPunctuation(name + 1, "="), let value = operatorEnd(at: name + 1) else { return start }
        return value
    }

    /// The arguments of `EXEC dbo.p N'api_key', @value = N'x'`.
    private mutating func readArguments(from start: Int) {
        var index = start
        while isPunctuation(index, "@") { index += 1 }
        // `EXEC @code = dbo.p`.
        if isName(index), isPunctuation(index + 1, "=") { index += 2 }
        while isName(index), isPunctuation(index + 1, ".") { index += 2 }
        guard isName(index), !isPunctuation(index + 1, "(") else { return }
        index += 1
        let first = index
        for _ in 0..<Self.mostArguments {
            guard let end = operandEnd(from: behindArgumentName(index)) else { return }
            arguments = first..<end
            let next = passed(end, closing: false)
            guard isPunctuation(next, ",") else { return }
            index = next + 1
        }
    }

    /// The assignments of an UPDATE, and its condition.
    private struct Update {
        var isOpen = false
        /// Behind SET, and how deep it stands.
        var set: (start: Int, depth: Int)?
        /// From SET to WHERE, once the condition is being read.
        var settings: Range<Int>?
    }

    /// `UPDATE settings SET value = 'x' WHERE name = 'api_key'`.
    private mutating func readUpdate(_ word: String, at index: Int) {
        switch word {
        case "UPDATE":
            // `ON CONFLICT … DO UPDATE SET value = 'x'` behind such a row.
            if rowsNameSecret, ["DO", "KEY"].contains(self.word(index - 1) ?? "") {
                rowsNameSecret = false
                markValues(of: (self.word(index + 1) == "SET" ? index + 2 : index + 1)..<tokens.count)
            }
            update = Update(isOpen: true)
        case "SET":
            update = update.isOpen ? Update(set: (index + 1, tokens[index].depth)) : Update()
        case "WHERE":
            if let set = update.set, set.depth == tokens[index].depth { update = Update(settings: set.start..<index) }
        case "SELECT":
            // One in parentheses is a part of it.
            if !isPunctuation(index - 1, "(") { update = Update() }
        // The function of MySQL gives a value.
        case "IF" where ["=", ",", "("].contains(where: { isPunctuation(index - 1, $0) }): break
        case "BEGIN", "DECLARE", "DELETE", "EXEC", "EXECUTE", "IF", "INSERT", "MERGE", "PRINT", "RETURN", "WHILE":
            update = Update()
        default:
            break
        }
    }

    /// What the assignments in `range` give to the column of the value, and to
    /// each column when none has such a name.
    private mutating func markValues(of range: Range<Int>) {
        var start = range.lowerBound, assigned: [(isValue: Bool, start: Int)] = []
        for _ in 0..<Self.mostColumns where start < range.upperBound {
            if let sign = (start..<min(start + 8, range.upperBound)).first(where: { isPunctuation($0, "=") }), sign > start {
                let name = isPunctuation(sign - 1, "]") ? sign - 2 : sign - 1
                assigned.append((isName(name) && namesValue(at: name), sign + 1))
            }
            guard isPunctuation(groups.separator[start], ",") else { break }
            start = groups.separator[start] + 1
        }
        let hasValue = assigned.contains { $0.isValue }
        for item in assigned where item.isValue || !hasValue { mark(expressionFrom: item.start) }
    }

    // MARK: Calls

    /// The names that `tokens`, one statement, hand to an encryption function
    /// for its key.
    private static func keys(of tokens: [Token], in source: String) -> Set<String> {
        guard tokens.contains(where: { token in token.word.map { functions[$0] != nil || procedures[$0] != nil } ?? false }) else { return [] }
        let secrets = RoutineSecrets(tokens, in: source)
        var keys: Set<String> = []
        for index in tokens.indices {
            guard let word = tokens[index].word else { continue }
            let isCall = secrets.isPunctuation(index + 1, "(")
            guard let positions = isCall ? functions[word] : procedures[word] else { continue }
            for (_, item) in secrets.items(from: isCall ? index + 2 : index + 1, positions) {
                let name = item.first { !secrets.isPunctuation($0, "@") } ?? item.lowerBound
                guard item.contains(name), secrets.isName(name), tokens[name].word != "NULL", secrets.passed(name + 1, closing: false) == item.upperBound
                else { continue }
                keys.insert(secrets.plain(at: name))
            }
        }
        return keys
    }

    private static func keys(in lexed: SQLLexResult) -> Set<String> {
        lexed.statements.reduce(into: []) { $0.formUnion(keys(of: code($1.tokens, in: lexed.text), in: lexed.text)) }
    }

    /// A password, phrase or key that the place among the arguments tells.
    private mutating func readCall(at index: Int) {
        let behind = behindName(at: index)
        let name = tokens[index].word ?? SQLStatementClassifier.unquoted(tokens[index].text(in: source)).uppercased()
        if isPunctuation(behind, "(") {
            if let places = Self.templates[name] { readFormat(in: behind, places) }
            for item in items(from: behind + 1, Self.functions[name] ?? []) { mark(item: item.range) }
        } else {
            if name == "SP_EXECUTESQL" { readParameters(from: behind) }
            guard let positions = Self.procedures[name] else { return }
            // Elsewhere the name stands in a list of others.
            let before = startOfName(at: index) - 1
            let isRun = before < 0 || isPunctuation(before, "=") || ["EXEC", "EXECUTE"].contains(word(before) ?? "")
            for item in items(from: behind, positions) {
                if isRun { mark(argumentFrom: item.range.lowerBound) } else { mark(expressionFrom: item.range.lowerBound) }
            }
        }
    }

    /// An argument of a procedure of SQL Server, which takes a word without
    /// quotes for a text
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql).
    private mutating func mark(argumentFrom start: Int) {
        mark(expressionFrom: start)
        guard start < tokens.count, literal(at: start) == nil, case let first = tokens[start].range.lowerBound,
              // The mask is no word.
              tokens[start].kind == .word || tokens[start].kind == .number || source.utf8[first...].starts(with: SQLSecretRedactor.mask.utf8),
              first >= endOfBare, source.utf8[first] != UInt8(ascii: "@"),
              let value = SecretWords.bareValue(in: source.utf8[first...], endsAtVariable: true)
        else { return }
        add(bare: value)
    }

    /// What a text has where a value is filled in.
    private enum Places {
        /// `%L`, `%s` and `%2$I`.
        case format
        /// `%s`, `%Q` and `%-5.2f`, each for the next argument.
        case printf
        /// `$1` and `?`.
        case numbered
        /// `@p`, by the number of each name.
        case named([String: Int])
    }

    /// Functions whose first argument is such a text
    /// (https://www.postgresql.org/docs/current/functions-string.html#FUNCTIONS-STRING-FORMAT,
    /// https://www.sqlite.org/printf.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/formatmessage-transact-sql).
    private static let templates: [String: Places] = ["FORMAT": .format, "PRINTF": .printf, "FORMATMESSAGE": .printf]

    /// `format('ALTER ROLE a PASSWORD %L', 'x')`.
    private mutating func readFormat(in open: Int, _ kind: Places) {
        let items = self.items(from: open + 1, 0..<Self.mostColumns)
        guard items.count > 1, let template = items.first?.range, holdsText(template) else { return }
        let written = text(of: template)
        let places = placesOfSecrets(in: written, kind) { number in
            guard number < items.count, case let start = items[number].range.lowerBound, textNamesSecret(at: start) else { return nil }
            return literal(at: start).map { String(source[$0.0]) }
        }
        for number in places where number < items.count { mark(item: items[number].range) }
    }

    /// The pieces of a text among the tokens of `range` as one. A template inside
    /// this one is read by itself too, and each of many that stand in one another
    /// would read all those in it. So only its start is taken once
    /// `restOfNested` is used up.
    private mutating func text(of range: Range<Int>) -> String {
        var text = "", inner = range.lowerBound..<range.lowerBound, endOfStart = 0, isWhole = false
        var part = range.lowerBound, innerKind = Places.format
        while part < range.upperBound {
            defer { part += 1 }
            if part >= inner.upperBound, isPunctuation(part + 1, "("), let kind = Self.templates[word(part) ?? ""] {
                innerKind = kind
                inner = part..<min(groups.behind[part + 1], range.upperBound)
                let length = source.utf8.distance(from: tokens[part].range.lowerBound, to: tokens[inner.upperBound - 1].range.upperBound)
                isWhole = length <= restOfNested
                if isWhole { restOfNested -= length }
                endOfStart = text.utf8.count + Self.longestStart
            }
            let length = source.utf8.distance(from: tokens[part].range.lowerBound, to: tokens[part].range.upperBound)
            if inner.contains(part), !isWhole, part - inner.lowerBound > Self.mostOfAStart || text.utf8.count + length > endOfStart {
                part = inner.upperBound - 1
                continue
            }
            switch tokens[part].kind {
            case .string, .dollarBody:
                let written = parts(at: part, isBody: false).first?.text ?? ""
                text += inner.contains(part) ? Self.filled(written, innerKind) : written
            case .word where touches(part + 1) && tokens[part + 1].kind == .string && SecretWords.isLiteralPrefix(tokens[part].word ?? ""): break
            // For a name that stands between two pieces.
            case .word, .quotedIdentifier: text += "x"
            default: break
            }
        }
        return text
    }

    /// Of a template in another one: tokens, and bytes of its text.
    private static let mostOfAStart = 64, longestStart = 256
    /// Of all templates in others, in lengths of the statement.
    private static let mostReadingsOfNested = 8

    /// What a template in another one gives to it: a value in each of its places,
    /// and one `%` for two.
    private static func filled(_ template: String, _ kind: Places) -> String {
        let bytes = Array(template.utf8), sign = UInt8(ascii: "%")
        var written: [UInt8] = [], index = 0
        while index < bytes.count {
            let start = index
            index += 1
            if bytes[start] == sign {
                while index < bytes.count, bytes[index] == sign { index += 1 }
                if index == start + 1, let place = Self.place(in: bytes, at: index, kind, behind: 0) {
                    written.append(UInt8(ascii: "x"))
                    index = place.end
                    continue
                }
            }
            written.append(bytes[start])
        }
        return String(decoding: written, as: UTF8.self)
    }

    /// What a statement that is no part of a routine hands to `procedures` and
    /// to `sp_executesql`.
    static func arguments(of tokens: [Token], in source: String) -> [Range<String.Index>] {
        var secrets = RoutineSecrets(tokens, in: source)
        for index in tokens.indices where isProcedure(tokens[index], in: source) { secrets.readCall(at: index) }
        secrets.readExpressions()
        return secrets.found.filter { !$0.isEmpty }
    }

    static func isProcedure(_ token: Token, in source: String) -> Bool {
        guard let name = token.word ?? (token.kind == .quotedIdentifier ? SQLStatementClassifier.unquoted(token.text(in: source)).uppercased() : nil)
        else { return false }
        return name == "SP_EXECUTESQL" || procedures[name] != nil
    }

    /// `sp_executesql N'UPDATE t SET api_key = @p', N'@p nvarchar(20)', @p = N'x'`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql).
    private mutating func readParameters(from start: Int) {
        // The name can stand many times in front of one list.
        guard start >= endOfStatement else { return }
        let items = self.items(from: start, 0..<Self.mostArguments)
        guard items.count > 2 else { return }
        endOfStatement = items[0].range.upperBound
        func argument(_ item: Range<Int>) -> Range<Int> { min(behindArgumentName(item.lowerBound), item.upperBound)..<item.upperBound }
        let written = text(of: argument(items[0].range)), definition = text(of: argument(items[1].range))
        let defined = definition.utf8.split(separator: UInt8(ascii: "@"), omittingEmptySubsequences: false).dropFirst()
        let names = Dictionary(defined.enumerated().map { number, rest in
            (String(decoding: rest.prefix(while: SecretWords.isWordByte), as: UTF8.self).uppercased(), number + 1)
        }, uniquingKeysWith: { first, _ in first })
        let places = placesOfSecrets(in: written, .named(names)) { _ in nil }
        guard !places.isEmpty else { return }
        for (position, item) in items.dropFirst(2) {
            let value = behindArgumentName(item.lowerBound)
            var number: Int? = position - 1
            if value > item.lowerBound {
                let name = item.first { !isPunctuation($0, "@") } ?? item.lowerBound
                number = names[plain(at: name)]
            }
            if let number, places.contains(number) { mark(argumentFrom: value) }
        }
    }

    /// `EXECUTE 'UPDATE t SET api_key = $1' USING 'x'`
    /// (https://www.postgresql.org/docs/current/plpgsql-statements.html#PLPGSQL-STATEMENTS-EXECUTING-DYN).
    private mutating func readUsing(at index: Int) {
        guard let (start, takesArguments) = executed, takesArguments else { return }
        executed = (start, false)
        let written = text(of: start + 1..<index)
        let places = placesOfSecrets(in: written, .numbered) { _ in nil }
        for (position, item) in items(from: index + 1, 0..<Self.mostArguments) where places.contains(position + 1) {
            mark(expressionFrom: item.lowerBound)
        }
    }

    /// The numbers, from 1 on, of the arguments that fill the place of a secret
    /// in `text`. Each place gets a password, and the text is read once.
    /// - Parameter name: The text of an argument, when that is the name of a
    ///   secret.
    private func placesOfSecrets(in text: String, _ kind: Places, name: (Int) -> String?) -> Set<Int> {
        let bytes = Array(text.utf8), quote = UInt8(ascii: "'")
        var written: [UInt8] = [], places: [(number: Int, start: Int)] = [], index = 0, latest = 0
        /// - Parameter isQuoted: Whether the value gets quotes of its own.
        func add(_ number: Int, isQuoted: Bool) {
            if isQuoted { written.append(quote) }
            places.append((number, written.count))
            written += Self.standIn.utf8
            if isQuoted { written.append(quote) }
        }
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            switch kind {
            case .named(let names) where byte == UInt8(ascii: "@"):
                let end = bytes[index...].firstIndex { !SecretWords.isWordByte($0) } ?? bytes.count
                if let number = names[String(decoding: bytes[index..<end], as: UTF8.self).uppercased()] {
                    add(number, isQuoted: true)
                    index = end
                } else {
                    written.append(byte)
                }
            case .numbered where byte == UInt8(ascii: "$") || byte == UInt8(ascii: "?"):
                var end = index
                let given = byte == UInt8(ascii: "$") ? Self.number(in: bytes, at: &end) : latest + 1
                if given > 0 {
                    latest = given
                    add(given, isQuoted: true)
                    index = end
                } else {
                    written.append(byte)
                }
            case .format where byte == UInt8(ascii: "%"), .printf where byte == UInt8(ascii: "%"):
                guard let place = Self.place(in: bytes, at: index, kind, behind: latest) else {
                    written.append(byte)
                    if index < bytes.count, bytes[index] == byte { index += 1 }
                    continue
                }
                latest = place.number
                index = place.end
                switch place.form {
                case "L", "Q": add(latest, isQuoted: true)
                case "s", "q", "z", "I", "w":
                    if let given = name(latest) {
                        written += given.utf8
                    } else if place.form == "I" || place.form == "w" {
                        written.append(UInt8(ascii: "x"))
                    } else {
                        add(latest, isQuoted: false)
                    }
                // A number.
                default: written.append(UInt8(ascii: "1"))
                }
            default:
                written.append(byte)
            }
        }
        guard !places.isEmpty else { return [] }
        let whole = String(decoding: written, as: UTF8.self)
        var secrets = secretsOf(whole).map { range in
            whole.utf8.distance(from: whole.startIndex, to: range.lowerBound)..<whole.utf8.distance(from: whole.startIndex, to: range.upperBound)
        }[...]
        var numbers: Set<Int> = []
        for place in places {
            while let first = secrets.first, first.upperBound <= place.start { secrets = secrets.dropFirst() }
            if let first = secrets.first, first.lowerBound <= place.start { numbers.insert(place.number) }
        }
        return numbers
    }

    /// The digits at `index` as a number, 0 when there are none.
    private static func number(in bytes: [UInt8], at index: inout Int) -> Int {
        var number = 0
        while index < bytes.count, (0x30...0x39).contains(bytes[index]), number < 10_000 {
            number = number * 10 + Int(bytes[index] - 0x30)
            index += 1
        }
        return number
    }

    /// The place behind a `%` at `start`: which argument it takes, its letter
    /// and where it ends. Nil when it stands for none.
    private static func place(
        in bytes: [UInt8], at start: Int, _ kind: Places, behind latest: Int
    ) -> (number: Int, form: Character, end: Int)? {
        var end = start, number = latest + 1
        if case .format = kind {
            let given = Self.number(in: bytes, at: &end)
            if end < bytes.count, bytes[end] == UInt8(ascii: "$") {
                end += 1
                if given > 0 { number = given }
            } else {
                end = start
            }
            // The width.
            while end < bytes.count, "-*0123456789".utf8.contains(bytes[end]) { end += 1 }
            guard end < bytes.count, "sIL".utf8.contains(bytes[end]) else { return nil }
        } else {
            while end < bytes.count, "-+ #,!.*0123456789hl".utf8.contains(bytes[end]) {
                // The width is an argument of its own.
                if bytes[end] == UInt8(ascii: "*") { number += 1 }
                end += 1
            }
            guard end < bytes.count, "cdeEfgGiopqQsuwxXz".utf8.contains(bytes[end]) else { return nil }
        }
        return (number, Character(Unicode.Scalar(bytes[end])), end + 1)
    }

    /// The secrets of `text`, a statement or words that are put together here,
    /// in order.
    private func secretsOf(_ text: String) -> [Range<String.Index>] {
        var found = Self.words(of: text) + SQLSecretRedactor.statementRanges(in: text)
        // Each such text holds the next one, so they are not followed as deep
        // as those that stand in the source.
        if nesting < 2 {
            found += Self.nested(SQLLexer.lex(text, driver: nil), of: inner, nesting: nesting + 1, takesQuotedNames: true)
        }
        return SQLSecretRedactor.merged(found)
    }

    /// Functions, and which of their arguments are secret, counted from 0.
    private static let functions: [String: [Int]] = [
        // https://dev.mysql.com/doc/refman/8.4/en/encryption-functions.html
        "AES_ENCRYPT": [1], "AES_DECRYPT": [1],
        // https://mariadb.com/kb/en/des_encrypt/, https://mariadb.com/kb/en/des_decrypt/
        "DES_ENCRYPT": [1], "DES_DECRYPT": [1],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/encryptbypassphrase-transact-sql
        "ENCRYPTBYPASSPHRASE": [0],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/decryptbypassphrase-transact-sql
        "DECRYPTBYPASSPHRASE": [0],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/decryptbycert-transact-sql
        "DECRYPTBYCERT": [2],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/decryptbyasymkey-transact-sql
        "DECRYPTBYASYMKEY": [2],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/decryptbykeyautocert-transact-sql
        "DECRYPTBYKEYAUTOCERT": [1],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/decryptbykeyautoasymkey-transact-sql
        "DECRYPTBYKEYAUTOASYMKEY": [1],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/signbycert-transact-sql
        "SIGNBYCERT": [2],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/signbyasymkey-transact-sql
        "SIGNBYASYMKEY": [2],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/pwdencrypt-transact-sql
        "PWDENCRYPT": [0],
        // https://learn.microsoft.com/en-us/sql/t-sql/functions/pwdcompare-transact-sql
        "PWDCOMPARE": [0],
        // https://www.postgresql.org/docs/current/pgcrypto.html
        "PGP_SYM_ENCRYPT": [1], "PGP_SYM_ENCRYPT_BYTEA": [1], "PGP_SYM_DECRYPT": [1], "PGP_SYM_DECRYPT_BYTEA": [1],
        "PGP_PUB_DECRYPT": [1, 2], "PGP_PUB_DECRYPT_BYTEA": [1, 2], "CRYPT": [0], "HMAC": [1],
        "ENCRYPT": [1], "DECRYPT": [1], "ENCRYPT_IV": [1], "DECRYPT_IV": [1],
    ]

    /// Procedures of SQL Server, called without parentheses.
    private static let procedures: [String: [Int]] = [
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addlinkedsrvlogin-transact-sql
        "SP_ADDLINKEDSRVLOGIN": [4],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addlogin-transact-sql
        "SP_ADDLOGIN": [1],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-password-transact-sql
        "SP_PASSWORD": [0, 1],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-addapprole-transact-sql
        "SP_ADDAPPROLE": [1],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-setapprole-transact-sql
        "SP_SETAPPROLE": [1],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-approlepassword-transact-sql
        "SP_APPROLEPASSWORD": [1],
        // https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-change-users-login-transact-sql
        "SP_CHANGE_USERS_LOGIN": [3],
    ]

    // MARK: Text in quotes

    /// Whether the text at `index` is the body of a PostgreSQL routine.
    private func isBody(at index: Int) -> Bool { body == .text(index) }

    /// The text at `index` as the server reads it, in two ways when it has a
    /// backslash, which not every server takes for an escape.
    private func parts(at index: Int, isBody: Bool) -> [Part] {
        guard let (range, _) = literal(at: index, acceptsQuotedName: true), !range.isEmpty else { return [] }
        var quote: UInt8?
        if case .dollarBody = tokens[index].kind {} else { quote = source.utf8[tokens[index].range].first { $0 == 0x27 || $0 == 0x22 } }
        let plain = Part(range, of: source, quote: quote, hidesMask: !isBody)
        guard quote != nil, source.utf8[range].contains(UInt8(ascii: "\\")) else { return [plain] }
        return [plain, Part(range, of: source, quote: quote, unescapes: true, hidesMask: !isBody)]
    }

    /// Whether the body is in SQL or PL/pgSQL. Another language has its own
    /// signs for a text and a comment.
    private var isSQL: Bool { language == nil || language == "SQL" || language == "PLPGSQL" }

    /// The routine as a text in quotes sees it, which returns nothing.
    private var inner: Routine {
        var inner = routine
        inner.returnsSecret = false
        return inner
    }

    private mutating func readBody(at index: Int) {
        guard nesting < PostgresRoutineText.mostNested else { return }
        for part in parts(at: index, isBody: true) {
            let lexed = Self.readings(of: part.text, driver: .postgres, beside: [SQLLexer.lex(part.text, driver: .postgres)])
            for reading in lexed {
                routine.keys.formUnion(Self.keys(in: reading))
                let tokens = reading.statements.flatMap(\.tokens).map(\.range), whole = part.text.startIndex..<part.text.endIndex
                found += part.inSource(
                    Self.nested(
                        reading, of: routine, nesting: nesting + 1, takesQuotedNames: !isSQL, returnsRows: language == "SQL",
                        changesSettings: isSQL
                    )
                        + Self.comments(between: tokens, in: part.text, over: whole, of: routine),
                    source
                )
            }
            if !isSQL { found += part.inSource(Self.words(of: part.text), source) }
        }
    }

    private mutating func readText(at index: Int) {
        guard nesting < PostgresRoutineText.mostNested else { return }
        for part in parts(at: index, isBody: false) {
            found += part.inSource(Self.words(of: part.text), source)
            // Without a quote in it there is no literal, and only the value of
            // a setting needs none.
            if part.text.utf8.contains(where: { $0 == 0x27 || $0 == 0x22 || $0 == 0x24 }) || SQLSecretRedactor.mentions(["set"], in: part.text) {
                let lexed = SQLLexer.lex(part.text, driver: nil)
                var routine = inner
                routine.keys.formUnion(Self.keys(in: lexed))
                found += part.inSource(Self.nested(lexed, of: routine, nesting: nesting + 1, takesQuotedNames: true), source)
            }
            readJoined(to: part.text, at: index)
        }
    }

    /// - Parameter returnsRows: Whether a function returns the rows of the last
    ///   statement.
    private static func nested(
        _ lexed: SQLLexResult, of routine: Routine, nesting: Int, takesQuotedNames: Bool, returnsRows: Bool = false,
        changesSettings: Bool = false
    ) -> [Range<String.Index>] {
        let last = lexed.statements.lastIndex { $0.tokens.first?.kind != .punctuation(";") }
        return lexed.statements.enumerated().flatMap { index, statement in
            let tokens = code(statement.tokens, in: lexed.text)
            var secrets = RoutineSecrets(tokens, in: lexed.text, of: routine, nesting: nesting, takesQuotedNames: takesQuotedNames)
            secrets.returnsRows = returnsRows && routine.returnsSecret && index == last
            secrets.changesSettings = secrets.changesSettings || changesSettings
            return secrets.collect()
        }
    }

    /// `'Authorization: Bearer ' || 'x'`: the literals behind a text that ends
    /// where a secret begins. A value without one ends them, since behind
    /// `'… token = ''' || v_token ||` the statement goes on.
    private mutating func readJoined(to text: String, at index: Int) {
        if UndoubledQuotes.isValue(behind: tokens[index], in: source), endsBeforeSecret(text) {
            add(bare: UndoubledQuotes.value(behind: tokens[index], in: source))
        }
        guard var start = joined(behind: index + 1), let first = operandEnd(from: start), holdsText(start..<first), endsBeforeSecret(text)
        else { return }
        for _ in 0..<Self.mostPassed {
            guard let end = operandEnd(from: start), holdsText(start..<end) else { return }
            mark(operand: start..<end)
            guard let following = joined(behind: end) else { return }
            start = following
        }
    }

    /// Whether what follows `text`, with quotes of its own or without, is a
    /// secret.
    private func endsBeforeSecret(_ text: String) -> Bool {
        func isSecret(behind text: String, in quotes: String) -> Bool {
            let whole = text + quotes + Self.standIn + quotes
            let start = whole.utf8.index(whole.startIndex, offsetBy: text.utf8.count + quotes.utf8.count)
            return secretsOf(whole).contains { $0.lowerBound <= start && $0.upperBound > start }
        }
        let end = String(text.unicodeScalars.suffix(Self.longestEnd))
        if isSecret(behind: end, in: "") || isSecret(behind: end, in: "'") { return true }
        // The columns of an INSERT can stand far in front of its values.
        return end.utf8.count < text.utf8.count && text.utf8.contains(UInt8(ascii: "(")) && isSecret(behind: text, in: "'")
    }

    /// The same for the body of `routine`.
    static func endsBeforeSecret(_ text: String, of routine: Routine) -> Bool {
        RoutineSecrets([], in: "", of: routine, nesting: 1).endsBeforeSecret(text)
    }

    /// Of a text, enough for the name of a secret and its sign.
    private static let longestEnd = 200

    /// As long as the mask and like a password. Plain words take the mask for
    /// no value, and here its place has to be found again, so that a routine
    /// that still holds it is not run.
    private static let standIn = "q7Qq7Qq7Qq7Qq7Qq7Q"

    /// The secrets in `text` read as plain words, and those of an HTTP header.
    private static func words(of text: String) -> [Range<String.Index>] {
        let named = SQLSecretRedactor.proseRanges(in: text).filter { range in
            let written = text.utf8[range]
            // `%` stands for a value in RAISE and format().
            if written.first == UInt8(ascii: "%"), written.count <= 2 { return false }
            return written.count > longestOpening || !openings.contains(text[range].lowercased())
        }
        return named + HeaderSecrets.ranges(in: text) + CommandSecrets.ranges(in: text)
    }

    /// Words that a message has behind the name, as `Invalid token: expected 32
    /// characters`.
    private static let openings: Set<String> = ["expected", "expired", "invalid", "missing", "required", "unknown"]
    private static let longestOpening = 8

    /// A part of a text, read by itself.
    struct Part {
        let text: String
        private let start: String.Index
        /// Where each byte of `text` stands in the part, and the end.
        private var offsets: [Int] = []

        /// - Parameters:
        ///   - quote: What stands around the part, and twice in it for once.
        ///   - unescapes: Whether a backslash escapes what follows it.
        ///   - hidesMask: Whether `standIn` takes the place of the mask.
        init(_ range: Range<String.Index>, of source: String, quote: UInt8? = nil, unescapes: Bool = false, hidesMask: Bool = true) {
            start = range.lowerBound
            let bytes = Array(source.utf8[range]), mask = Array(SQLSecretRedactor.mask.utf8), standIn = Array(RoutineSecrets.standIn.utf8)
            var read: [UInt8] = []
            read.reserveCapacity(bytes.count)
            offsets.reserveCapacity(bytes.count + 1)
            var index = 0
            while index < bytes.count {
                let byte = bytes[index], next = index + 1 < bytes.count ? bytes[index + 1] : nil
                if hidesMask, byte == mask[0], bytes[index...].starts(with: mask) {
                    read += standIn
                    offsets += index..<index + mask.count
                    index += mask.count
                    continue
                }
                offsets.append(index)
                if let next, byte == quote, next == quote {
                    read.append(byte)
                    index += 2
                } else if let next, unescapes, byte == UInt8(ascii: "\\") {
                    let isLineEnd = next == UInt8(ascii: "n") || next == UInt8(ascii: "r")
                    read.append(isLineEnd ? 0x0A : next)
                    index += 2
                } else {
                    read.append(byte)
                    index += 1
                }
            }
            offsets.append(bytes.count)
            text = String(decoding: read, as: UTF8.self)
        }

        /// Where `ranges` of `source`, which lie in the part, stand in `text`.
        func inPart(_ ranges: [Range<String.Index>], _ source: String) -> [Range<String.Index>] {
            func index(_ place: String.Index) -> String.Index {
                let offset = source.utf8.distance(from: start, to: place)
                var first = 0, end = offsets.count
                while first < end {
                    let middle = first + (end - first) / 2
                    if offsets[middle] < offset { first = middle + 1 } else { end = middle }
                }
                return text.utf8.index(text.startIndex, offsetBy: min(first, offsets.count - 1))
            }
            return ranges.map { index($0.lowerBound)..<index($0.upperBound) }
        }

        func inSource(_ ranges: [Range<String.Index>], _ source: String) -> [Range<String.Index>] {
            func index(_ place: String.Index) -> String.Index {
                source.utf8.index(start, offsetBy: offsets[text.utf8.distance(from: text.startIndex, to: place)])
            }
            return ranges.map { index($0.lowerBound)..<index($0.upperBound) }
        }
    }

    // MARK: Groups

    /// Which tokens belong together, found in one pass, so that no question
    /// about a long text reads it again.
    private struct Groups {
        /// The index behind the group that a `(`, `[` or CASE opens, and behind
        /// the token for any other. A group that never closes ends in front of
        /// the next `;`.
        let behind: [Int]
        /// The next `,` or end of the group around it, from each token on.
        let separator: [Int]
        /// For a `,` and for what closes a group the index of its opener, -1
        /// when there is none.
        let opener: [Int]
        /// How many commas of the group stand in front of a `,`.
        let position: [Int]
        /// How many texts in quotes stand in front of each token.
        let texts: [Int]
        /// The end of what only says where a value is looked up: the arguments
        /// of `current_setting`, and a subquery from its FROM on. 0 where none
        /// starts.
        let endOfAside: [Int]

        private enum Opener { case parenthesis, bracket, caseWord, block }
        private struct Open {
            let index: Int
            let opener: Opener
            var commas = 0
            /// Of an aside.
            var aside: Int?
        }

        init(_ tokens: [Token]) {
            var behind = tokens.indices.map { $0 + 1 }
            var opener = [Int](repeating: -1, count: tokens.count), position = [Int](repeating: 0, count: tokens.count)
            var endOfAside = position, texts = [0]
            texts.reserveCapacity(tokens.count + 1)
            var open: [Open] = [], parentheses = 0
            var ends = [Bool](repeating: false, count: tokens.count)
            /// The latest group ends in front of `end`.
            func leave(_ end: Int) {
                guard let group = open.popLast() else { return }
                switch group.opener {
                case .block: return
                case .parenthesis: parentheses -= 1
                case .bracket, .caseWord: break
                }
                behind[group.index] = end
                if let aside = group.aside { endOfAside[aside] = end }
            }
            for index in tokens.indices {
                var isText = false
                switch tokens[index].kind {
                case .punctuation("("):
                    let isLookup = index > 0 && RoutineSecrets.lookups.contains(tokens[index - 1].word ?? "")
                    open.append(Open(index: index, opener: .parenthesis, aside: isLookup ? index : nil))
                    parentheses += 1
                case .punctuation("["):
                    open.append(Open(index: index, opener: .bracket))
                case .punctuation(")"):
                    ends[index] = true
                    let outside = parentheses - 1
                    if outside >= 0 {
                        while parentheses > outside {
                            guard let group = open.last else { break }
                            if group.opener == .parenthesis { opener[index] = group.index }
                            leave(group.opener == .parenthesis ? index + 1 : index)
                        }
                    }
                case .punctuation("]"):
                    ends[index] = true
                    if let group = open.last, group.opener == .bracket {
                        opener[index] = group.index
                        leave(index + 1)
                    }
                case .punctuation(","):
                    ends[index] = true
                    if let group = open.last, group.opener != .block {
                        opener[index] = group.index
                        position[index] = group.commas
                        open[open.count - 1].commas += 1
                    }
                case .punctuation(";"):
                    ends[index] = true
                    while !open.isEmpty { leave(index) }
                case .string, .dollarBody:
                    isText = true
                case .word:
                    switch tokens[index].word {
                    // Not that of `END CASE`.
                    case "CASE" where index == 0 || tokens[index - 1].word != "END": open.append(Open(index: index, opener: .caseWord))
                    case "BEGIN": open.append(Open(index: index, opener: .block))
                    case "FROM":
                        if let group = open.last, group.opener == .parenthesis, group.aside == nil, tokens[group.index + 1].word == "SELECT" {
                            open[open.count - 1].aside = index
                        }
                    case "END":
                        switch open.last?.opener {
                        case .caseWord?:
                            ends[index] = true
                            leave(index + 1)
                        case .block?: leave(index)
                        default: break
                        }
                    default: break
                    }
                default:
                    break
                }
                texts.append(texts[index] + (isText ? 1 : 0))
            }
            while !open.isEmpty { leave(tokens.count) }
            var separator = [Int](repeating: tokens.count, count: tokens.count + 1)
            for index in tokens.indices.reversed() { separator[index] = ends[index] ? index : separator[behind[index]] }
            self.behind = behind
            self.separator = separator
            self.opener = opener
            self.position = position
            self.texts = texts
            self.endOfAside = endOfAside
        }
    }
}

/// The credentials of an HTTP header in a text: `Authorization: Bearer x`, and
/// `Bearer x` alone, as in `http_header('Authorization', 'Bearer x')`
/// (https://www.rfc-editor.org/rfc/rfc9110#name-credentials).
private enum HeaderSecrets {
    static func ranges(in text: String) -> [Range<String.Index>] {
        guard SQLSecretRedactor.mentions(["authorization", "bearer", "basic"], in: text) else { return [] }
        let bytes = Array(text.utf8)
        var found: [Range<Int>] = [], index = 0
        while index < bytes.count {
            guard isLetter(bytes[index]) else {
                index += 1
                continue
            }
            let start = index
            index = end(from: index, of: bytes, while: isLetter)
            guard [5, 6, 13].contains(index - start) else { continue }
            let word = String(decoding: bytes[start..<index], as: UTF8.self).lowercased()
            let secret: Range<Int>? = switch word {
            case "authorization": value(behind: index, in: bytes)
            case "bearer", "basic": credential(behind: index, in: bytes, opens: opens(start, in: bytes), isBearer: word == "bearer")
            default: nil
            }
            guard let secret else { continue }
            found.append(secret)
            index = secret.upperBound
        }
        let utf8 = text.utf8
        return found.map { utf8.index(utf8.startIndex, offsetBy: $0.lowerBound)..<utf8.index(utf8.startIndex, offsetBy: $0.upperBound) }
    }

    /// All that follows the scheme, up to a quote or the end of the line.
    private static func value(behind name: Int, in bytes: [UInt8]) -> Range<Int>? {
        let sign = end(from: name, of: bytes, while: isAround)
        guard sign < bytes.count, bytes[sign] == UInt8(ascii: ":") || bytes[sign] == UInt8(ascii: "=") else { return nil }
        var start = end(from: sign + 1, of: bytes, while: isAround)
        let scheme = end(from: start, of: bytes, while: isLetter), next = end(from: scheme, of: bytes, while: isBlank)
        let isAlone = next == bytes.count || isQuote(bytes[next]) || isLineEnd(bytes[next]) || bytes[next] == UInt8(ascii: "\\")
        if isAlone {
            let word = String(decoding: bytes[start..<scheme], as: UTF8.self).lowercased()
            if ["", "apikey", "basic", "bearer", "digest", "token"].contains(word) { return nil }
        } else if next > scheme {
            start = next
        }
        // Checked before the line is read to its end, which each header of a
        // long text could ask for.
        guard !"%{<$:@?".utf8.contains(bytes[start]) else { return nil }
        var last = end(from: start, of: bytes) { !isQuote($0) && !isLineEnd($0) }
        while last > start, isAround(bytes[last - 1]) { last -= 1 }
        return start < last ? start..<last : nil
    }

    /// The word behind `Bearer`. In a sentence it has to look like a token.
    private static func credential(behind scheme: Int, in bytes: [UInt8], opens: Bool, isBearer: Bool) -> Range<Int>? {
        let start = end(from: scheme, of: bytes, while: isBlank)
        guard start > scheme else { return nil }
        let last = end(from: start, of: bytes) { isLetter($0) || isDigit($0) || "-._~+/=".utf8.contains($0) }
        let written = bytes[start..<last]
        let isEncoded = written.count > 7 && written.dropFirst().contains { isDigit($0) || $0 == UInt8(ascii: "=") || (0x41...0x5A).contains($0) }
        if !isEncoded {
            let next = end(from: last, of: bytes, while: isBlank)
            let goesOn = next > last && next < bytes.count && isLetter(bytes[next])
            guard opens, isBearer, !goesOn, written.count > 3 else { return nil }
        }
        let name = String(decoding: written.prefix { $0 != UInt8(ascii: "=") }, as: UTF8.self).lowercased()
        return ["auth", "authentication", "error", "realm", "scope", "token", "tokens"].contains(name) ? nil : start..<last
    }

    /// Whether the word at `start` begins the text or a value in it.
    private static func opens(_ start: Int, in bytes: [UInt8]) -> Bool {
        var index = start
        while index > 0, isBlank(bytes[index - 1]), start - index < 8 { index -= 1 }
        return index == 0 || isQuote(bytes[index - 1]) || ":=,".utf8.contains(bytes[index - 1])
    }

    private static func end(from start: Int, of bytes: [UInt8], while belongs: (UInt8) -> Bool) -> Int {
        var index = start
        while index < bytes.count, belongs(bytes[index]) { index += 1 }
        return index
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte | 0x20) }
    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }
    private static func isQuote(_ byte: UInt8) -> Bool { byte == 0x27 || byte == 0x22 }
    private static func isLineEnd(_ byte: UInt8) -> Bool { byte == 0x0A || byte == 0x0D }
    private static func isAround(_ byte: UInt8) -> Bool { isBlank(byte) || isQuote(byte) || byte == UInt8(ascii: "\\") }
}

/// The password on a command line, as in
/// `xp_cmdshell 'bcp t out t.txt -U sa -P x'`
/// (https://learn.microsoft.com/en-us/sql/tools/bcp-utility),
/// `COPY t FROM PROGRAM 'curl -u ann:x https://…'`, `mysql -px`
/// (https://dev.mysql.com/doc/refman/8.4/en/connecting.html) and
/// `net use \\server\share x` and `net user ann x /add`
/// (https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-server-2012-r2-and-2012/gg651155(v=ws.11)).
private enum CommandSecrets {
    private enum Tool { case sqlServer, curl, mysql, net, share, user }

    static func ranges(in text: String) -> [Range<String.Index>] {
        guard SQLSecretRedactor.mentions(["bcp", "sqlcmd", "osql", "isql", "curl", "mysql", "mariadb", "net "], in: text) else { return [] }
        let bytes = Array(text.utf8)
        var found: [Range<Int>] = [], tool: Tool?, index = 0
        while index < bytes.count {
            guard !isEnd(bytes[index]) else {
                if bytes[index] == 0x0A || bytes[index] == 0x0D { tool = nil }
                index += 1
                continue
            }
            let start = index
            while index < bytes.count, !isEnd(bytes[index]) { index += 1 }
            let word = bytes[start..<index]
            if let named = self.named(word) {
                tool = named
            } else if tool == .net {
                if word.first == UInt8(ascii: "\\") { tool = .share }
                if String(decoding: word.prefix(5), as: UTF8.self).lowercased() == "user" { tool = .user }
            } else if tool == .user {
                // A sentence goes on behind these words, and a command ends or
                // has an option.
                let next = bytes[index...].drop(while: isEnd)
                let behind = next.drop { !isEnd($0) }
                let rest = behind.drop { $0 != 0x0A && $0 != 0x0D && isEnd($0) }
                let isCommand = rest.first.map { $0 == UInt8(ascii: "/") || $0 == 0x0A || $0 == 0x0D } ?? true
                tool = isCommand && word.first != UInt8(ascii: "/") ? .share : nil
            } else if tool == .share {
                // An option can stand in front of the password.
                guard word.first != UInt8(ascii: "/") else { continue }
                tool = nil
                guard word.first != UInt8(ascii: "*") else { continue }
                if start > 0, bytes[start - 1] == 0x22 {
                    index = bytes[start...].firstIndex { $0 == 0x22 || $0 == 0x0A } ?? bytes.count
                }
                found.append(start..<index)
            } else if let tool, let value = self.value(tool, of: word, in: bytes) {
                found.append(value)
                index = max(index, value.upperBound)
            }
        }
        let utf8 = text.utf8
        return found.map { utf8.index(utf8.startIndex, offsetBy: $0.lowerBound)..<utf8.index(utf8.startIndex, offsetBy: $0.upperBound) }
    }

    /// The program that `word` starts, with its folder or without.
    private static func named(_ word: ArraySlice<UInt8>) -> Tool? {
        let file = word.suffix(longestFile).split { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") }.last ?? []
        let name = String(decoding: file, as: UTF8.self).lowercased()
        switch name.hasSuffix(".exe") ? String(name.dropLast(4)) : name {
        case "bcp", "sqlcmd", "osql", "isql": return .sqlServer
        case "curl": return .curl
        case "mysql", "mysqladmin", "mysqldump", "mysqlimport", "mariadb", "mariadb-admin", "mariadb-dump", "mariadb-import": return .mysql
        case "net": return .net
        default: return nil
        }
    }

    private static let longestFile = 64

    private static func value(_ tool: Tool, of word: ArraySlice<UInt8>, in bytes: [UInt8]) -> Range<Int>? {
        let options = tool == .curl ? ["--user", "-u"] : tool == .mysql ? ["-p"] : ["-P"]
        guard let option = options.first(where: { word.starts(with: $0.utf8) }) else { return nil }
        var start = word.startIndex + option.utf8.count
        if tool == .mysql, start == word.endIndex {
            // With a blank behind it the client asks for the password.
            guard start < bytes.count, bytes[start] == 0x22 || bytes[start] == 0x27 else { return nil }
        } else if start == word.endIndex {
            while start < bytes.count, bytes[start] == 0x20 || bytes[start] == 0x09 { start += 1 }
        } else if option == "--user" {
            guard bytes[start] == UInt8(ascii: "=") else { return nil }
            start += 1
        }
        guard start < bytes.count else { return nil }
        let quote = bytes[start] == 0x22 || bytes[start] == 0x27 ? bytes[start] : nil
        if quote != nil { start += 1 }
        var end = start
        while end < bytes.count, quote.map({ bytes[end] != $0 && bytes[end] != 0x0A }) ?? !isEnd(bytes[end]) { end += 1 }
        if tool == .curl {
            guard let colon = bytes[start..<end].firstIndex(of: UInt8(ascii: ":")) else { return nil }
            start = colon + 1
        }
        return start < end ? start..<end : nil
    }

    private static func isEnd(_ byte: UInt8) -> Bool { byte <= 0x20 || byte == 0x22 || byte == 0x27 }
}
