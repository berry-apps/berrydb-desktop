import BerryDriverKit
import Foundation

/// Classifies each statement of SQL text into `WriteEffect`s for
/// `DangerGuard`.
///
/// This is looser than `SQLReadProof.isPortablyReadOnly`, which decides
/// what the assistant may run without showing a card. Here a read is a
/// statement that opens with a read keyword of its engine, has no write or
/// procedure call where a statement can start, calls no function with side
/// effects, selects into nothing and locks nothing. A word such as
/// `comment` or `load` in a column position does not count, so common reads
/// on production run without a prompt.
struct SQLStatementClassifier {
    let source: String
    let driver: DriverID?
    /// Tokens visited, for the linear-cost tests.
    private(set) var steps = 0
    /// The statement behind a `SET STATEMENT … FOR` is being read.
    private var isBehindSetStatement = false
    /// What an operation shows is a piece of it.
    private lazy var masked = SQLSecretRedactor.MaskedText(source, driver: driver)

    init(source: String, driver: DriverID?) {
        self.source = source
        self.driver = driver
    }

    struct Token: SQLCallToken {
        let kind: SQLToken.Kind
        let range: Range<String.Index>
        let depth: Int
        /// The uppercased text of a word, nil for every other kind.
        let word: String?
        /// An executable comment that some servers skip opens right before
        /// this token.
        let followsSkippableComment: Bool

        init(_ token: SQLToken, in source: String, followsSkippableComment: Bool = false) {
            self.followsSkippableComment = followsSkippableComment
            kind = token.kind
            range = token.range
            depth = token.depth
            word = token.kind == .word ? token.text(in: source).uppercased() : nil
        }
    }

    /// The operations of the text, and what servers that skip an executable
    /// comment run beyond them.
    mutating func classifyText() -> [ClassifiedOperation] {
        let (readings, areProven) = SQLLexer.readings(source, driver: driver)
        var operations = classify(readings[0])
        // A set, since a script can hold thousands of statements and each
        // is looked up once for every reading.
        func undisplayed(_ operation: ClassifiedOperation) -> ClassifiedOperation {
            ClassifiedOperation(effect: operation.effect, display: "", typedName: operation.typedName)
        }
        var known: Set<ClassifiedOperation> = readings.count > 1 ? Set(operations.map(undisplayed)) : []
        for reading in readings.dropFirst() {
            steps += reading.reads
            for operation in classify(reading) where operation.effect != .read || operations.isEmpty {
                if known.insert(undisplayed(operation)).inserted { operations.append(operation) }
            }
        }
        var isAmbiguous = !areProven
        for reading in readings where !isAmbiguous {
            isAmbiguous = Self.isAmbiguous(reading, driver: driver, steps: &steps)
        }
        guard isAmbiguous || readings.count > 1 else { return operations }
        let shown = masked.whole
        if shown != source {
            // Each statement was masked where one reading saw literals,
            // which need not be where the server sees them.
            operations = operations.map { ClassifiedOperation(effect: $0.effect, display: shown, typedName: $0.typedName) }
        }
        if isAmbiguous { operations.append(ClassifiedOperation(effect: .unknown, display: shown)) }
        return operations
    }

    private mutating func classify(_ lexed: SQLLexResult) -> [ClassifiedOperation] {
        var operations: [ClassifiedOperation] = []
        for statement in lexed.statements {
            for piece in pieces(of: statement) {
                operations += classifyStatement(piece)
            }
        }
        return operations
    }

    /// From the first of `tokens` to the last, the passwords masked.
    private mutating func text(of tokens: [Token]) -> String {
        guard let first = tokens.first, let last = tokens.last else { return "" }
        return masked.text(first.range.lowerBound..<last.range.upperBound)
    }

    // MARK: Statements

