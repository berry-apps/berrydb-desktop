import BerryDriverKit

/// Reads what a T-SQL batch leaves on its session, for `SessionStateTracker`.
///
/// It looks at every token of the batch rather than at the first words of
/// each statement: T-SQL needs no `;` between statements
/// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/transact-sql-syntax-conventions-transact-sql),
/// and BEGIN, COMMIT, ROLLBACK, SAVE, SET, USE and DECLARE are reserved, so
/// none of them is a name unless it is quoted
/// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
struct TransactSQLSessionReader {
    private(set) var effects: [SessionStateTracker.Effect] = []
    /// Whether the batch can have opened or ended a transaction, which is
    /// when the server is worth asking. A procedure can do either without
    /// the batch saying so, and is called by its name alone when it opens
    /// the batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql).
    private(set) var mayChangeTransaction = false
    /// The batch defines a procedure, function, trigger or view, and runs
    /// nothing of its body.
    private(set) var definesRoutine = false

    private let source: String
    private let tokens: [SQLToken]
    /// The uppercased text of each word token, nil for every other kind.
    private let words: [String?]

    init(_ text: String) {
        source = text
        tokens = SQLLexer.lex(text, driver: .sqlserver).statements.flatMap(\.tokens)
        words = tokens.map { $0.kind == .word ? $0.text(in: text).uppercased() : nil }
        guard let lead = tokens.firstIndex(where: { $0.kind != .punctuation(";") && $0.kind != .punctuation("(") }) else {
            return
        }
        if let kind = routineKind(definedAt: lead) {
            definesRoutine = true
            if isTemporaryName(at: lastPart(ofNameAt: kind + 1)) { effects = [.sessionLocal] }
            return
        }
        read()
        if words[lead].map(StatementBoundaryScanner.transactSQLStatementStarters.contains) != true {
            mayChangeTransaction = true
        }
    }

    private mutating func read() {
        // Whether some statements run only on a condition. A COMMIT or
        // ROLLBACK among them may not have run, and reading an open
        // transaction as ended is the dangerous mistake: another connection
        // would then be trusted to see its rows.
        var hasBranches = false
        for (index, word) in words.enumerated() {
            guard let word else {
                // Quoted, `#` also starts ordinary names such as the column
                // alias [# orders], so only a table being created counts.
                guard isTemporaryName(at: index) else { continue }
                let previous = self.word(at: firstPart(ofNameEndingAt: index) - 1)
                if previous == "TABLE" || previous == "INTO" { effects.append(.sessionLocal) }
                continue
            }
            switch word {
            case "BEGIN":
                // A plain BEGIN opens a block, not a transaction. It counts
                // as one because the block can open one through a
                // procedure, and the server is asked right after.
                effects.append(.beginsTransaction)
                mayChangeTransaction = true
                if !["TRAN", "TRANSACTION", "DISTRIBUTED"].contains(self.word(at: index + 1)) { hasBranches = true }
            case "IF", "WHILE":
                hasBranches = true
            case "COMMIT":
                effects.append(.endsTransaction)
                mayChangeTransaction = true
            case "ROLLBACK":
                if let name = transactionName(after: index) {
                    effects.append(.rollsBackTo(name))
                } else {
                    effects.append(.endsTransaction)
                }
                // Kept below when it stands in a branch: reading a grid's
                // table once too often is harmless, and a grid that goes on
                // showing what was undone is not.
                effects.append(.undoesChanges)
                mayChangeTransaction = true
            case "SAVE":
                // Opens and ends no transaction, so nothing is asked: an
                // import can set a savepoint before every statement.
                if let name = transactionName(after: index) { effects.append(.setsSavepoint(name)) }
            case "SET":
                readOptions(after: index)
                if setsOption(at: index) { effects.append(.changesSettings) }
            case "USE" where tokens[index].depth == 0:
                // Inside parentheses it opens a query hint, OPTION (USE HINT ...).
                effects.append(.changesDatabase)
            case "DECLARE":
                // A variable ends with its batch; a cursor lasts until the
                // session closes unless it is declared LOCAL
                // (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/declare-cursor-transact-sql).
                if self.word(at: index + 1)?.hasPrefix("@") != true { effects.append(.sessionLocal) }
            case "EXEC", "EXECUTE":
                mayChangeTransaction = true
                // EXECUTE AS: the session acts as someone else until REVERT.
                if self.word(at: index + 1) == "AS" { effects.append(.changesSettings) }
            default:
                // Unquoted, `#` starts only the names of temporary objects.
                // A batch that succeeded with one had it on its session, so
                // reading from it counts too: the batch that created it may
                // have failed later on, and a failed batch is not read.
                if word.unicodeScalars.first == "#" { effects.append(.sessionLocal) }
            }
        }
        if hasBranches {
            effects.removeAll { effect in
                switch effect {
                case .endsTransaction, .rollsBackTo, .turnsImplicitTransactionsOff: true
                default: false
                }
            }
        }
    }

