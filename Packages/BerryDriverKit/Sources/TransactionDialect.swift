/// How one engine opens and ends a transaction, sets a savepoint inside it,
/// and treats schema changes made in it. Every app path that groups its
/// statements takes the statements from here through
/// `SQLDialect.transactions`, so no path spells one itself.
///
/// A statement is nil where the engine has none. A caller that gets nil has
/// nothing to send and must not report what it runs as one unit.
public struct TransactionDialect: Sendable, Equatable {
    public enum Support: Sendable, Equatable {
        /// No statement groups others; each one stands on its own.
        case none
        /// The statements below group others.
        case sql
    }

    /// What a CREATE, ALTER or DROP does inside a transaction.
    public enum DDLBehavior: Sendable, Equatable {
        /// It is undone with the transaction.
        case transactional
        /// It commits the open transaction first and cannot be undone.
        case implicitCommit
        case notApplicable
    }

    /// What setting a savepoint does while no transaction is open. It is how
    /// a connection that does not report its transaction state
    /// (`TransactionStateReporting`) can still be asked for it. Each case was
    /// observed on the servers of `Tests/docker/compose.yml` by
    /// `PostgresTransactionScopeTests`, `MySQLTransactionScopeTests` and
    /// `SQLServerTransactionScopeTests`.
    public enum SavepointOutsideTransaction: Sendable, Equatable {
        /// The engine has no savepoints.
        case unavailable
        /// The server answers with an error.
        case refused
        /// The server accepts it and forgets it at once, since the statement
        /// is a transaction of its own; releasing it then fails.
        case forgotten
        /// It opens a transaction, which releasing it commits.
        case opensTransaction
    }

    public let support: Support
    public let ddl: DDLBehavior
    public let begin: String?
    public let commit: String?
    public let rollback: String?
    /// Reads, after a failed statement, what is left of the transaction: 1
    /// when it can go on, -1 when it can only be rolled back as a whole, 0
    /// when none is open. Nil where a failed statement never ends the
    /// transaction without the rollback to a savepoint failing too.
    public let stateQuery: String?
    /// One text can hold several statements with no `;` between them, so a
    /// transaction statement can stand after another statement.
    public let runsUnseparatedStatements: Bool
    public let savepointOutsideTransaction: SavepointOutsideTransaction
    /// Reads whether the session commits each statement on its own: 0 when it
    /// does not, so that a transaction is always open. Nil where a transaction
    /// opened that way is not told apart from another.
    public let autocommitQuery: String?
    private let grammar: Grammar

    /// The statements an engine reads as transaction control and its
    /// comment rules, which `isTransactionControl(_:)` follows.
    private enum Grammar: Sendable, Equatable {
        case none, postgres, mysql, sqlite, transactSQL

