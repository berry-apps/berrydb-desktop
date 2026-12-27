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
        let sources = functionSources(tokens, name: name)
        return Set(listed.filter { index in
            if followsValue(tokens, at: index, driver: driver) { return true }
            guard isName(tokens[index - 2]), sources.contains(name(index - 2)) else { return false }
            // Procedures of SQL Server, and common beginnings of columns.
            let called = name(index)
            return !called.hasPrefix("SP_") && !called.hasPrefix("XP_")
        })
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

    /// The names that stand for a function in FROM: its alias, and its own
    /// name where it has none. The names around every other call are among
    /// them, which matters only where one is also written before a dot.
    private static func functionSources<Token: SQLCallToken>(_ tokens: [Token], name: (Int) -> String) -> Set<String> {
        var sources: Set<String> = []
        /// The call of the function named at `called` ends at `end`.
        func add(_ called: Int, endingAt end: Int) {
            let next = end + 1
            let hasAlias = next < tokens.count && tokens[next].kind == .word && name(next) == "AS"
            // An alias hides the name of the function. `a(id) AS (…)` in a
            // WITH is no call and has a parenthesis there.
            if !hasAlias { sources.insert(name(called)) }
            let alias = hasAlias ? next + 1 : next
            if alias < tokens.count, isName(tokens[alias]) { sources.insert(name(alias)) }
        }
        /// The name before each open parenthesis, nil where it is no call.
        var open: [Int?] = []
        for index in tokens.indices {
            switch tokens[index].kind {
            case .punctuation("("):
                let isCall = index > 0 && isName(tokens[index - 1]) && !takesRows(before: index, tokens, name: name)
                open.append(isCall ? index - 1 : nil)
            case .punctuation(")"):
                if let called = open.popLast() ?? nil { add(called, endingAt: index) }
            case .word where functionsWithoutParentheses.contains(name(index)):
                add(index, endingAt: index)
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