    /// Options that `SET` turns on for the rest of the session and that
    /// change what a later statement returns, or whether it runs at all
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-statements-transact-sql).
    private static let resultChangingOptions: Set<String> = [
        "SHOWPLAN_XML", "SHOWPLAN_ALL", "SHOWPLAN_TEXT", "NOEXEC", "PARSEONLY", "FMTONLY",
    ]

    /// Common options that no plan depends on. An import sets
    /// IDENTITY_INSERT.
    private static let planNeutralOptions: Set<String> = [
        "NOCOUNT", "IDENTITY_INSERT", "XACT_ABORT", "LOCK_TIMEOUT", "DEADLOCK_PRIORITY",
    ]

    /// `SET <option> [, <option>...] { ON | OFF }`. Any other SET, a variable
    /// or the assignments of an UPDATE included, has something other than
    /// words and commas before an ON or OFF.
    private mutating func readOptions(after index: Int) {
        var options: Set<String> = []
        var next = index + 1
        while next < tokens.count {
            if tokens[next].kind == .punctuation(",") {
                next += 1
                continue
            }
            guard let word = words[next], word != "SET" else { return }
            if word == "ON" || word == "OFF" { break }
            options.insert(word)
            next += 1
        }
        guard next < tokens.count else { return }
        let isOn = words[next] == "ON"
        // ANSI_DEFAULTS sets IMPLICIT_TRANSACTIONS among others
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-ansi-defaults-transact-sql).
        if options.contains("IMPLICIT_TRANSACTIONS") || options.contains("ANSI_DEFAULTS") {
            effects.append(isOn ? .turnsAutocommitOff : .turnsImplicitTransactionsOff)
            mayChangeTransaction = true
        }
        let addsPlans = options.contains("STATISTICS") && (options.contains("XML") || options.contains("PROFILE"))
        if isOn, addsPlans || !options.isDisjoint(with: Self.resultChangingOptions) {
            effects.append(.sessionLocal)
        }
    }

    /// Whether the SET at `index` sets an option of the session, as in
    /// `SET FORCEPLAN ON` or `SET ROWCOUNT 5`, and not a variable or a
    /// column, whose name an operator or a `.` follows.
    private func setsOption(at index: Int) -> Bool {
        guard let option = word(at: index + 1), !option.hasPrefix("@"),
              !Self.planNeutralOptions.contains(option)
        else { return false }
        // A foreign key's ON DELETE SET NULL.
        if option == "NULL" || option == "DEFAULT" { return false }
        guard tokens.indices.contains(index + 2) else { return false }
        return switch tokens[index + 2].kind {
        case .punctuation(let mark): mark == "," || mark == "-"
        default: true
        }
    }

    /// The index of the kind of routine the batch defines, when it defines
    /// one. The definition has the batch to itself and runs none of its body
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-procedure-transact-sql).
    private func routineKind(definedAt lead: Int) -> Int? {
        guard words[lead] == "CREATE" || words[lead] == "ALTER" else { return nil }
        let kind = word(at: lead + 1) == "OR" ? lead + 3 : lead + 1
        guard let word = word(at: kind) else { return nil }
        return ["PROCEDURE", "PROC", "FUNCTION", "TRIGGER", "VIEW"].contains(word) ? kind : nil
    }

    /// The name after `SAVE TRAN` or `ROLLBACK TRAN`. A variable stands for
    /// the name it holds, which is right within the batch that declares it.
    private func transactionName(after index: Int) -> String? {
        guard word(at: index + 1) == "TRAN" || word(at: index + 1) == "TRANSACTION" else { return nil }
        return name(at: index + 2)
    }

    private func isTemporaryName(at index: Int) -> Bool {
        name(at: index)?.unicodeScalars.first == "#"
    }

    /// The index where the name ending at `index` starts: at its database or
    /// schema when it has one, as in [dbo].[#t]. A part can be left out, as
    /// in tempdb..#t.
    private func firstPart(ofNameEndingAt index: Int) -> Int {
        var first = index
        while first > 0, tokens[first - 1].kind == .punctuation(".") {
            first -= 1
            if name(at: first - 1) != nil { first -= 1 }
        }
        return first
    }

    /// The index of the object's own name in the one that starts at `index`,
    /// after the schema when it has one.
    private func lastPart(ofNameAt index: Int) -> Int {
        var last = index
        while last + 1 < tokens.count, tokens[last + 1].kind == .punctuation(".") { last += 2 }
        return last
    }

    /// A name without its brackets or quotes, in its own case.
    private func name(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        switch tokens[index].kind {
        case .word: return tokens[index].text(in: source)
        case .quotedIdentifier: return String(tokens[index].text(in: source).dropFirst().dropLast())
        default: return nil
        }
    }

    private func word(at index: Int) -> String? {
        words.indices.contains(index) ? words[index] : nil
    }
}