        /// PostgreSQL
        /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-COMMENTS)
        /// and SQL Server
        /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/slash-star-comment-transact-sql)
        /// nest block comments; MySQL and SQLite end one at the first `*/`.
        var nestsComments: Bool { self == .postgres || self == .transactSQL }
    }

    /// An engine that groups no statements.
    public static let none = TransactionDialect(
        support: .none, ddl: .notApplicable, begin: nil, commit: nil, rollback: nil, stateQuery: nil,
        runsUnseparatedStatements: false, savepointOutsideTransaction: .unavailable,
        autocommitQuery: nil, grammar: .none
    )

    /// https://www.postgresql.org/docs/current/sql-begin.html and
    /// https://www.postgresql.org/docs/current/sql-savepoint.html. A few
    /// commands, such as `CREATE INDEX CONCURRENTLY` and `CREATE DATABASE`,
    /// are refused inside a transaction
    /// (https://www.postgresql.org/docs/current/sql-createindex.html);
    /// every other schema change is undone with it.
    public static let postgres = TransactionDialect(
        support: .sql, ddl: .transactional, begin: "BEGIN", commit: "COMMIT", rollback: "ROLLBACK", stateQuery: nil,
        runsUnseparatedStatements: false, savepointOutsideTransaction: .refused,
        autocommitQuery: nil, grammar: .postgres
    )

    /// MySQL and MariaDB. `START TRANSACTION` rather than `BEGIN`, which the
    /// server also reads as the start of a compound statement
    /// (https://dev.mysql.com/doc/refman/8.4/en/commit.html).
    public static let mysql = TransactionDialect(
        support: .sql, ddl: .implicitCommit, begin: "START TRANSACTION", commit: "COMMIT", rollback: "ROLLBACK",
        stateQuery: nil, runsUnseparatedStatements: false, savepointOutsideTransaction: .forgotten,
        autocommitQuery: "SELECT @@autocommit", grammar: .mysql
    )

    /// SQLite and libSQL (https://www.sqlite.org/lang_transaction.html,
    /// https://www.sqlite.org/lang_savepoint.html). The libSQL connection
    /// recognises a transaction by the first word of these statements.
    public static let sqlite = TransactionDialect(
        support: .sql, ddl: .transactional, begin: "BEGIN", commit: "COMMIT", rollback: "ROLLBACK", stateQuery: nil,
        runsUnseparatedStatements: false, savepointOutsideTransaction: .opensTransaction,
        autocommitQuery: nil, grammar: .sqlite
    )

    /// SQL Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-transaction-transact-sql).
    /// A plain `BEGIN` starts a `BEGIN...END` block instead and fails with
    /// "Incorrect syntax near 'BEGIN'" (verified against the SQL Server of
    /// `Tests/docker/compose.yml`). An error can end the transaction or
    /// leave it only able to roll back, which `XACT_STATE()` tells
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/xact-state-transact-sql).
    public static let transactSQL = TransactionDialect(
        support: .sql, ddl: .transactional, begin: "BEGIN TRANSACTION", commit: "COMMIT TRANSACTION",
        rollback: "ROLLBACK TRANSACTION", stateQuery: "SELECT XACT_STATE()", runsUnseparatedStatements: true,
        savepointOutsideTransaction: .refused,
        autocommitQuery: nil, grammar: .transactSQL
    )

    /// Answers 1 when the current database holds objects the engine refuses
    /// to drop inside a transaction, and 0 when it holds none. Nil where every
    /// object can be dropped in one. On SQL Server these are memory-optimized
    /// tables and natively compiled modules
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/in-memory-oltp/transact-sql-constructs-not-supported-by-in-memory-oltp).
    public var objectsDroppedOnlyAloneQuery: String? {
        guard grammar == .transactSQL else { return nil }
        return """
            SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.tables WHERE is_memory_optimized = 1) \
            OR EXISTS (SELECT 1 FROM sys.sql_modules WHERE uses_native_compilation = 1) THEN 1 ELSE 0 END
            """
    }

    /// Stands behind the COMMIT or ROLLBACK that ends a transaction BerryDB
    /// opened on MySQL or MariaDB for a read of its own. It asks for what a
    /// plain one does by default
    /// (https://dev.mysql.com/doc/refman/8.4/en/commit.html). The Performance
    /// Schema keeps these words and drops comments
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-statement-digests.html),
    /// so it counts these apart from the COMMIT of an application, whose time
    /// includes the write of its changes.
    package static let ownEnding = " AND NO CHAIN NO RELEASE"

    /// Begins a transaction that is going to write and takes the lock for
    /// writing with it. Nil where `begin` makes no difference to that.
    ///
    /// The plain `BEGIN` of SQLite takes no lock. The first read then fixes
    /// what the transaction sees, and when another connection saves before its
    /// first write, that write is refused at once, however long the connection
    /// waits for a lock (https://www.sqlite.org/rescode.html#busy_snapshot).
    /// This one waits before anything is read, and until the COMMIT no other
    /// statement is refused for a lock
    /// (https://www.sqlite.org/rescode.html#busy).
    ///
    /// It takes the lock of every attached database as well, so one that
    /// another connection writes to keeps it waiting, also when the work
    /// touches the main one alone (`sqlite3BeginTransaction`, SQLite 3.51.0).
    public var beginWriting: String? { grammar == .sqlite ? "BEGIN IMMEDIATE" : nil }

    /// Sets the savepoint `name`, a plain identifier of at most 32
    /// characters, the limit of T-SQL.
    public func savepoint(_ name: String) -> String? {
        switch grammar {
        case .none: nil
        case .transactSQL: "SAVE TRANSACTION \(name)"
        case .postgres, .mysql, .sqlite: "SAVEPOINT \(name)"
        }
    }

    /// Undoes what ran since the savepoint `name`, which stays set.
    public func rollbackToSavepoint(_ name: String) -> String? {
        switch grammar {
        case .none: nil
        case .transactSQL: "ROLLBACK TRANSACTION \(name)"
        case .postgres, .mysql, .sqlite: "ROLLBACK TO SAVEPOINT \(name)"
        }
    }

    /// Removes the savepoint `name` and keeps what ran since. Nil on SQL
    /// Server, which has no such statement; setting the same name again
    /// there moves the savepoint
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/save-transaction-transact-sql).
    public func releaseSavepoint(_ name: String) -> String? {
        switch grammar {
        case .none, .transactSQL: nil
        case .postgres, .mysql, .sqlite: "RELEASE SAVEPOINT \(name)"
        }
    }

    /// Whether `statement` opens or ends a transaction or a savepoint, which
    /// would break the transaction the app holds around it. Reads the words
    /// the statement starts with, not the whole text, since it is asked for
    /// every statement of an imported script. On MySQL a text that does so
    /// only for the servers that skip, or run, an executable comment counts.
    public func isTransactionControl(_ statement: String) -> Bool {
        inAnyReading(of: { controlTokens(of: statement, skipping: $0) }, isTransactionControl)
    }

    private func isTransactionControl(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        let second = words.dropFirst().first
        switch grammar {
        case .none:
            return false
        case .postgres:
            switch first {
            case "BEGIN", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "RELEASE": return true
            case "START", "PREPARE": return second == "TRANSACTION"
            default: return false
            }
        case .sqlite:
            return ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"].contains(first)
        case .mysql:
            switch first {
            // MariaDB's `BEGIN NOT ATOMIC` runs a compound statement
            // (https://mariadb.com/kb/en/begin-end/).
            case "BEGIN": return second != "NOT"
            case "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "XA": return true
            case "START": return second == "TRANSACTION"
            case "SET": return assignsAutocommit(words)
            default: return false
            }
        case .transactSQL:
            switch first {
            case "BEGIN": return ["TRAN", "TRANSACTION", "DISTRIBUTED"].contains(second)
            case "COMMIT", "ROLLBACK": return true
            case "SAVE": return second == "TRAN" || second == "TRANSACTION"
            default: return false
            }
        }
    }

    package enum Boundary { case opens, closes }

    /// What `statement` does to the open transaction once it succeeded, for
    /// a driver that has to know without asking the server. COMMIT AND CHAIN
    /// opens the next one (https://www.postgresql.org/docs/current/sql-commit.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/commit.html). Nil for
    /// everything else, savepoints included.
    package func boundary(_ statement: String) -> Boundary? {
        let words = leadingTokens(of: statement, limit: 5)
        guard isTransactionControl(words), let first = words.first else { return nil }
        switch first {
        case "BEGIN", "START": return .opens
        case "PREPARE": return .closes
        case "COMMIT", "END", "ROLLBACK", "ABORT":
            if words.contains("TO") || words.contains("PREPARED") { return nil }
            guard let chain = words.firstIndex(of: "CHAIN") else { return .closes }
            return words[chain - 1] == "NO" ? .closes : .opens
        default: return nil
        }
    }

    /// Whether `statement` can commit the open transaction although it is
    /// not transaction control. False only for statements that never do, so
    /// a statement this list does not know counts as one that may: the
    /// caller then asks the server whether its savepoint is still there.
    /// Always false where schema changes belong to the transaction.
    ///
    /// The statements that commit are listed at
    /// https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html and
    /// https://mariadb.com/kb/en/sql-statements-that-cause-an-implicit-commit/;
    /// creating or dropping a temporary table is their documented exception.
    /// A CALL is not on the lists, but the procedure it runs can commit.
    public func mayCommitImplicitly(_ statement: String) -> Bool {
        guard ddl == .implicitCommit else { return false }
        return inAnyReading(of: { leadingTokens(of: statement, limit: 4, skipping: $0) }, mayCommitImplicitly)
    }

    /// Whether `statement` changes the schema and has saved that when it
    /// succeeds, with all that was open before it. The server counts a
    /// transaction as open all the same while autocommit is off.
    public func savesSchemaChange(_ statement: String) -> Bool {
        mayCommitImplicitly(statement) && inAnyReading(of: { leadingTokens(of: statement, limit: 1, skipping: $0) }) { words in
            words.first.map { ["CREATE", "ALTER", "DROP", "RENAME"].contains($0) } ?? false
        }
    }

    private func mayCommitImplicitly(_ words: [String]) -> Bool {
        guard let first = words.first(where: { $0 != "(" }) else { return false }
        switch first {
        case "INSERT", "REPLACE", "UPDATE", "DELETE", "SELECT", "WITH", "VALUES", "TABLE", "SHOW", "EXPLAIN", "DESCRIBE",
             "DESC", "USE", "DO":
            return false
        case "SET":
            // SET PASSWORD and SET DEFAULT ROLE write to the grant tables.
            return words.count > 1 && (words[1] == "PASSWORD" || words[1] == "DEFAULT")
        case "CREATE", "DROP":
            let modifiers = words.dropFirst()
            return !modifiers.starts(with: ["TEMPORARY"]) && !modifiers.starts(with: ["OR", "REPLACE", "TEMPORARY"])
        default:
            return true
        }
    }

    /// Whether the server can answer `statement`, which asks to commit, with
    /// a rollback and no error, so that only the command tag of the answer
    /// says what happened. PostgreSQL does so for a transaction in which a
    /// statement failed (https://www.postgresql.org/docs/current/sql-commit.html);
    /// COMMIT, END and PREPARE TRANSACTION were checked on its servers by
    /// `PostgresTransactionScopeTests`. Always false on the other engines.
    public func mayRollBackInsteadOfCommitting(_ statement: String) -> Bool {
        guard grammar == .postgres else { return false }
        let words = leadingTokens(of: statement, limit: 2)
        return switch words.first {
        case "COMMIT", "END": true
        case "PREPARE": words.last == "TRANSACTION"
        default: false
        }
    }

    /// A statement that fails, a cancelled one included, leaves the open
    /// transaction only able to roll back, to a savepoint or as a whole
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html),
    /// so a statement the user did not ask for must not be sent when it may
    /// fail.
    public var failedStatementBlocksTransaction: Bool { grammar == .postgres }

    /// Whether the server can have ended the open transaction at `statement`
    /// without the statement's own words saying so. For a connection that is
    /// asked for its state with statements (`TransactionStateProbing`), so
    /// each yes costs round trips. False on the engines whose connections
    /// report their state.
    ///
    /// PostgreSQL: only a failed statement that asked to end the transaction.
    /// A COMMIT that a deferred constraint or a serialization failure refuses
    /// ends it, while a COMMIT with a syntax error leaves it open; after any
    /// other error it stays, only able to roll back (checked on servers by
    /// `PostgresTransactionScopeTests`).
    ///
    /// MySQL and MariaDB: any failed statement, since a deadlock rolls the
    /// whole transaction back
    /// (https://dev.mysql.com/doc/refman/8.4/en/innodb-error-handling.html),
    /// and one that may commit implicitly, whether or not it failed. A
    /// COMMIT inside an executable comment counts as unannounced: the words
    /// are read there without any comment.
    public func mayEndTransactionUnannounced(_ statement: String, failed: Bool) -> Bool {
        switch grammar {
        case .none, .sqlite, .transactSQL:
            return false
        case .postgres:
            return failed && asksToEndTransaction(statement)
        case .mysql:
            if failed { return true }
            return mayCommitImplicitly(statement)
                && !isTransactionControl(controlTokens(of: statement, skipping: { _ in true }).tokens)
        }
    }

    private func asksToEndTransaction(_ statement: String) -> Bool {
        let words = leadingTokens(of: statement, limit: 2)
        return switch words.first {
        case "COMMIT", "END", "ROLLBACK", "ABORT": true
        case "PREPARE": words.last == "TRANSACTION"
        default: false
        }
    }

    /// Whether a MySQL SET statement assigns the session's `autocommit`:
    /// turned on, it commits the open transaction, and turned off, it leaves
    /// the session in a transaction of its own after the next COMMIT.
    /// `@autocommit` is a user variable of the same name.
    private func assignsAutocommit(_ tokens: [String]) -> Bool {
        tokens.indices.contains { index in
            guard tokens[index] == "AUTOCOMMIT", index + 1 < tokens.count, ["=", ":"].contains(tokens[index + 1]) else {
                return false
            }
            guard index > 0, tokens[index - 1] == "@" else { return true }
            return index > 1 && tokens[index - 2] == "@"
        }
    }

    /// The first word of `statement` behind comments and opening brackets.
    /// Nil when there is none, and when a comment near it holds code that only
    /// some servers run.
    public func firstWord(of statement: String) -> String? {
        let start = leadingTokens(of: statement, limit: 16, skipping: { _ in false })
        return start.comments.isEmpty ? start.tokens.first { $0 != "(" } : nil
    }

    private func leadingTokens(of statement: String, limit: Int) -> [String] {
        leadingTokens(of: statement, limit: limit, skipping: { _ in false }).tokens
    }

    private func leadingTokens(
        of statement: String, limit: Int, skipping isSkipped: (ExecutableComment) -> Bool
    ) -> LeadingTokens {
        LeadingTokens(
            of: statement, mysql: grammar == .mysql, nestedComments: grammar.nestsComments, limit: limit, skipping: isSkipped
        )
    }

    /// The words that tell transaction control: two, and more only for a SET
    /// of MySQL, which can assign `autocommit` after other variables.
    private func controlTokens(
        of statement: String, skipping isSkipped: (ExecutableComment) -> Bool
    ) -> LeadingTokens {
        let first = leadingTokens(of: statement, limit: 2, skipping: isSkipped)
        guard grammar == .mysql, first.tokens.first == "SET" else { return first }
        return leadingTokens(of: statement, limit: 64, skipping: isSkipped)
    }

    /// Whether `test` holds for the tokens some MySQL or MariaDB server
    /// reads. Skipping one comment can bring another among the first words,
    /// so each reading may add more to try. True when there are too many, or
    /// when it is not certain where a skipped comment ends.
    private func inAnyReading(
        of read: ((ExecutableComment) -> Bool) -> LeadingTokens, _ test: ([String]) -> Bool
    ) -> Bool {
        var comments: Set<ExecutableComment> = []
        var tried: [Set<ExecutableComment>] = []
        var next: Set<ExecutableComment>? = []
        while let skipped = next {
            tried.append(skipped)
            let reading = read(skipped.contains)
            if reading.skipsNestedComment || test(reading.tokens) { return true }
            comments.formUnion(reading.comments)
            let (sets, isComplete) = ExecutableComment.skippedSets(of: comments)
            guard isComplete else { return true }
            next = sets.first { !tried.contains($0) }
        }
        return false
    }
}

