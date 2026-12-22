import BerryDriverKit

/// What stands between EXPLAIN and the statement behind it, and whether it
/// can make the server run that statement.
///
/// The grammars read here are PostgreSQL's `EXPLAIN [ANALYZE] [VERBOSE]` and
/// `EXPLAIN (option [value], …)`
/// (https://www.postgresql.org/docs/current/sql-explain.html), MySQL's
/// `[ANALYZE] [FORMAT = name] [INTO @variable] [FOR SCHEMA name]`
/// (https://dev.mysql.com/doc/refman/8.4/en/explain.html), MariaDB's
/// `EXTENDED [ALL]` and `PARTITIONS` (https://mariadb.com/kb/en/explain/)
/// and SQLite's `QUERY PLAN` (https://www.sqlite.org/lang_explain.html).
/// They are read together: a server refuses the words only another engine
/// knows, so reading past them hides nothing that runs.
///
/// `mayRun` is false only for a prefix whose every part is known not to run
/// the statement. An option this type does not know, or a value it cannot
/// read, leaves it true.
struct SQLExplainPrefix {
    typealias Token = SQLStatementClassifier.Token

    /// Index of the first token of the explained statement; nil when the
    /// text ends before one.
    private(set) var target: Int?
    private(set) var mayRun = false
    /// `INTO @variable` stores the plan in a variable of the session.
    private(set) var setsVariable = false
    /// `FOR CONNECTION id` shows the plan of what another session runs, and
    /// has no statement behind it.
    private(set) var explainsConnection = false
    /// Tokens visited, for the linear-cost tests.
    private(set) var steps = 0

    private let tokens: [Token]
    private let source: String
    private var index: Int

    init(_ tokens: [Token], after lead: Int, in source: String) {
        self.tokens = tokens
        self.source = source
        index = lead + 1
        read()
        target = index < tokens.count ? index : nil
        steps = index - lead
    }

    private func word(_ position: Int) -> String? {
        position < tokens.count ? tokens[position].word : nil
    }

    private func kind(_ position: Int) -> SQLToken.Kind? {
        position < tokens.count ? tokens[position].kind : nil
    }

    private mutating func read() {
        while index < tokens.count {
            if kind(index) == .punctuation("(") {
                guard !SQLExplain.opensParenthesizedQuery(tokens[index...]) else { return }
                readOptionList()
                continue
            }
            let start = index
            readWord()
            if index == start || explainsConnection { return }
        }
    }

    /// Moves past one option written as words, or stays when the statement
    /// begins here.
    private mutating func readWord() {
        switch word(index) {
        case "ANALYZE", "ANALYSE":
            mayRun = true
            index += 1
        // A second EXPLAIN is a syntax error on every engine; it is read
        // past because Explain in the editor puts one before a text that
        // can already begin with it.
        case "VERBOSE", "PARTITIONS", "EXPLAIN":
            index += 1
        case "EXTENDED":
            index += word(index + 1) == "ALL" ? 2 : 1
        case "QUERY" where word(index + 1) == "PLAN":
            index += 2
        case "FORMAT" where kind(index + 1) == .punctuation("="):
            index = min(index + 3, tokens.count)
        case "INTO":
            readVariable()
        case "FOR":
            readFor()
        default:
            break
        }
    }

    private mutating func readVariable() {
        if word(index + 1)?.hasPrefix("@") == true {
            index += 2
        } else if kind(index + 1) == .punctuation("@"), index + 2 < tokens.count {
            index += 3
        } else {
            return
        }
        setsVariable = true
    }

    private mutating func readFor() {
        switch word(index + 1) {
        case "CONNECTION":
            explainsConnection = kind(index + 2) == .number && index + 3 == tokens.count
        case "SCHEMA", "DATABASE":
            index = min(index + 3, tokens.count)
        default:
            break
        }
    }

    // MARK: PostgreSQL's option list

    /// Options PostgreSQL and the extensions it ships document as changing
    /// only what the plan shows
    /// (https://www.postgresql.org/docs/current/sql-explain.html,
    /// https://www.postgresql.org/docs/current/pgoverexplain.html). A name
    /// not listed can belong to another extension, which may do anything
    /// with it (`RegisterExtensionExplainOption` in
    /// src/backend/commands/explain_state.c).
    private static let displayOptions: Set<String> = [
        "VERBOSE", "COSTS", "SETTINGS", "GENERIC_PLAN", "BUFFERS", "SERIALIZE", "WAL", "TIMING", "SUMMARY", "MEMORY",
        "FORMAT", "IO", "DEBUG", "RANGE_TABLE", "PLAN_ADVICE",
    ]

    /// Reads `(option [value], …)`. The server takes the options in order
    /// and keeps the last value of a repeated one, and refuses the whole
    /// text at the first it cannot read (`ExplainQuery` in
    /// src/backend/commands/explain.c).
    private mutating func readOptionList() {
        let depth = tokens[index].depth
        index += 1
        var analyzes = false
        var isUnderstood = true
        var option: [Token] = []
        while index < tokens.count {
            let token = tokens[index]
            index += 1
            let closes = token.kind == .punctuation(")") && token.depth == depth
            let separates = token.kind == .punctuation(",") && token.depth == depth + 1
            guard closes || separates else {
                option.append(token)
                continue
            }
            switch read(option) {
            case .display: break
            case .analyze(let value): analyzes = value
            case .notUnderstood: isUnderstood = false
            }
            option = []
            if closes {
                if analyzes || !isUnderstood { mayRun = true }
                return
            }
        }
        mayRun = true
    }

