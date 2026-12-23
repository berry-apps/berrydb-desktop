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
    private var words = ScriptWordReader()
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

/// The batch of a T-SQL script that `SQLScriptSplitter` is reading, with the
/// statements in it that could be sent one by one.
struct TransactSQLBatch {
    struct Piece {
        /// In the text of the batch, without the `;` that ends it unless the
        /// statement needs one.
        var range: Range<Int>
        /// Of its first word, after any comment.
        let line: Int
        let byteOffset: Int
    }

    /// How much of a batch is held to see whether its statements are
    /// independent. A script without any `GO` is one batch, and a file of
    /// rows must not be read into memory whole.
    static let heldBytes = 1 << 20

    var words = TransactSQLBatchWords()
    var pieces: [Piece] = []
    /// Its first statements have been handed out.
    var isStreamed = false
    private var start: (index: Int, byteOffset: Int)?
    /// The first line of the statement being read, after any comment.
    private(set) var line: Int?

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
            let end = hasTerminator && !words.hasMerge ? end - 1 : end
            pieces.append(Piece(range: start.index..<end, line: line, byteOffset: start.byteOffset))
        }
        words.endStatement()
        start = nil
        line = nil
    }
}