/// The first tokens of a statement: words in upper case, single punctuation
/// characters, and an empty token for each quoted literal or name, so nothing
/// inside quotes is read as a word. With `mysql`, `#` starts a comment and
/// the text of an executable comment (`/*!` or `/*M!`) is read as code, as
/// the server runs it (https://dev.mysql.com/doc/refman/8.4/en/comments.html),
/// except for the comments `isSkipped` names.
private struct LeadingTokens {
    let tokens: [String]
    /// The executable comments among the tokens, skipped ones included.
    let comments: Set<ExecutableComment>
    /// Whether a skipped comment holds a `/*`, inside a string too. The
    /// server then ends the comment after the first `*/`, where the tokens
    /// go on (checked on servers by `MySQLTransactionScopeTests`).
    let skipsNestedComment: Bool

    init(
        of statement: String, mysql: Bool, nestedComments: Bool, limit: Int,
        skipping isSkipped: (ExecutableComment) -> Bool
    ) {
        // The UTF-8 view of a native string is contiguous, so this reads the
        // start of a long INSERT without copying it.
        var statement = statement
        (tokens, comments, skipsNestedComment) = statement.withUTF8 {
            Self.scan($0, mysql: mysql, nestedComments: nestedComments, limit: limit, skipping: isSkipped)
        }
    }