    private enum Option {
        case display
        case analyze(Bool)
        case notUnderstood
    }

    private func read(_ option: [Token]) -> Option {
        guard let name = option.first else { return .notUnderstood }
        // A quoted name is an option name too: `("analyze")`. One written
        // with escapes, as in `U&"\0061nalyze"`, matches no name here.
        let spelled: String
        switch name.kind {
        case .word: spelled = name.word ?? ""
        case .quotedIdentifier: spelled = SQLStatementClassifier.unquoted(name.text(in: source)).uppercased()
        default: return .notUnderstood
        }
        if Self.displayOptions.contains(spelled) { return .display }
        guard spelled == "ANALYZE" || spelled == "ANALYSE" else { return .notUnderstood }
        guard let value = option.dropFirst().first else { return .analyze(true) }
        guard option.count == 2, let isOn = boolean(value) else { return .notUnderstood }
        return .analyze(isOn)
    }

    /// The values `defGetBoolean` (src/backend/commands/define.c) accepts,
    /// as a word, a number, a plain string or a quoted name.
    private func boolean(_ value: Token) -> Bool? {
        let spelled: String
        switch value.kind {
        case .word: spelled = value.word ?? ""
        case .number: spelled = value.text(in: source)
        case .quotedIdentifier: spelled = SQLStatementClassifier.unquoted(value.text(in: source)).uppercased()
        case .string:
            let text = value.text(in: source)
            guard text.first == "'" else { return nil }
            spelled = SQLStatementClassifier.unquoted(text).uppercased()
        default: return nil
        }
        switch spelled {
        case "FALSE", "OFF": return false
        case "TRUE", "ON": return true
        case "0": return value.kind == .number ? false : nil
        case "1": return value.kind == .number ? true : nil
        default: return nil
        }
    }
}

/// Which statements an engine only plans under an EXPLAIN that does not
/// analyze. The classifier and the assistant's `explain_query` tool share
/// this rule.
package enum SQLExplain {
    /// The first words of the statements an engine plans under EXPLAIN
    /// (https://www.postgresql.org/docs/current/sql-explain.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/explain.html). PRAGMA is left
    /// out because SQLite applies some while it compiles them:
    /// `EXPLAIN QUERY PLAN PRAGMA foreign_keys = ON` turns the setting on
    /// (observed on SQLite 3.54.0, https://www.sqlite.org/pragma.html).
    private static let plannedLeads: Set<String> = [
        "SELECT", "WITH", "VALUES", "TABLE", "INSERT", "REPLACE", "UPDATE", "DELETE", "MERGE",
        "CREATE", "REFRESH", "DECLARE", "EXECUTE",
    ]

    /// True when `statement` itself begins like one of those statements, so
    /// that nothing at its start can be read as an option of an EXPLAIN put
    /// before it, as `ANALYZE UPDATE …`, `(ANALYZE) UPDATE …` and
    /// `("analyze") UPDATE …` are.
    package static func opensPlannedStatement(_ statement: String, driver: DriverID?) -> Bool {
        guard let tokens = SQLLexer.lex(statement, driver: driver).statements.first?.tokens else { return false }
        return opensPlannedStatement(tokens.map { SQLStatementClassifier.Token($0, in: statement) }[...])
    }

    static func opensPlannedStatement(_ tokens: ArraySlice<SQLStatementClassifier.Token>) -> Bool {
        guard let first = tokens.first else { return false }
        if first.kind == .punctuation("(") { return opensParenthesizedQuery(tokens) }
        guard let lead = first.word, plannedLeads.contains(lead) else { return false }
        return lead != "EXECUTE" || hasOnlyLiteralParameters(tokens)
    }

    /// Whether the `(` that `tokens` begins with opens a query and not the
    /// option list of an EXPLAIN. PostgreSQL reserves SELECT, WITH and
    /// TABLE, so none of them names an option; VALUES can, and is a query
    /// only before another `(`
    /// (https://www.postgresql.org/docs/current/sql-keywords-appendix.html).
    static func opensParenthesizedQuery(_ tokens: ArraySlice<SQLStatementClassifier.Token>) -> Bool {
        guard let lead = tokens.firstIndex(where: { $0.kind != .punctuation("(") }) else { return false }
        switch tokens[lead].word {
        case "SELECT", "WITH", "TABLE": return true
        case "VALUES": return lead + 1 < tokens.endIndex && tokens[lead + 1].kind == .punctuation("(")
        default: return false
        }
    }

    /// PostgreSQL computes the parameters of a prepared statement to plan
    /// it, without ANALYZE too: `EXPLAIN EXECUTE saved(nextval('s'))`
    /// advances the sequence (observed on PostgreSQL 16). A call, a cast or
    /// an operator can run a function, so only literals and their signs may
    /// follow the name.
    private static func hasOnlyLiteralParameters(_ tokens: ArraySlice<SQLStatementClassifier.Token>) -> Bool {
        tokens.indices.dropFirst(2).allSatisfy { index in
            switch tokens[index].kind {
            case .number, .string:
                true
            case .punctuation("("), .punctuation(")"), .punctuation(","), .punctuation("."), .punctuation(";"):
                true
            case .punctuation("-"), .punctuation("+"):
                [.punctuation("("), .punctuation(",")].contains(tokens[index - 1].kind)
            case .word:
                ["NULL", "TRUE", "FALSE"].contains(tokens[index].word ?? "")
            default:
                false
            }
        }
    }
}