    /// A statement's tokens, split again where SQL Server would start a new
    /// statement without a `;`. The split is made for every engine: on the
    /// others a boundary is marked only before a write or a procedure call,
    /// and splitting there can only add a prompt. The terminating `;` and
    /// the opener of a MySQL executable comment, whose text reads as code,
    /// are dropped.
    private mutating func pieces(of statement: SQLStatementTokens) -> [[Token]] {
        let boundaries = Set(statement.transactSQLBoundaries)
        var pieces: [[Token]] = []
        var current: [Token] = []
        var skippable = false
        for (index, token) in statement.tokens.enumerated() {
            steps += 1
            if boundaries.contains(index), !current.isEmpty, !isPasswordReplaceClause(statement.tokens, at: index) {
                pieces.append(current)
                current = []
            }
            if case .executableComment(let version) = token.kind {
                skippable = skippable || isSkippable(token, version: version)
                continue
            }
            if token.kind == .punctuation(";"), token.depth == 0 { continue }
            current.append(Token(token, in: source, followsSkippableComment: skippable))
            skippable = false
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    private func isSkippable(_ token: SQLToken, version: Int?) -> Bool {
        ExecutableComment(isMariaDBOnly: token.text(in: source).hasPrefix("/*M"), version: version).isSkippable
    }

    /// MySQL's `IDENTIFIED BY 'new' REPLACE 'current'` names the password
    /// being replaced (https://dev.mysql.com/doc/refman/8.4/en/alter-user.html).
    /// A REPLACE statement never goes on with a literal, so this REPLACE
    /// stays in its statement, where the literal is masked.
    private func isPasswordReplaceClause(_ tokens: [SQLToken], at index: Int) -> Bool {
        index + 1 < tokens.count && tokens[index + 1].kind == .string
            && tokens[index].kind == .word && tokens[index].text(in: source).uppercased() == "REPLACE"
    }

    /// Effects of one statement. `display` overrides the text shown, so a
    /// statement unwrapped from `EXPLAIN ANALYZE` is shown whole.
    mutating func classifyStatement(_ tokens: [Token], display: String? = nil) -> [ClassifiedOperation] {
        guard !tokens.isEmpty else { return [] }
        let shown = display ?? text(of: tokens)
        func operation(_ effect: WriteEffect, _ typedName: String? = nil) -> ClassifiedOperation {
            ClassifiedOperation(effect: effect, display: shown, typedName: typedName)
        }

        var leadIndex = 0
        while leadIndex < tokens.count, tokens[leadIndex].kind == .punctuation("(") { leadIndex += 1 }
        guard leadIndex < tokens.count, let lead = tokens[leadIndex].word else {
            return [operation(.unknown)]
        }
        func word(_ offset: Int) -> String? {
            let index = leadIndex + offset
            return index < tokens.count ? tokens[index].word : nil
        }
        // SERVER alone names the source of foreign tables.
        let isOfAccount = Self.accountWords.contains(word(1) ?? "") || (word(1) == "SERVER" && word(2) == "ROLE")

        // SQL Server runs any other word that opens a batch as a call of the
        // procedure of that name
        // (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql).
        if driver == .sqlserver, !Self.transactSQLLeads.contains(lead) { return [operation(.unknown)] }

        switch lead {
        // SHOW of MySQL and MariaDB takes an expression after WHERE and calls
        // the functions in it (https://mariadb.com/kb/en/extended-show/,
        // observed with `GET_LOCK` on MySQL 8.4.13 and MariaDB 11.8.10).
        case "SELECT", "VALUES", "WITH", "SHOW":
            return readOrExtras(tokens, from: leadIndex, operation: operation)
        case "TABLE":
            guard driver == .postgres || driver == .mysql else { return [operation(.unknown)] }
            return readOrExtras(tokens, from: leadIndex, operation: operation)
        case "DESCRIBE", "DESC":
            // MySQL reads both as EXPLAIN, ANALYZE form included
            // (https://dev.mysql.com/doc/refman/8.4/en/explain.html).
            guard driver == .mysql else { return [operation(.unknown)] }
            return explain(tokens, leadIndex: leadIndex, display: shown, operation: operation)
        case "EXPLAIN":
            return explain(tokens, leadIndex: leadIndex, display: shown, operation: operation)
        case "ANALYZE", "ANALYSE":
            return analyze(tokens, leadIndex: leadIndex, display: shown, operation: operation)
        case "PRAGMA":
            return [operation(pragmaEffect(tokens, leadIndex: leadIndex))]
        case "BEGIN":
            return [operation(beginEffect(next: word(1)))]
        case "START":
            return [operation(word(1) == "TRANSACTION" ? .transactionControl : .serverSideEffect)]
        case "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "ABORT", "XA":
            return [operation(.transactionControl)]
        case "SAVE":
            return [operation(driver == .sqlserver ? .transactionControl : .unknown)]
        case "END":
            // PostgreSQL and SQLite read END as COMMIT; in T-SQL it closes a block.
            return [operation(driver == .sqlserver ? .procedural : .transactionControl)]
        case "SET":
            if opensSetStatement(tokens[leadIndex...]) {
                return setStatement(tokens, leadIndex: leadIndex, display: shown, operation: operation)
            }
            return [operation(setEffect(tokens, leadIndex: leadIndex))] + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "RESET":
            // MySQL's RESET clears binary logs, replicas or persisted
            // settings (https://dev.mysql.com/doc/refman/8.4/en/reset.html);
            // PostgreSQL's resets a session setting.
            return [operation(driver == .postgres ? .sessionState : .serverSideEffect)]
        case "USE", "DISCARD", "LISTEN", "UNLISTEN", "PREPARE", "DEALLOCATE", "FETCH", "MOVE", "CLOSE", "OPEN":
            return [operation(.sessionState)]
        case "DECLARE":
            // A cursor runs its query when it is fetched, and FETCH names
            // only the cursor, so the query is read here like a SELECT
            // (https://www.postgresql.org/docs/current/sql-declare.html,
            // https://learn.microsoft.com/en-us/sql/t-sql/language-elements/declare-cursor-transact-sql).
            return [operation(.sessionState)] + extras(tokens, from: leadIndex, readLike: true, operation: operation)
        case "INSERT", "UPSERT":
            return [operation(.dataWrite(.insert, hasTopLevelWhere: true))]
                + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "UPDATE", "DELETE":
            let kind: WriteEffect.DataWriteKind = lead == "UPDATE" ? .update : .delete
            let targeted = hasWhere(tokens, writeAt: leadIndex)
            return [operation(.dataWrite(kind, hasTopLevelWhere: targeted))]
                + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "REPLACE":
            guard tokens.count > leadIndex + 1, tokens[leadIndex + 1].kind != .punctuation("(") else {
                return [operation(.unknown)]
            }
            return [operation(.dataWrite(.replace, hasTopLevelWhere: true))]
                + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "MERGE":
            var result = [operation(.dataWrite(.merge, hasTopLevelWhere: true))]
            // `WHEN MATCHED THEN DELETE` removes the rows the join matched.
            if zip(tokens, tokens.dropFirst()).contains(where: { $0.word == "THEN" && $1.word == "DELETE" }) {
                result.append(operation(.dataWrite(.delete, hasTopLevelWhere: true)))
            }
            return result + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "CREATE":
            let effect: WriteEffect = isOfAccount ? .privilege : .schemaChange
            return [operation(effect)] + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "ALTER":
            // The privileges it names, TRUNCATE for one, are not carried out.
            if isOfAccount || (word(1) == "DEFAULT" && word(2) == "PRIVILEGES") { return [operation(.privilege)] }
            if word(1) == "SYSTEM" { return [operation(.serverSideEffect)] }
            if dropsData(tokens, leadIndex: leadIndex) {
                return [operation(.dataLossDDL, objectName(tokens, from: leadIndex + 1, single: false))]
            }
            return [operation(.schemaChange)] + extras(tokens, from: leadIndex, readLike: false, operation: operation)
        case "DROP":
            if isOfAccount {
                return [operation(.accountDrop, objectName(tokens, from: leadIndex + 1, single: true))]
            }
            // `DROP OWNED BY role` names a role, not the objects it drops.
            let named = word(1) == "OWNED" ? nil : objectName(tokens, from: leadIndex + 1, single: true)
            return [operation(.schemaDrop(.drop), named)]
        case "TRUNCATE":
            return [operation(.schemaDrop(.truncate), objectName(tokens, from: leadIndex + 1, single: true))]
        case "RENAME":
            return [operation(word(1) == "USER" ? .privilege : .schemaChange)]
        case "COMMENT", "SECURITY", "IMPORT":
            return [operation(.schemaChange)]
        case "GRANT", "REVOKE", "DENY", "REASSIGN":
            return [operation(.privilege)]
        case "KILL":
            let id = tokens[(leadIndex + 1)...].first { $0.kind == .number }.map { $0.text(in: source) }
            return [operation(.sessionControl, id)]
        case "DO":
            // MySQL's DO evaluates expressions; PostgreSQL's runs a block.
            var result = [operation(.procedural)]
            if driver == .mysql {
                result += extras(tokens, from: leadIndex, readLike: false, operation: operation)
            } else {
                result += doBody(tokens, leadIndex: leadIndex)
            }
            return result
        case "CALL", "EXEC", "EXECUTE", "IF", "WHILE", "GOTO", "RETURN", "PRINT", "RAISERROR", "THROW":
            return [operation(.procedural)]
        default:
            if Self.serverSideLeads.contains(lead) {
                return [operation(.serverSideEffect)] + extras(tokens, from: leadIndex, readLike: false, operation: operation)
            }
            return [operation(.unknown)]
        }
    }

    // MARK: Reads and what they carry

    /// A read, or the writes and side effects found inside it.
    private mutating func readOrExtras(
        _ tokens: [Token], from leadIndex: Int, operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        let found = extras(tokens, from: leadIndex, readLike: true, operation: operation)
        return found.isEmpty ? [operation(.read, nil)] : found
    }

    /// Writes where a statement can start inside another (after `(` or
    /// after a closing `)`, as in a data-modifying CTE), calls of functions
    /// with side effects, sequence advances, and, in a read, `SELECT ...
    /// INTO` and row locks. Each distinct effect is reported once.
    private mutating func extras(
        _ tokens: [Token], from leadIndex: Int, readLike: Bool,
        operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        var found: [ClassifiedOperation] = []
        func add(_ effect: WriteEffect, _ typedName: String? = nil) {
            let candidate = operation(effect, typedName)
            if !found.contains(candidate) { found.append(candidate) }
        }
        func text(_ index: Int) -> String { tokens[index].text(in: source) }
        if SQLCallNotation.hasEscapedName(tokens, driver: driver, text: text) { add(.unknown) }
        let fields = SQLCallNotation.listedFields(tokens, driver: driver, text: text)
        for index in tokens.indices where index > leadIndex {
            steps += 1
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            let opensCall = next?.kind == .punctuation("(")
            let isCalled = fields.contains(index) || SQLCallNotation.isCalled(tokens, at: index, driver: driver)
            if tokens[index].kind == .quotedIdentifier || tokens[index].kind == .string {
                // A quoted name calls the same function as the bare one,
                // as in `"pg_terminate_backend"(42)` or `[OPENQUERY](…)`
                // (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS,
                // https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
                // A name that is not called, such as a column-alias list
                // in `AS "g"(n)`, is matched against nothing and stays a
                // read.
                if isCalled, let effect = Self.callEffect(of: Self.unquoted(text(index)).uppercased()) {
                    add(effect, effect == .sessionControl ? sessionArgument(tokens, ofCallAt: index) : nil)
                }
                continue
            }
            guard let word = tokens[index].word else { continue }
            let previous = tokens[index - 1]

            let startsStatement = previous.kind == .punctuation("(") || previous.kind == .punctuation(")")
            if startsStatement, let kind = Self.dataWriteKind(word, opensCall: opensCall) {
                add(.dataWrite(kind, hasTopLevelWhere: kind == .update || kind == .delete
                    ? hasWhere(tokens, writeAt: index) : true))
                continue
            }
            if isCalled, let effect = Self.callEffect(of: word) {
                add(effect, effect == .sessionControl ? sessionArgument(tokens, ofCallAt: index) : nil)
                continue
            }
            // MariaDB also accepts `seq.NEXTVAL` without parentheses, and
            // `NEXT VALUE FOR` advances a SQL Server or MariaDB sequence.
            if word == "NEXTVAL" || word == "SETVAL" {
                add(.serverSideEffect)
                continue
            }
            if word == "NEXT", next?.word == "VALUE", index + 2 < tokens.count, tokens[index + 2].word == "FOR" {
                add(.serverSideEffect)
                continue
            }
            guard readLike else { continue }
            if word == "INTO", !Self.insertIntoPrefixes.contains(previous.word ?? "") {
                add(.serverSideEffect)
            } else if word == "FOR", let following = next?.word, Self.lockingForWords.contains(following) {
                add(.lockingRead)
            } else if word == "LOCK", next?.word == "IN" {
                add(.lockingRead)
            } else if Self.lockingHints.contains(word) {
                add(.lockingRead)
            }
        }
        return found
    }

    /// What calling the function named `name`, uppercased, does: nil for a
    /// function with no side effect on the list.
    private static func callEffect(of name: String) -> WriteEffect? {
        if name == "PG_TERMINATE_BACKEND" || name == "PG_CANCEL_BACKEND" { return .sessionControl }
        return SQLReadProof.actsWhenCalled(name) ? .serverSideEffect : nil
    }

    /// `KILL`-style session id inside `pg_terminate_backend(…)`: only a
    /// literal number names one session. Nil when the argument stands in
    /// front of the name.
    private func sessionArgument(_ tokens: [Token], ofCallAt index: Int) -> String? {
        let open = index + 1
        guard open + 2 < tokens.count, tokens[open].kind == .punctuation("("), tokens[open + 1].kind == .number,
              tokens[open + 2].kind == .punctuation(")")
        else { return nil }
        return tokens[open + 1].text(in: source)
    }

    /// True when a `WHERE` belongs to the write at `writeAt` itself: at its
    /// own parenthesis depth, before the parenthesis around it closes.
    private mutating func hasWhere(_ tokens: [Token], writeAt index: Int) -> Bool {
        let depth = tokens[index].depth
        var position = index + 1
        while position < tokens.count, tokens[position].depth >= depth {
            steps += 1
            if tokens[position].depth == depth, tokens[position].word == "WHERE" { return true }
            position += 1
        }
        return false
    }

    // MARK: Wrappers

    /// An EXPLAIN is a read when the server is known to plan the statement
    /// behind it and no more. Otherwise it is that statement: PostgreSQL's
    /// and MySQL's ANALYZE runs it
    /// (https://www.postgresql.org/docs/current/sql-explain.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/explain.html#explain-analyze),
    /// and an option or a statement not known here may. A server that skips
    /// an executable comment reads another text, so an EXPLAIN with such a
    /// comment is not known to plan either; when the EXPLAIN itself stands
    /// in one, that server runs whatever comes after the comment.
    private mutating func explain(
        _ tokens: [Token], leadIndex: Int, display: String,
        operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        let prefix = SQLExplainPrefix(tokens, after: leadIndex, in: source)
        steps += prefix.steps
        let variable = prefix.setsVariable ? [operation(.sessionState, nil)] : []
        let analyzesLater = analyzeFollowsStatement(tokens, prefix: prefix)
        steps += tokens.count
        let variesByServer = tokens.contains(where: \.followsSkippableComment)
        if !variesByServer, !analyzesLater, isOnlyPlanned(tokens, prefix: prefix) {
            let carried = callsWhilePlanning(tokens, prefix: prefix, operation: operation) + variable
            return carried.isEmpty ? [operation(.read, nil)] : carried
        }
        // One EXPLAIN never wraps another, so a second one is not read as
        // the statement: a long run of them would recurse once for each.
        guard let target = prefix.target, !Self.explainVerbs.contains(tokens[target].word ?? "") else {
            return [operation(.unknown, nil)]
        }
        let behind = classifyStatement(Array(tokens[target...]), display: display)
        let isUnproven = analyzesLater || tokens[...leadIndex].contains(where: \.followsSkippableComment)
        return behind + variable + (isUnproven ? [operation(.unknown, nil)] : [])
    }

    private func isOnlyPlanned(_ tokens: [Token], prefix: SQLExplainPrefix) -> Bool {
        // SQLite's EXPLAIN never runs the statement
        // (https://www.sqlite.org/lang_explain.html), but some pragmas are
        // applied while they are compiled
        // (https://www.sqlite.org/pragma.html).
        if driver == .sqlite || driver == .libsql {
            return prefix.target.map { tokens[$0].word != "PRAGMA" } ?? true
        }
        guard !prefix.mayRun else { return false }
        guard let target = prefix.target, !prefix.explainsConnection else { return true }
        return SQLExplain.opensPlannedStatement(tokens[target...]) || describesTable(tokens[target...])
    }

    /// The side effects of the functions MySQL and MariaDB can call to plan
    /// `tokens`. MySQL documents it for a derived table
    /// (https://dev.mysql.com/doc/refman/8.4/en/derived-tables.html).
    /// Observed with a plain EXPLAIN: MySQL 8.4.13 and 9.7.4 took a
    /// `GET_LOCK` in a derived table, a subquery, a WHERE, a HAVING, the ON
    /// of a joined UPDATE, and the VALUES of an INSERT into a partitioned
    /// table, and MariaDB 11.8.10 took it in a derived table and advanced a
    /// sequence there. A call in the select list of a SELECT or the SET of
    /// an UPDATE, before any of these, was left alone, so it does not count.
    /// The text does not show whether a table is partitioned, so a listed
    /// function counts anywhere in an INSERT or REPLACE. A sequence does
    /// not: only MariaDB has them, and 11.8.10 left the sequence and the
    /// lock alone for a partitioned table too.
    private mutating func callsWhilePlanning(
        _ tokens: [Token], prefix: SQLExplainPrefix, operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        guard driver == .mysql, let target = prefix.target else { return [] }
        let start = tokens.indices.dropFirst(target).first { index in
            steps += 1
            switch tokens[index].word {
            case "FROM", "WHERE", "ON", "HAVING": return true
            case "SELECT", "WITH", "VALUES", "TABLE": return index > target && tokens[index - 1].kind == .punctuation("(")
            default: return false
            }
        }
        var called: [ClassifiedOperation] = []
        if let start {
            called = extras(tokens, from: start, readLike: false, operation: operation).filter { found in
                if case .dataWrite = found.effect { return false }
                return true
            }
        }
        let isInsert = tokens[target].word == "INSERT" || tokens[target].word == "REPLACE"
        if called.isEmpty, isInsert, callsListedFunction(tokens[target...]) {
            called = [operation(.serverSideEffect, nil)]
        }
        return called
    }

    private mutating func callsListedFunction(_ tokens: ArraySlice<Token>) -> Bool {
        steps += tokens.count
        let tokens = Array(tokens)
        return tokens.indices.contains { index in
            guard SQLCallNotation.isCalled(tokens, at: index, driver: driver) else { return false }
            let name = tokens[index].word ?? Self.unquoted(tokens[index].text(in: source)).uppercased()
            return SQLReadProof.isSideEffectFunction(name)
        }
    }

    /// MySQL's `EXPLAIN table [column | 'pattern']` lists columns.
    private func describesTable(_ tokens: ArraySlice<Token>) -> Bool {
        guard driver == .mysql || driver == nil else { return false }
        var index = tokens.startIndex
        while index < tokens.endIndex, namePart(tokens[index]) != nil {
            index += 1
            guard index + 1 < tokens.endIndex, tokens[index].kind == .punctuation(".") else { break }
            index += 1
        }
        guard index > tokens.startIndex else { return false }
        guard index < tokens.endIndex else { return true }
        return index + 1 == tokens.endIndex && namePart(tokens[index]) != nil
    }

    /// True when a bare ANALYZE follows the statement of a MySQL EXPLAIN.
    /// The word is reserved there
    /// (https://dev.mysql.com/doc/refman/8.4/en/keywords.html), so the
    /// statement before it stands in an executable comment, and a server
    /// older than the comment's version reads the ANALYZE as the option.
    private mutating func analyzeFollowsStatement(_ tokens: [Token], prefix: SQLExplainPrefix) -> Bool {
        guard driver == .mysql, !prefix.mayRun, let target = prefix.target else { return false }
        steps += tokens.count - target
        return tokens.indices.dropFirst(target + 1).contains { index in
            tokens[index].word == "ANALYZE" && tokens[index - 1].kind != .punctuation(".")
        }
    }

    /// MariaDB's ANALYZE runs the statement it wraps: "ANALYZE UPDATE or
    /// ANALYZE DELETE will actually make updates/deletes"
    /// (https://mariadb.com/kb/en/analyze-statement/). Followed by anything
    /// else, ANALYZE only gathers statistics: MySQL's `ANALYZE TABLE`,
    /// PostgreSQL's and SQLite's `ANALYZE [name]`. A `(` opens a query only
    /// on MariaDB; PostgreSQL's opens an option list.
    private mutating func analyze(
        _ tokens: [Token], leadIndex: Int, display: String,
        operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        var index = leadIndex + 1
        if index + 2 < tokens.count, tokens[index].word == "FORMAT", tokens[index + 1].kind == .punctuation("=") {
            steps += 3
            index += 3
        }
        guard index < tokens.count else { return [operation(.statistics, nil)] }
        guard analyzeWraps(tokens[index...]) else { return [operation(.statistics, nil)] }
        return classifyStatement(Array(tokens[index...]), display: display)
    }

    private func analyzeWraps(_ tokens: ArraySlice<Token>) -> Bool {
        guard let first = tokens.first else { return false }
        // VALUES can name a table on PostgreSQL, and `(` opens options.
        let canBeMariaDB = driver == .mysql || driver == nil
        guard let word = first.word else { return canBeMariaDB && SQLExplain.opensParenthesizedQuery(tokens) }
        if word == "VALUES" { return canBeMariaDB }
        return Self.analyzeTargets.contains(word)
    }

    /// A PostgreSQL DO block is lexed again so a DELETE, DROP or TRUNCATE
    /// inside it is classified like one outside. Dynamic SQL run with
    /// EXECUTE stays unreadable, which the block's own `.procedural`
    /// already covers.
    private mutating func doBody(_ tokens: [Token], leadIndex: Int) -> [ClassifiedOperation] {
        var block: SQLSecretRedactor.MaskedText?
        for token in tokens[(leadIndex + 1)...] {
            steps += 1
            block = masked.body(of: token)
            if block != nil { break }
        }
        guard let block else { return [] }
        var body = SQLStatementClassifier(source: block.source, driver: .postgres)
        body.masked = block
        let lexed = SQLLexer.lex(block.source, driver: .postgres)
        var operations: [ClassifiedOperation] = []
        for statement in lexed.statements {
            for piece in body.pieces(of: statement) {
                let start = piece.indices.first { index in
                    guard let word = piece[index].word, Self.blockWriteLeads.contains(word) else { return false }
                    return index == 0 || !Self.clauseWords.contains(piece[index - 1].word ?? "")
                }
                if let start {
                    operations += body.classifyStatement(Array(piece[start...]))
                } else {
                    let shown = body.text(of: piece)
                    operations += body.extras(piece, from: 0, readLike: false) { effect, name in
                        ClassifiedOperation(effect: effect, display: shown, typedName: name)
                    }
                }
            }
        }
        steps += body.steps
        return operations
    }

    // MARK: Statement kinds

    private func beginEffect(next: String?) -> WriteEffect {
        switch driver {
        case .sqlserver:
            // T-SQL's BEGIN opens a block unless TRAN or TRANSACTION follows
            // (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-end-transact-sql).
            return ["TRAN", "TRANSACTION", "DISTRIBUTED"].contains(next ?? "") ? .transactionControl : .procedural
        case .mysql:
            // MariaDB's `BEGIN NOT ATOMIC` runs a compound statement
            // (https://mariadb.com/kb/en/begin-end/).
            return next == "NOT" ? .procedural : .transactionControl
        default:
            return .transactionControl
        }
    }

    /// Whether `tokens` open MariaDB's `SET STATEMENT … FOR`. An assignment
    /// to a variable named `statement` does not.
    private func opensSetStatement(_ tokens: ArraySlice<Token>) -> Bool {
        guard driver == .mysql || driver == nil else { return false }
        let opening = Array(tokens.prefix(3))
        guard opening.count == 3, opening[0].word == "SET", opening[1].word == "STATEMENT" else { return false }
        return opening[2].kind != .punctuation("=") && opening[2].kind != .punctuation(":")
    }

    /// MariaDB runs the statement behind FOR while the settings in front of
    /// it hold, and puts them back afterwards
    /// (https://mariadb.com/kb/en/set-statement/), so it is that statement
    /// that counts. A value can be an expression that calls a function. Not
    /// recognized when nothing follows a FOR, and for one such statement in
    /// another: MariaDB runs that (observed on 11.8.10), but a long run of
    /// them would recurse once for each.
    private mutating func setStatement(
        _ tokens: [Token], leadIndex: Int, display: String,
        operation: (WriteEffect, String?) -> ClassifiedOperation
    ) -> [ClassifiedOperation] {
        let depth = tokens[leadIndex].depth
        steps += tokens.count
        let end = tokens.indices.dropFirst(leadIndex + 2).first { tokens[$0].depth == depth && tokens[$0].word == "FOR" }
        guard !isBehindSetStatement, let end, end + 1 < tokens.count else { return [operation(.unknown, nil)] }
        isBehindSetStatement = true
        defer { isBehindSetStatement = false }
        let settings = extras(Array(tokens[..<end]), from: leadIndex, readLike: false, operation: operation)
        return settings + classifyStatement(Array(tokens[(end + 1)...]), display: display)
    }

    /// SET changes the session, except MySQL's global and persisted
    /// variables, which change the server for every session
    /// (https://dev.mysql.com/doc/refman/8.4/en/set-variable.html), and its
    /// password and default role statements.
    private mutating func setEffect(_ tokens: [Token], leadIndex: Int) -> WriteEffect {
        guard driver == .mysql || driver == nil else { return .sessionState }
        let next = leadIndex + 1 < tokens.count ? tokens[leadIndex + 1].word : nil
        if next == "PASSWORD" { return .privilege }
        if next == "DEFAULT", leadIndex + 2 < tokens.count, tokens[leadIndex + 2].word == "ROLE" { return .privilege }
        for token in tokens[(leadIndex + 1)...] where token.depth == 0 {
            steps += 1
            guard let word = token.word else { continue }
            if Self.serverScopes.contains(word) { return .serverSideEffect }
            if Self.serverScopes.contains(where: { word == "@@" + $0 || word.hasPrefix("@@" + $0 + ".") }) {
                return .serverSideEffect
            }
        }
        return .sessionState
    }

    /// SQLite pragmas that only report, with or without an argument
    /// (https://www.sqlite.org/pragma.html). An assignment, or an argument
    /// to any other pragma, changes the database or the connection.
    private func pragmaEffect(_ tokens: [Token], leadIndex: Int) -> WriteEffect {
        guard driver == .sqlite || driver == .libsql else { return .unknown }
        var nameIndex = leadIndex + 1
        if nameIndex + 2 < tokens.count, tokens[nameIndex + 1].kind == .punctuation(".") { nameIndex += 2 }
        guard nameIndex < tokens.count, let name = tokens[nameIndex].word else { return .unknown }
        let rest = tokens[(nameIndex + 1)...]
        if rest.contains(where: { $0.kind == .punctuation("=") }) { return .serverSideEffect }
        if rest.first?.kind == .punctuation("(") {
            return Self.reportingPragmas.contains(name) ? .read : .serverSideEffect
        }
        return Self.pragmasWithEffects.contains(name) ? .serverSideEffect : .read
    }

    /// ALTER loses data when it drops anything but a default, a NOT NULL,
    /// an identity, a generated expression or an index. A bare
    /// `DROP name` drops a column on MySQL and PostgreSQL.
    private mutating func dropsData(_ tokens: [Token], leadIndex: Int) -> Bool {
        let depth = tokens[leadIndex].depth
        for index in tokens.indices where index > leadIndex && tokens[index].depth == depth {
            steps += 1
            if tokens[index].word == "TRUNCATE" { return true }
            guard tokens[index].word == "DROP" else { continue }
            let next = index + 1 < tokens.count ? tokens[index + 1].word : nil
            if !Self.dropsWithoutDataLoss.contains(next ?? "") { return true }
        }
        return false
    }

    // MARK: Typed names

    /// The object a DROP, TRUNCATE or ALTER names, unqualified and
    /// unquoted, keeping a `.` inside a quoted name. A MySQL account keeps
    /// its host: `bob@%`. Nil when no name follows, or, with `single`, when
    /// several objects are named.
    private mutating func objectName(_ tokens: [Token], from start: Int, single: Bool) -> String? {
        var index = start
        while index < tokens.count, let word = tokens[index].word, Self.objectKindWords.contains(word) {
            steps += 1
            index += 1
        }
        var name: String?
        while index < tokens.count, let part = namePart(tokens[index]) {
            steps += 1
            name = part
            index += 1
            guard index + 1 < tokens.count, tokens[index].kind == .punctuation(".") else { break }
            index += 1
        }
        guard var name, !name.isEmpty else { return nil }
        if index < tokens.count {
            if tokens[index].kind == .punctuation("@"), index + 1 < tokens.count, let host = namePart(tokens[index + 1]) {
                name += "@" + host
                index += 2
            } else if let word = tokens[index].word, word.hasPrefix("@") {
                name += tokens[index].text(in: source)
                index += 1
            }
        }
        if single {
            let depth = tokens[start - 1].depth
            for token in tokens[index...] where token.depth == depth {
                steps += 1
                if token.kind == .punctuation(",") { return nil }
            }
        }
        return name
    }

    private func namePart(_ token: Token) -> String? {
        switch token.kind {
        case .word: return token.text(in: source)
        case .quotedIdentifier, .string: return Self.unquoted(token.text(in: source))
        default: return nil
        }
    }

    // MARK: Ambiguity

    /// With an engine known, the lexer reads each form the way that engine
    /// does. What stays ambiguous: control characters, unterminated
    /// literals, unexpected characters, and a backslash before a quote in a
    /// literal, which MySQL reads as an escape unless NO_BACKSLASH_ESCAPES
    /// is set (https://dev.mysql.com/doc/refman/8.4/en/string-literals.html)
    /// and PostgreSQL reads as one unless standard_conforming_strings is on
    /// (https://www.postgresql.org/docs/current/runtime-config-compatible.html#GUC-STANDARD-CONFORMING-STRINGS).
    /// With no engine known every hazard is ambiguous.
    /// `steps` grows by the tokens visited.
    static func isAmbiguous(_ lexed: SQLLexResult, driver: DriverID?, steps: inout Int) -> Bool {
        guard let driver else { return !lexed.hazards.isEmpty }
        if !lexed.hazards.isDisjoint(with: [.controlCharacter, .unterminated, .nonWordCharacter]) { return true }
        // SQL Server, SQLite and libSQL never escape with a backslash in a
        // literal (https://learn.microsoft.com/en-us/sql/t-sql/data-types/constants-transact-sql,
        // https://www.sqlite.org/lang_expr.html#literal_values_constants_), so
        // there it reads one way.
        guard driver == .mysql || driver == .postgres, lexed.hazards.contains(.backslash) else { return false }
        for statement in lexed.statements {
            for token in statement.tokens where token.kind == .string {
                steps += 1
                let text = token.text(in: lexed.text)
                // An `E'...'` string escapes on every PostgreSQL server.
                if driver == .postgres, text.first == "E" || text.first == "e" { continue }
                if backslashPrecedesQuote(text) { return true }
            }
        }
        return false
    }

    /// True when an odd run of backslashes stands before the literal's
    /// quote character, the one place the two readings end the literal
    /// differently.
    private static func backslashPrecedesQuote(_ literal: String) -> Bool {
        guard let quote = literal.unicodeScalars.last else { return false }
        var run = 0
        for scalar in literal.unicodeScalars {
            if scalar == "\\" {
                run += 1
                continue
            }
            if scalar == quote, run % 2 == 1 { return true }
            run = 0
        }
        return false
    }

    // MARK: Names

    /// A quoted name or literal without its quotes: `"a""b"` → `a"b`,
    /// `[a]]b]` → `a]b`, `N'x'` → `x`.
    static func unquoted(_ text: String) -> String {
        var scalars = Substring(text)
        while let first = scalars.first, first != "'", first != "\"", first != "`", first != "[" {
            scalars = scalars.dropFirst()
        }
        guard let open = scalars.first else { return text }
        let close: Character = open == "[" ? "]" : open
        var inner = scalars.dropFirst()
        if inner.last == close { inner = inner.dropLast() }
        return inner.replacingOccurrences(of: String([close, close]), with: String(close))
    }

    // MARK: Word lists

    private static func dataWriteKind(_ word: String, opensCall: Bool) -> WriteEffect.DataWriteKind? {
        switch word {
        case "INSERT", "UPSERT": .insert
        case "UPDATE": .update
        case "DELETE": .delete
        case "MERGE": .merge
        // `replace(...)` is the string function every engine has.
        case "REPLACE": opensCall ? nil : .replace
        default: nil
        }
    }

    private static let accountWords: Set<String> = ["USER", "ROLE", "LOGIN", "GROUP"]

    private static let insertIntoPrefixes: Set<String> = [
        "INSERT", "REPLACE", "MERGE", "UPSERT", "IGNORE", "LOW_PRIORITY", "DELAYED", "HIGH_PRIORITY",
    ]

    private static let lockingForWords: Set<String> = ["UPDATE", "SHARE", "NO", "KEY"]

    /// SQL Server table hints that take update or exclusive locks, or hold
    /// shared ones to the end of the transaction
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-table).
    private static let lockingHints: Set<String> = ["UPDLOCK", "XLOCK", "TABLOCKX", "TABLOCK", "HOLDLOCK"]

    private static let explainVerbs: Set<String> = ["EXPLAIN", "DESCRIBE", "DESC", "ANALYZE", "ANALYSE"]

    private static let analyzeTargets: Set<String> = ["SELECT", "INSERT", "UPDATE", "DELETE", "REPLACE", "WITH"]

    private static let serverScopes: Set<String> = ["GLOBAL", "PERSIST", "PERSIST_ONLY"]

    /// The words that begin a T-SQL statement this type tells apart. All of
    /// them are reserved, so none can be a procedure's bare name
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
    private static let transactSQLLeads: Set<String> = [
        "SELECT", "WITH", "BEGIN", "COMMIT", "ROLLBACK", "SAVE", "END", "SET", "USE", "DECLARE", "OPEN", "FETCH",
        "CLOSE", "DEALLOCATE", "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "ALTER", "DROP", "TRUNCATE", "GRANT",
        "REVOKE", "DENY", "KILL", "EXEC", "EXECUTE", "IF", "WHILE", "GOTO", "RETURN", "PRINT", "RAISERROR",
        "CHECKPOINT", "DBCC", "BACKUP", "RESTORE", "SHUTDOWN", "RECONFIGURE", "BULK", "WAITFOR",
    ]

    private static let serverSideLeads: Set<String> = [
        "COPY", "LOAD", "VACUUM", "REINDEX", "CLUSTER", "REFRESH", "LOCK", "UNLOCK", "CHECKPOINT", "DBCC",
        "BACKUP", "RESTORE", "SHUTDOWN", "RECONFIGURE", "BULK", "NOTIFY", "ATTACH", "DETACH", "OPTIMIZE",
        "REPAIR", "FLUSH", "PURGE", "INSTALL", "UNINSTALL", "CHECK", "CHECKSUM", "STOP", "CHANGE", "RESTART",
        "WAITFOR", "CACHE", "HANDLER",
    ]

    private static let reportingPragmas: Set<String> = [
        "TABLE_INFO", "TABLE_XINFO", "TABLE_LIST", "INDEX_LIST", "INDEX_INFO", "INDEX_XINFO",
        "FOREIGN_KEY_LIST", "FOREIGN_KEY_CHECK", "INTEGRITY_CHECK", "QUICK_CHECK",
    ]

    /// Pragmas that act even with no argument: they analyze, checkpoint,
    /// vacuum or free memory.
    private static let pragmasWithEffects: Set<String> = [
        "OPTIMIZE", "WAL_CHECKPOINT", "INCREMENTAL_VACUUM", "SHRINK_MEMORY",
    ]

    private static let dropsWithoutDataLoss: Set<String> = [
        "DEFAULT", "NOT", "IDENTITY", "EXPRESSION", "INDEX", "KEY", "PERIOD",
    ]

    /// Words between DROP, TRUNCATE or ALTER and the object's name.
    private static let objectKindWords: Set<String> = [
        "TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE", "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "SEQUENCE",
        "IF", "EXISTS", "ONLY", "MATERIALIZED", "USER", "ROLE", "LOGIN", "GROUP", "TEMPORARY", "TEMP", "TYPE",
        "DOMAIN", "EXTENSION", "CONCURRENTLY", "FOREIGN", "EVENT", "TABLESPACE", "SERVER", "POLICY", "RULE",
        "COLLATION", "AGGREGATE", "OPERATOR", "PUBLICATION", "SUBSCRIPTION", "STATISTICS", "SYNONYM",
    ]

    /// Statements inside a PL/pgSQL block that change data or schema.
    private static let blockWriteLeads: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "DROP", "TRUNCATE", "ALTER"]

    /// Words after which a write keyword is part of a clause, as in
    /// `ON DELETE CASCADE` or `FOR UPDATE`, rather than a statement.
    private static let clauseWords: Set<String> = ["ON", "FOR", "KEY", "OF", "OR", "BEFORE", "AFTER", "INSTEAD"]
}

extension SQLStatementClassifier.Token {
    func text(in source: String) -> String {
        String(source.unicodeScalars[range])
    }
}
