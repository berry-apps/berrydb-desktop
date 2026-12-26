/// What a T-SQL batch holds, read while its bytes arrive, to decide whether
/// its statements can be sent one by one.
///
/// The server takes a script batch by batch, and `GO` ends one
/// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/sql-server-utilities-statements-go).
/// Sent one by one, a statement that fails is named by its own line and the
/// ones after it do not run. That gives the same result only for statements
/// that share nothing but the session, so this is a list of what is known to
/// be independent: a batch with anything else in it stays whole.
struct TransactSQLBatchWords {
    private var words: ScriptWordReader
    /// Followed for the text of an editor only.
    fileprivate var links: TransactSQLStatementLinks?
    private var isAtStatementStart = true
    private var previous = ""
    /// Every statement so far can be sent on its own.
    private(set) var isIndependent = true
    /// The batch asks what the statement before did, which the server no
    /// longer says in the next batch, or once the app has sent a statement of
    /// its own in between: SCOPE_IDENTITY() is then NULL
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/scope-identity-transact-sql).
    private(set) var readsWhatCameBefore = false
    /// A procedure, function, trigger or view, which goes on to the end of its
    /// batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-procedure-transact-sql).
    private(set) var definesModule = false
    /// The current statement has the word MERGE in it.
    private(set) var hasMerge = false

    init(links: TransactSQLStatementLinks? = nil) {
        self.links = links
        // The links compare names, which have up to 128 characters
        // (https://learn.microsoft.com/en-us/sql/relational-databases/databases/database-identifiers).
        words = links == nil ? ScriptWordReader() : ScriptWordReader(longest: 128)
    }

    /// Statements that work the same alone as in a batch. A statement needs no
    /// `;` before it, so the words that make a batch more than a list of
    /// these are looked for everywhere, not only at its start.
    private static let independentLeads: Set<String> = [
        "insert", "update", "delete", "merge", "with", "select", "set", "create", "alter", "drop", "truncate", "grant", "revoke", "deny",
        "exec", "execute", "use", "print", "dbcc", "bulk", "commit", "rollback", "save", "enable", "disable",
    ]

    /// Reserved words after which `IF EXISTS` belongs to a DROP
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-table-transact-sql).
    private static let droppedKinds: Set<String> = [
        "table", "view", "procedure", "proc", "function", "trigger", "index", "column", "constraint", "schema", "database", "user",
    ]

    mutating func read(_ byte: UInt8) {
        guard let word = words.read(byte) else { return }
        read(word: word)
    }

    mutating func endWord() {
        guard let word = words.end() else { return }
        read(word: word)
    }

    /// A quoted name where a statement starts calls a procedure.
    mutating func readQuoted() {
        endWord()
        if isAtStatementStart { read(word: "") }
    }

    /// Call at a `;`, once `endWord` has been.
    mutating func endStatement() {
        if previous == "begin" { isIndependent = false }
        isAtStatementStart = true
        hasMerge = false
        previous = ""
    }

    private mutating func read(word: String) {
        defer { previous = word }
        links?.read(word, after: previous, opensStatement: isAtStatementStart)
        if isAtStatementStart {
            isAtStatementStart = false
            if word != "begin", !Self.independentLeads.contains(word) { isIndependent = false }
        }
        // BEGIN opens a block unless TRAN follows it.
        if previous == "begin", !["tran", "transaction", "distributed"].contains(word) { isIndependent = false }
        switch word {
        case "scope_identity", "rowcount_big", "@@rowcount", "@@error":
            isIndependent = false
            readsWhatCameBefore = true
        case "merge":
            hasMerge = true
        case "declare", "while", "return", "goto":
            isIndependent = false
        case "if" where !Self.droppedKinds.contains(previous):
            isIndependent = false
        case "procedure", "proc", "function", "trigger", "view":
            guard previous == "create" || previous == "alter" else { return }
            isIndependent = false
            definesModule = true
        default:
            // A variable, which ends with its batch, or a parameter's name.
            if word.hasPrefix("@") { isIndependent = false }
        }
    }
}