    private static func scan(
        _ bytes: UnsafeBufferPointer<UInt8>, mysql: Bool, nestedComments: Bool, limit: Int,
        skipping isSkipped: (ExecutableComment) -> Bool
    ) -> ([String], Set<ExecutableComment>, Bool) {
        var tokens: [String] = []
        var comments: Set<ExecutableComment> = []
        var skipsNestedComment = false
        var index = 0
        func at(_ position: Int) -> UInt8? { position < bytes.count ? bytes[position] : nil }

        while index < bytes.count, tokens.count < limit {
            let byte = bytes[index]
            if byte <= 0x20 {
                index += 1
            } else if (byte == UInt8(ascii: "-") && at(index + 1) == UInt8(ascii: "-")) || (mysql && byte == UInt8(ascii: "#")) {
                while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
            } else if byte == UInt8(ascii: "/"), at(index + 1) == UInt8(ascii: "*") {
                if mysql, let (comment, code) = executableComment(bytes, at: index) {
                    comments.insert(comment)
                    if isSkipped(comment) {
                        let end = endOfComment(bytes, from: index, nested: false)
                        skipsNestedComment = skipsNestedComment || opensComment(bytes[(index + 2)..<end])
                        index = end
                    } else {
                        index = code
                    }
                } else {
                    index = endOfComment(bytes, from: index, nested: nestedComments)
                }
            } else if mysql, byte == UInt8(ascii: "*"), at(index + 1) == UInt8(ascii: "/") {
                index += 2
            } else if isWordByte(byte) {
                let start = index
                while index < bytes.count, isWordByte(bytes[index]) { index += 1 }
                tokens.append(String(decoding: bytes[start..<index], as: UTF8.self).uppercased())
            } else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "`") {
                index = endOfQuoted(bytes, from: index, backslashEscapes: mysql && byte != UInt8(ascii: "`"))
                tokens.append("")
            } else {
                tokens.append(String(UnicodeScalar(byte)))
                index += 1
            }
        }
        return (tokens, comments, skipsNestedComment)
    }

    private static func opensComment(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        zip(bytes, bytes.dropFirst()).contains { $0 == UInt8(ascii: "/") && $1 == UInt8(ascii: "*") }
    }

    /// The executable comment that opens at `start` and the index after its
    /// version, or nil when the comment there is not executable. A sixth
    /// digit counts, as on MariaDB; MySQL counts it only before whitespace.
    private static func executableComment(
        _ bytes: UnsafeBufferPointer<UInt8>, at start: Int
    ) -> (ExecutableComment, Int)? {
        var index = start + 2
        let isMariaDBOnly = index < bytes.count && bytes[index] == UInt8(ascii: "M")
        if isMariaDBOnly { index += 1 }
        guard index < bytes.count, bytes[index] == UInt8(ascii: "!") else { return nil }
        let digits = bytes[(index + 1)...].prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        let version: Int? = digits.count < 5 ? nil : digits.prefix(6).reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        return (ExecutableComment(isMariaDBOnly: isMariaDBOnly, version: version), digits.endIndex)
    }

    /// The index after the quote that closes the one at `start`. A doubled
    /// quote reads as the end of one quoted text and the start of another,
    /// which skips the same bytes.
    private static func endOfQuoted(
        _ bytes: UnsafeBufferPointer<UInt8>, from start: Int, backslashEscapes: Bool
    ) -> Int {
        var index = start + 1
        while index < bytes.count {
            if bytes[index] == bytes[start] { return index + 1 }
            index += backslashEscapes && bytes[index] == UInt8(ascii: "\\") ? 2 : 1
        }
        return bytes.count
    }

    private static func endOfComment(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, nested: Bool) -> Int {
        var depth = 1
        var index = start + 2
        while index + 1 < bytes.count {
            if bytes[index] == UInt8(ascii: "*"), bytes[index + 1] == UInt8(ascii: "/") {
                depth -= 1
                index += 2
                if depth == 0 { return index }
            } else if nested, bytes[index] == UInt8(ascii: "/"), bytes[index + 1] == UInt8(ascii: "*") {
                depth += 1
                index += 2
            } else {
                index += 1
            }
        }
        return bytes.count
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), 0x80...0xFF:
            true
        default:
            false
        }
    }
}
