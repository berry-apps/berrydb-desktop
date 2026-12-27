import BerryDriverKit

/// A token as `SQLCallNotation` sees it, whichever type reads the text.
package protocol SQLCallToken {
    var kind: SQLToken.Kind { get }
}

extension SQLToken: SQLCallToken {}

/// Where SQL text calls a function by a name.
///
/// The checks of what a statement does share this, so that none of them
/// takes for a column what another takes for a call. It looks at a few
/// neighbours of a name, so a pass over a text stays linear.
package enum SQLCallNotation {
    /// Whether the token at `index` is a name that is called: a `(` follows
    /// it, or it follows a value (`followsValue`).
    ///
    /// Text in double quotes is a name under the SQL mode ANSI_QUOTES of
    /// MySQL and MariaDB, also the name of a built-in function
    /// (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sqlmode_ansi_quotes;
    /// observed with `"get_lock"('a', 0)` on MySQL 8.4.13 and
    /// `"sleep"(0.1)` on MariaDB 11.8.10). The mode is not known here, so a
    /// string counts there. Neither takes a `(` right after a string that is
    /// a value.
    package static func isCalled<Token: SQLCallToken>(_ tokens: [Token], at index: Int, driver: DriverID?) -> Bool {
        switch tokens[index].kind {
        case .word, .quotedIdentifier: break
        case .string:
            guard driver == .mysql || driver == nil else { return false }
        default: return false
        }
        if index + 1 < tokens.count, tokens[index + 1].kind == .punctuation("(") { return true }
        return followsValue(tokens, at: index, driver: driver)
    }

    /// Whether the name at `index` stands behind a value and a dot, as in
    /// `(price).round`. PostgreSQL reads that as a field of the value and,
    /// where it has none of that name, as a call of the function with the
    /// value as its argument
    /// (https://www.postgresql.org/docs/current/sql-expressions.html#SQL-EXPRESSIONS-FUNCTION-CALLS).
    /// The value ends with `)` or `]`, or is a parameter such as `$1`, and
    /// fields can stand between, as in `(a).b.round`.
    ///
    /// The text does not say whether it is a field or a function, so the
    /// caller matches the name against a list, see `listedFields`.
    package static func followsValue<Token: SQLCallToken>(_ tokens: [Token], at index: Int, driver: DriverID?) -> Bool {
        guard driver == .postgres || driver == nil else { return false }
        var name = index
        for _ in 0..<maximumFields {
            let dot = start(ofName: name, in: tokens) - 1
            guard dot >= 1, tokens[dot].kind == .punctuation(".") else { return false }
            switch tokens[dot - 1].kind {
            case .punctuation(let scalar): return scalar == ")" || scalar == "]"
            case .number: return isParameter(tokens, endingAt: dot - 1)
            case .word, .quotedIdentifier: name = dot - 1
            default: return false
            }
        }
        return true
    }

    /// The names behind a dot that call a function whose effects reach
    /// beyond the statement (`SQLReadProof.actsWhenCalled`): behind a value,
    /// and behind a function in FROM. `text` gives a token as written.
    ///
    /// `s.pg_sleep` in `SELECT s.pg_sleep FROM abs(5) AS s` looks like a
    /// column. PostgreSQL takes the whole row of `s` where no column has the
    /// name, and the row of a function that returns a single value is that
    /// value. The row of a table, a subquery or a WITH is a record, which
    /// none of the listed functions takes, so a name behind one of these is a
    /// column and not matched: columns such as `lo_date` begin like a
    /// function on the list. Both observed on PostgreSQL 16.16 and 18.7. Check
    /// this again when a function that takes a record is added to the list.
    package static func listedFields<Token: SQLCallToken>(
        _ tokens: [Token], driver: DriverID?, text: (Int) -> String
    ) -> Set<Int> {
        guard driver == .postgres || driver == nil else { return [] }
        func name(_ index: Int) -> String { SQLStatementClassifier.unquoted(text(index)).uppercased() }
        let listed = tokens.indices.dropFirst(2).filter { index in
            isName(tokens[index]) && tokens[index - 1].kind == .punctuation(".") && SQLReadProof.actsWhenCalled(name(index))
        }
        guard !listed.isEmpty else { return [] }
        let sources = Set(functionSources(tokens, name: name).map { name($0.name) })
        return Set(listed.filter { index in
            if followsValue(tokens, at: index, driver: driver) { return true }
            guard isName(tokens[index - 2]), sources.contains(name(index - 2)) else { return false }
            // Procedures of SQL Server, and common beginnings of columns.
            let called = name(index)
            return !called.hasPrefix("SP_") && !called.hasPrefix("XP_")
        })
    }

    /// The names behind the alias of a function in FROM, or behind its own
    /// name, that no column list there declares: `total` in
    /// `SELECT s.total FROM abs(5) AS s`, and not in `… AS s(total)`.
    /// PostgreSQL calls a function of that name where the row of `s` has no
    /// such column, see `listedFields`, so without the list the text does not
    /// tell a column from a call. With `WITH ORDINALITY` the row is a record,
    /// as that of a table is, and its names are not among them.
    ///
    /// An alias that stands for several functions counts as declaring only
    /// what each of them declares.
    package static func undeclaredFields<Token: SQLCallToken>(
        _ tokens: [Token], driver: DriverID?, text: (Int) -> String
    ) -> [Int] {
        guard driver == .postgres || driver == nil else { return [] }
        // The server cuts a name to 63 bytes, and earlier where a character
        // would be cut
        // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS).
        func source(_ index: Int) -> [UInt8] { Array(folded(text(index)).prefix(60)) }
        let sources = functionSources(tokens) { SQLStatementClassifier.unquoted(text($0)).uppercased() }
        var declared: [[UInt8]: Set<[UInt8]>] = [:]
        for function in sources where function.isInFrom {
            let columns = Set(columnList(after: function.end, tokens).map { folded(text($0)) })
            declared[source(function.name), default: columns].formIntersection(columns)
        }
        guard !declared.isEmpty else { return [] }
        return tokens.indices.dropFirst(2).filter { index in
            guard isName(tokens[index]), tokens[index - 1].kind == .punctuation("."), isName(tokens[index - 2]),
                  let columns = declared[source(index - 2)]
            else { return false }
            return !columns.contains(folded(text(index)))
        }
    }

    /// The aliases that a list of columns follows, as `s` in
    /// `FROM abs(5) AS s(total)`. They look like a call and are none. Only
    /// those behind a written AS count, where no grammar has an expression.
    package static func aliasesWithColumns<Token: SQLCallToken>(
        _ tokens: [Token], driver: DriverID?, text: (Int) -> String
    ) -> Set<Int> {
        guard driver == .postgres else { return [] }
        func name(_ index: Int) -> String { SQLStatementClassifier.unquoted(text(index)).uppercased() }
        return Set(functionSources(tokens, name: name).filter { source in
            source.isInFrom && source.name == source.end && source.name > 0
                && tokens[source.name - 1].kind == .word && name(source.name - 1) == "AS"
        }.map(\.name))
    }

    /// The names in the list of columns that begins behind the token at
    /// `end`: the first of each entry, as an entry can have a type, as in
    /// `(id int, price numeric(8, 2))`. A type needs no deeper parentheses. A
    /// list that has them counts as declaring nothing, so that lists inside
    /// lists are not each read to their end.
    private static func columnList<Token: SQLCallToken>(after end: Int, _ tokens: [Token]) -> [Int] {
        var index = end + 1
        guard index < tokens.count, tokens[index].kind == .punctuation("(") else { return [] }
        var columns: [Int] = []
        var depth = 0
        while index < tokens.count {
            switch tokens[index].kind {
            case .punctuation("("):
                depth += 1
                guard depth <= 2 else { return [] }
            case .punctuation(")"): depth -= 1
            case .word, .quotedIdentifier:
                let isFirst = tokens[index - 1].kind == .punctuation("(") || tokens[index - 1].kind == .punctuation(",")
                if depth == 1, isFirst { columns.append(index) }
            default: break
            }
            if depth == 0 { break }
            index += 1
        }
        return columns
    }

    /// The bytes of a name as PostgreSQL compares them: only an unquoted one
    /// is folded, and in UTF-8 only its ASCII letters (`downcase_identifier`
    /// in PostgreSQL's `src/backend/parser/scansup.c`).
    private static func folded(_ text: String) -> [UInt8] {
        guard !text.hasPrefix("\"") else { return Array(SQLStatementClassifier.unquoted(text).utf8) }
        return text.utf8.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }
    }

    /// Whether a name is written as `U&"…"`, which can spell any other name
    /// with escapes, also with a sign that UESCAPE chooses
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS-UESCAPE).
    /// Such a statement is not proven to be harmless.
    package static func hasEscapedName<Token: SQLCallToken>(
        _ tokens: [Token], driver: DriverID?, text: (Int) -> String
    ) -> Bool {
        guard driver == .postgres || driver == nil else { return false }
        return tokens.indices.contains { index in
            let first = start(ofName: index, in: tokens)
            return first < index && text(first).uppercased() == "U"
        }
    }

    /// A name that stands for a function: its alias, or its own name.
    private struct FunctionSource {
        let name: Int
        /// The token of the alias, or the last one of a call without one.
        let end: Int
        /// Whether the call is an entry of a FROM list.
        let isInFrom: Bool
    }

    /// The names that stand for a function in FROM: its alias, and its own
    /// name where it has none. The names around every other call are among
    /// them with `isInFrom` false, which matters only where one is also
    /// written before a dot.
    private static func functionSources<Token: SQLCallToken>(_ tokens: [Token], name: (Int) -> String) -> [FunctionSource] {
        var sources: [FunctionSource] = []
        /// The call of the function named at `called` ends at `end`.
        func add(_ called: Int, endingAt end: Int, isInFrom: Bool) {
            let next = end + 1
            let hasAlias = next < tokens.count && tokens[next].kind == .word && name(next) == "AS"
            // An alias hides the name of the function. `a(id) AS (…)` in a
            // WITH is no call and has a parenthesis there.
            if !hasAlias { sources.append(FunctionSource(name: called, end: end, isInFrom: isInFrom)) }
            let alias = hasAlias ? next + 1 : next
            if alias < tokens.count, isName(tokens[alias]) {
                sources.append(FunctionSource(name: alias, end: alias, isInFrom: isInFrom))
            }
        }
        /// Where the FROM list began that the current token is in. It counts
        /// as going on up to the next SELECT, since no later clause gives a
        /// call an alias.
        var list: Int?
        /// Each open parenthesis: the name it calls, nil where it is no call,
        /// whether that is an entry of a FROM list, and the list around it.
        var open: [(called: Int?, isEntry: Bool, list: Int?)] = []
        /// Whether an entry of the FROM list begins at `index`.
        func isEntry(_ index: Int) -> Bool {
            guard let list, list < index else { return false }
            switch tokens[index - 1].kind {
            case .punctuation(let scalar): return scalar == "," || scalar == "("
            case .word: return ["FROM", "JOIN", "LATERAL"].contains(name(index - 1))
            default: return false
            }
        }
        for index in tokens.indices {
            switch tokens[index].kind {
            case .punctuation("("):
                let isCall = index > 0 && isName(tokens[index - 1]) && !takesRows(before: index, tokens, name: name)
                // The entry ROWS FROM (…) begins one word earlier, and more
                // entries stand in its parentheses.
                let isRowsFrom = isCall && tokens[index - 1].kind == .word && name(index - 1) == "FROM"
                open.append((isCall ? index - 1 : nil, isCall && isEntry(isRowsFrom ? index - 2 : index - 1), list))
                list = isRowsFrom || (!isCall && isEntry(index)) ? index : nil
            case .punctuation(")"):
                guard let last = open.popLast() else { break }
                list = last.list
                if let called = last.called { add(called, endingAt: index, isInFrom: last.isEntry) }
            case .word:
                let word = name(index)
                if functionsWithoutParentheses.contains(word) { add(index, endingAt: index, isInFrom: isEntry(index)) }
                // Behind a dot any word is a column.
                guard index == 0 || tokens[index - 1].kind != .punctuation(".") else { break }
                if word == "FROM" { list = list ?? index } else if word == "SELECT" { list = nil }
            default: break
            }
        }
        return sources
    }

    /// Whether the `(` at `open` follows no function but a word that takes a
    /// table or a subquery, whose alias is a record, or an alias, as in
    /// `(VALUES (1)) AS v(id)`. `ROWS FROM (…)` takes functions.
    private static func takesRows<Token: SQLCallToken>(before open: Int, _ tokens: [Token], name: (Int) -> String) -> Bool {
        if open > 1, tokens[open - 2].kind == .punctuation(")") || name(open - 2) == "AS" { return true }
        guard tokens[open - 1].kind == .word else { return false }
        let word = name(open - 1)
        if word == "FROM" { return open < 2 || name(open - 2) != "ROWS" }
        return ["JOIN", "LATERAL", "ONLY", "USING"].contains(word)
    }

    /// https://www.postgresql.org/docs/current/functions-info.html,
    /// https://www.postgresql.org/docs/current/functions-datetime.html#FUNCTIONS-DATETIME-CURRENT
    private static let functionsWithoutParentheses: Set<String> = [
        "CURRENT_CATALOG", "CURRENT_DATE", "CURRENT_ROLE", "CURRENT_SCHEMA", "CURRENT_TIME", "CURRENT_TIMESTAMP",
        "CURRENT_USER", "LOCALTIME", "LOCALTIMESTAMP", "SESSION_USER", "SYSTEM_USER", "USER",
    ]

    private static func isName<Token: SQLCallToken>(_ token: Token) -> Bool {
        token.kind == .word || token.kind == .quotedIdentifier
    }

    /// A column has at most three names in front of it. A longer row of
    /// names counts as fields of a value, which keeps the look back short.
    private static let maximumFields = 8

    /// `U&"…"` is one name in three tokens.
    private static func start<Token: SQLCallToken>(ofName index: Int, in tokens: [Token]) -> Int {
        guard index >= 2, tokens[index].kind == .quotedIdentifier, tokens[index - 1].kind == .punctuation("&"),
              tokens[index - 2].kind == .word
        else { return index }
        return index - 2
    }

    /// The digits of `$1` can be one token or several.
    private static func isParameter<Token: SQLCallToken>(_ tokens: [Token], endingAt index: Int) -> Bool {
        var position = index
        while position >= 0, tokens[position].kind == .number { position -= 1 }
        return position >= 0 && tokens[position].kind == .punctuation("$")
    }
}