/// Which statements of a T-SQL batch in an editor have to be sent together.
///
/// The editor shows one result for each text it sends and stops at the first
/// that fails, so it sends every statement on its own, except where one means
/// something only next to an earlier one: a variable ends with its batch, and
/// a block, or the body of a routine, is one statement whatever `;` it holds.
/// A file shows no results, so `TransactSQLBatchWords.isIndependent` can keep
/// a batch whole on less than that.
///
/// `joinsOnlySyntax` is for the one statement at the caret: only a block, an
/// `ELSE` and the body of a routine are then kept together. Explain refuses a
/// text of several statements, and a run of one `SELECT` must not bring along
/// the `DELETE` between it and the variable it reads.
struct TransactSQLStatementLinks {
    private let joinsOnlySyntax: Bool

    init(joinsOnlySyntax: Bool = false) { self.joinsOnlySyntax = joinsOnlySyntax }

    private enum Module {
        /// A procedure or a trigger, whose body is all of the batch after it
        /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-procedure-transact-sql).
        case endsWithBatch
        /// A function or a view, whose body is one block or one statement.
        case endsWithStatement
    }

    /// The first statement that has to be sent with the current one, which
    /// is the current one itself when it needs none.
    private(set) var firstNeeded = 0
    private var current = 0
    /// The statement that declares each variable.
    private var variables: [String: Int] = [:]
    private var isDeclaring = false
    /// `GRANT CREATE PROCEDURE TO …` names a permission.
    private var namesPermissions = false
    /// Every BEGIN and CASE that no END has closed yet.
    private var openBlocks = 0
    /// The last END closed a block.
    private var closedBlock = false
    private var blockStart = 0
    private var module: Module?
    private var moduleStart = 0
    private var lastInsert: Int?
    /// Every later statement has to be sent with this one.
    private var keepsFrom: Int?

    /// What follows BEGIN where it opens no block
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-transaction-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/begin-dialog-conversation-transact-sql).
    private static let beginsWithoutBlock: Set<String> = ["tran", "transaction", "distributed", "dialog", "conversation"]

    mutating func read(_ word: String, after previous: String, opensStatement: Bool) {
        guard module != .endsWithBatch else { return }
        if opensStatement { namesPermissions = ["grant", "revoke", "deny"].contains(word) }
        switch word {
        case "begin", "case":
            if openBlocks == 0 { blockStart = current }
            openBlocks += 1
        case "end":
            closedBlock = openBlocks > 0
            openBlocks = max(0, openBlocks - 1)
        case "conversation" where previous == "end":
            // `END CONVERSATION` is a statement and closes no block
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/end-conversation-transact-sql).
            if closedBlock { openBlocks += 1 }
        case _ where previous == "begin" && Self.beginsWithoutBlock.contains(word):
            openBlocks = max(0, openBlocks - 1)
        case "procedure", "proc", "trigger", "function", "view":
            guard previous == "create" || previous == "alter", !namesPermissions else { return }
            module = word == "function" || word == "view" ? .endsWithStatement : .endsWithBatch
            moduleStart = current
        default:
            if module == nil { readOutsideModule(word, after: previous, opensStatement: opensStatement) }
        }
    }

    private mutating func readOutsideModule(_ word: String, after previous: String, opensStatement: Bool) {
        if word == "else", opensStatement { need(current - 1) }
        guard !joinsOnlySyntax else { return }
        switch word {
        case "declare":
            isDeclaring = true
        case "insert", "merge":
            lastInsert = current
        case "scope_identity":
            // NULL in the next batch
            // (https://learn.microsoft.com/en-us/sql/t-sql/functions/scope-identity-transact-sql).
            // @@ROWCOUNT and @@ERROR belong to the session and stay.
            if let lastInsert { need(lastInsert) }
        case "local" where previous == "cursor":
            keepAll(from: current)
        case "return":
            keepAll(from: current)
        case "goto":
            // The label can stand anywhere in the batch.
            keepAll(from: 0)
        default:
            guard word.hasPrefix("@"), !word.hasPrefix("@@") else { return }
            // A name that no statement declares is a parameter's.
            if let declaration = variables[word] {
                need(declaration)
            } else if isDeclaring {
                variables[word] = current
            }
        }
    }

    /// Goes on to the statement with this number in the batch.
    mutating func begin(statement number: Int) {
        if openBlocks == 0, module == .endsWithStatement { module = nil }
        current = number
        firstNeeded = number
        isDeclaring = false
        if openBlocks > 0 { need(blockStart) }
        if module != nil { need(moduleStart) }
        if let keepsFrom { need(keepsFrom) }
    }

    private mutating func need(_ statement: Int) {
        firstNeeded = max(0, min(firstNeeded, statement))
    }

    private mutating func keepAll(from statement: Int) {
        keepsFrom = min(keepsFrom ?? statement, statement)
        need(statement)
    }
}

/// The batch of a T-SQL script that `SQLScriptSplitter` is reading, with the
/// statements in it that could be sent one by one.
struct TransactSQLBatch {
    struct Piece {
        /// In the text of the batch, without the `;` that ends it unless the
        /// statement needs one.
        var range: Range<Int>
        let endWithTerminator: Int
        /// Of its first word, after any comment.
        let line: Int
        let byteOffset: Int
        /// The first statement of the batch to be sent with this one.
        let firstNeeded: Int
    }

    /// How much of a batch is held to see whether its statements are
    /// independent. A script without any `GO` is one batch, and a file of
    /// rows must not be read into memory whole.
    static let heldBytes = 1 << 20
    /// The rounds of a batch are listed before a run, so there is a limit.
    static let mostRepeats = 10_000
    /// The same for all rounds of one batch together. A statement of a list
    /// takes about 100 bytes, so 5,000 before a `GO 10000` would fill 5 GB.
    static let mostStatements = 1_000_000

    var words: TransactSQLBatchWords
    var pieces: [Piece] = []
    /// Its first statements have been handed out.
    var isStreamed = false
    private var start: (index: Int, byteOffset: Int)?
    /// The first line of the statement being read, after any comment.
    private(set) var line: Int?

    init(links: TransactSQLStatementLinks? = nil) {
        words = TransactSQLBatchWords(links: links)
    }

    /// The pieces in the groups that have to be sent together.
    var linkedPieces: [Range<Int>] {
        var groups: [Range<Int>] = []
        var end = pieces.count
        while end > 0 {
            var start = end - 1, index = end - 1
            while index >= start {
                start = min(start, pieces[index].firstNeeded)
                index -= 1
            }
            groups.append(start..<end)
            end = start
        }
        return groups.reversed()
    }

    /// The statement being read is more than comments so far.
    var hasCode: Bool { line != nil }

    mutating func beginPiece(at index: Int, byteOffset: Int) {
        if start == nil { start = (index, byteOffset) }
    }

    mutating func readCode(line: Int) {
        if self.line == nil { self.line = line }
    }

    /// Comments alone are no statement.
    mutating func endPiece(at end: Int, hasTerminator: Bool) {
        words.endWord()
        if let start, let line {
            // MERGE is refused without its `;`
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/merge-transact-sql).
            let pieceEnd = hasTerminator && !words.hasMerge ? end - 1 : end
            pieces.append(Piece(
                range: start.index..<pieceEnd, endWithTerminator: end, line: line, byteOffset: start.byteOffset,
                firstNeeded: words.links?.firstNeeded ?? pieces.count
            ))
            words.links?.begin(statement: pieces.count)
        }
        words.endStatement()
        start = nil
        line = nil
    }
}
