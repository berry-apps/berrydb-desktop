import BerryDriverKit

/// Finds where a statement starts inside a `;`-delimited statement with no
/// `;` before it.
///
/// A word that opens a statement marks a boundary when it stands outside
/// parentheses, literals, comments and bracketed names, unless it
/// continues the statement already open: `UPDATE t SET`, `INSERT INTO t
/// SELECT`, `GRANT INSERT, UPDATE ON t`, `ALTER TABLE t DROP COLUMN c`,
/// `ON DELETE CASCADE`. Each continuation is narrowed by the open
/// statement's first keyword, the word's position and the word after it,
/// because reading too much as a continuation hides a second statement:
/// after `SET NOCOUNT ON`, the `DELETE` on the next line is a statement of
/// its own, not part of an `ON DELETE` clause. A boundary marked where
/// there is none at worst splits one statement in two, and each part opens
/// with the word that made the mark.
struct StatementBoundaryScanner {
    private let tokens: [SQLToken]
    private let driver: DriverID?
    /// Indices into `tokens` of every token but the opener of an executable
    /// comment, whose text reads as code around it.
    private let significant: [Int]
    /// The uppercased text of each significant word token.
    private let words: [String?]
    /// Whether each significant token sits between a `[` and `]` read as
    /// punctuation, where words are a name, never a keyword.
    private let bracketed: [Bool]
    /// For each significant position, the nearest `[` read as punctuation
    /// at or before it, and the nearest `]` at or after it. Looking a
    /// bracketed name's other end up here keeps every lookup constant; a
    /// scan to it from every `DROP` after a stray `]` made the whole pass
    /// quadratic in the number of tokens.
    private let openingBracketAtOrBefore: [Int?]
    private let closingBracketAtOrAfter: [Int?]
    private let starters: Set<String>
    /// Token lookups made by `boundaries()`. Statements are classified on
    /// the main actor before any query timeout applies, so tests hold this
    /// linear in the number of tokens, as `SQLLexer.scalarReads` holds the
    /// lexer linear in the length of the text.
    private let lookups = LookupCounter()

    private final class LookupCounter {
        var count = 0
    }

    var tokenLookups: Int { lookups.count }

    init(tokens: [SQLToken], source: String, driver: DriverID?) {
        self.tokens = tokens
        self.driver = driver
        var significant: [Int] = []
        var words: [String?] = []
        var bracketed: [Bool] = []
        var bracketDepth = 0
        for (index, token) in tokens.enumerated() {
            if case .executableComment = token.kind { continue }
            significant.append(index)
            switch token.kind {
            case .word: words.append(token.text(in: source).uppercased())
            default: words.append(nil)
            }
            if token.kind == .punctuation("]") { bracketDepth = max(0, bracketDepth - 1) }
            bracketed.append(bracketDepth > 0)
            if token.kind == .punctuation("[") { bracketDepth += 1 }
        }
        self.significant = significant
        self.words = words
        self.bracketed = bracketed
        var opening = [Int?](repeating: nil, count: significant.count)
        var closing = [Int?](repeating: nil, count: significant.count)
        var lastOpening: Int?
        for position in significant.indices {
            if tokens[significant[position]].kind == .punctuation("[") { lastOpening = position }
            opening[position] = lastOpening
        }
        var nextClosing: Int?
        for position in significant.indices.reversed() {
            if tokens[significant[position]].kind == .punctuation("]") { nextClosing = position }
            closing[position] = nextClosing
        }
        openingBracketAtOrBefore = opening
        closingBracketAtOrAfter = closing
        starters = Self.starters(for: driver)
    }

    // MARK: Word sets

    /// SQL Server statement keywords that can follow another statement
    /// with no separator: writes, procedure calls, server control, session
    /// and transaction control, reads, control of flow, cursors and
    /// messages. All are reserved
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
    static let transactSQLStatementStarters: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "ALTER", "DROP", "TRUNCATE", "GRANT", "REVOKE", "DENY",
        "EXEC", "EXECUTE", "BULK", "BACKUP", "RESTORE", "KILL", "DBCC", "SHUTDOWN", "RECONFIGURE", "CHECKPOINT",
        "WAITFOR", "SET", "USE", "BEGIN", "COMMIT", "ROLLBACK", "SAVE", "SELECT", "WITH",
        "IF", "WHILE", "GOTO", "RETURN", "PRINT", "RAISERROR", "DECLARE", "OPEN", "CLOSE", "FETCH", "READTEXT", "ADD",
        "WRITETEXT", "UPDATETEXT", "DEALLOCATE", "REVERT", "SETUSER",
    ]

    /// Statement keywords that write or call a procedure. On the engines
    /// other than SQL Server, `OPEN`, `CLOSE`, `FETCH`, `SET`, `SELECT` and
    /// the like are often column names or clauses of a read
    /// (`SELECT open, close FROM prices`), so they mark nothing there.
    static let portableWriteStarters: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "CREATE", "ALTER", "DROP", "TRUNCATE", "GRANT", "REVOKE",
        "EXEC", "EXECUTE", "CALL",
    ]

    /// With no engine known, the SQL Server statements that act on the
    /// server also mark a boundary.
    static let unknownEngineStarters: Set<String> = portableWriteStarters.union([
        "DENY", "BULK", "BACKUP", "RESTORE", "KILL", "DBCC", "SHUTDOWN", "RECONFIGURE",
    ])

    private static let anyEngineStarters = transactSQLStatementStarters.union(unknownEngineStarters)

    /// Statement keywords that are also functions elsewhere than SQL
    /// Server, read as a call before `(`: MySQL's `IF`, `INSERT`,
    /// `REPLACE` and `TRUNCATE`
    /// (https://dev.mysql.com/doc/refman/8.4/en/flow-control-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/string-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/mathematical-functions.html),
    /// and `REPLACE` on PostgreSQL and SQLite too. T-SQL has no `IF`
    /// function; its conditional function is `IIF`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/logical-functions-iif-transact-sql).
    /// Any other starter before `(` still marks a boundary: SQL Server
    /// runs `EXEC('...')` as dynamic SQL.
    private static let functionNamedLikeStarter: Set<String> = ["IF", "INSERT", "REPLACE", "TRUNCATE"]

    /// The statement a `WITH` list leads into.
    private static let withMainStatementWords: Set<String> = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "VALUES", "TABLE",
    ]

    /// Options between `EXPLAIN` and the statement it explains, in
    /// PostgreSQL, MySQL and SQLite
    /// (https://www.postgresql.org/docs/current/sql-explain.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/explain.html,
    /// https://www.sqlite.org/lang_explain.html).
    private static let explainOptions: Set<String> = [
        "ANALYZE", "ANALYSE", "VERBOSE", "QUERY", "PLAN", "EXTENDED", "PARTITIONS", "FORMAT",
    ]

    /// The further words of MySQL's `INTO @variable` and `FOR SCHEMA name`,
    /// and of MariaDB's `EXTENDED ALL` (https://mariadb.com/kb/en/explain/).
    private static let mySQLExplainOptions: Set<String> = ["INTO", "FOR", "SCHEMA", "DATABASE", "ALL"]

    /// Statements an `EXPLAIN` can wrap.
    private static let explainableWords: Set<String> = withMainStatementWords.union([
        "REPLACE", "WITH", "EXECUTE", "DECLARE", "CREATE",
    ])

    private static func starters(for driver: DriverID?) -> Set<String> {
        switch driver {
        case .sqlserver: transactSQLStatementStarters
        case nil: unknownEngineStarters
        default: portableWriteStarters
        }
    }

    /// Referential actions after `ON DELETE` or `ON UPDATE`
    /// (https://www.postgresql.org/docs/current/sql-createtable.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-table-constraint-transact-sql).
    private static let referentialActions: Set<String> = ["CASCADE", "SET", "NO", "RESTRICT"]

    /// The automatic update of a MySQL `TIMESTAMP` or `DATETIME` column and
    /// its synonyms (https://dev.mysql.com/doc/refman/8.4/en/timestamp-initialization.html).
    private static let currentTimestampSynonyms: Set<String> = [
        "CURRENT_TIMESTAMP", "NOW", "LOCALTIMESTAMP", "LOCALTIME",
    ]

    /// Kinds of object whose definition holds a body that does not run when
    /// it is created, which T-SQL requires to stand alone in its batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-procedure-transact-sql).
    private static let routineKinds: Set<String> = ["PROCEDURE", "PROC", "FUNCTION", "TRIGGER", "VIEW"]

    /// Words that may sit between `CREATE` or `ALTER` and the kind of a
    /// routine: PostgreSQL `TEMP`, `RECURSIVE` and `CONSTRAINT`
    /// (https://www.postgresql.org/docs/current/sql-createview.html,
    /// https://www.postgresql.org/docs/current/sql-createtrigger.html),
    /// SQLite `TEMP` (https://www.sqlite.org/lang_createtrigger.html), and
    /// the MySQL `ALGORITHM`, `DEFINER` and `SQL SECURITY` clauses
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-view.html).
    private static let routineModifiers: Set<String> = ["TEMP", "TEMPORARY", "RECURSIVE", "CONSTRAINT"]

    /// What follows `DROP` at an action of `ALTER TABLE` when it drops part
    /// of the table. `INDEX` is listed because MySQL and memory-optimized
    /// SQL Server tables both take `ALTER TABLE … DROP INDEX`
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql,
    /// https://dev.mysql.com/doc/refman/8.4/en/alter-table.html).
    private static let tableDropTargets: Set<String> = ["COLUMN", "CONSTRAINT", "INDEX", "PERIOD"]
    private static let mySQLTableDropTargets: Set<String> = ["KEY", "PRIMARY", "FOREIGN", "CHECK", "PARTITION"]

    /// Column properties that `DROP` removes after `ALTER [COLUMN] <name>`:
    /// SQL Server's (page above) and the PostgreSQL and MySQL defaults,
    /// `NOT NULL`, identity and generation expression.
    private static let columnProperties: Set<String> = [
        "ROWGUIDCOL", "PERSISTED", "NOT", "SPARSE", "HIDDEN", "MASKED", "DEFAULT", "IDENTITY", "EXPRESSION",
    ]

    /// What follows `ADD` or `DROP` in an `ALTER` of an object other than a
    /// table when it changes that object: role members, database files and
    /// log files, credentials, signatures, and audit specifications in
    /// parentheses. Anything else after `ADD` or `DROP` opens a statement.
    private static let alterObjectParts: Set<String> = [
        "MEMBER", "FILE", "FILEGROUP", "LOG", "CREDENTIAL", "SIGNATURE", "COUNTER",
    ]

    /// Words that name what a `DROP` or `ALTER` statement acts on, in any
    /// supported engine. After `ALTER TABLE t DROP`, one of these opens a
    /// statement rather than naming a column, so a column spelled like one
    /// splits the statement, which only adds a statement that opens with
    /// `DROP`.
    private static let objectKindWords: Set<String> = [
        "TABLE", "VIEW", "DATABASE", "SCHEMA", "PROCEDURE", "PROC", "FUNCTION", "TRIGGER", "SEQUENCE",
        "SYNONYM", "TYPE", "USER", "LOGIN", "ROLE", "DEFAULT", "RULE", "STATISTICS", "ASSEMBLY", "AGGREGATE",
        "APPLICATION", "ASYMMETRIC", "SYMMETRIC", "AVAILABILITY", "BROKER", "CERTIFICATE", "CONTRACT",
        "CREDENTIAL", "CRYPTOGRAPHIC", "ENDPOINT", "EVENT", "EXTERNAL", "FULLTEXT", "MASTER", "MESSAGE",
        "PARTITION", "QUEUE", "REMOTE", "RESOURCE", "ROUTE", "SEARCH", "SECURITY", "SELECTIVE", "SENSITIVITY",
        "SERVER", "SERVICE", "SIGNATURE", "SPATIAL", "WORKLOAD", "XML", "JSON", "LEDGER", "INDEX", "UNIQUE",
        "CLUSTERED", "NONCLUSTERED", "COLUMNSTORE", "MATERIALIZED", "EXTENSION", "DOMAIN", "OWNED", "POLICY",
        "PUBLICATION", "SUBSCRIPTION", "TABLESPACE", "TEXT", "TRANSFORM", "OPERATOR", "LANGUAGE", "PROCEDURAL",
        "CAST", "CONVERSION", "COLLATION", "ACCESS", "FOREIGN", "GROUP", "LOGFILE", "UNDO", "ROUTINE",
        "TEMPORARY", "TEMP", "PREPARE", "IF", "COLUMN", "CONSTRAINT", "PERIOD", "KEY", "PRIMARY", "CHECK",
    ]

    /// Object kinds after which `IF EXISTS` belongs to a `DROP` or `ALTER`
    /// (`DROP TABLE IF EXISTS t`, `ALTER TABLE t DROP COLUMN IF EXISTS c`).
    private static let ifExistsObjectKinds: Set<String> = objectKindWords.subtracting(["IF"])

    // MARK: Scan

    /// The statement whose continuations are being read: the one that
    /// opened at the start or at the last boundary.
    private struct OpenStatement {
        var lead: String?
        var routineBody = false
        var updateSetSeen = false
        var updateStatistics = false
        var insertSourceSeen = false
        var withMainStatementPending = false
        var explainTargetPending = false
        /// MariaDB's `SET STATEMENT … FOR`, which runs the statement behind
        /// FOR (https://mariadb.com/kb/en/set-statement/).
        var isSetStatement = false
        var grantObjectReached = false
        var alter = AlterKind.none
        /// The position right after the table name of `ALTER TABLE`.
        var tableActionPosition = -1
    }

    private enum AlterKind {
        case none, table, defaultPrivileges, other
    }

    private enum Decision {
        case continuation
        /// Continues the open statement and becomes its lead keyword: the
        /// statement after a `WITH` list or an `EXPLAIN`.
        case leadsOpenStatement
        case boundary
    }

    func boundaries() -> [Int] {
        guard !significant.isEmpty else { return [] }
        var open = openStatement(at: 0)
        var marks: [Int] = []
        for position in 1..<significant.count {
            guard !open.routineBody, depth(position) == 0, !bracketed[position] else { continue }
            guard let word = words[position], !followsQualifier(position) else { continue }
            if open.withMainStatementPending, Self.withMainStatementWords.contains(word),
               !namesCommonTableExpression(at: position) {
                open = openStatement(at: position)
                continue
            }
            if open.isSetStatement, self.word(position - 1) == "FOR" {
                open = openStatement(at: position)
                continue
            }
            if open.explainTargetPending {
                if isExplainOption(word, at: position) { continue }
                open.explainTargetPending = false
                if Self.explainableWords.contains(word) {
                    open = openStatement(at: position)
                    continue
                }
            }
            noteClauseWord(word, in: &open)
            guard starters.contains(word) else { continue }
            if word == "WITH", !opensCommonTableExpression(at: position) { continue }
            if driver != .sqlserver, Self.functionNamedLikeStarter.contains(word),
               punctuation(position + 1) == "(" {
                continue
            }
            switch decide(word, at: position, in: &open) {
            case .continuation:
                continue
            case .leadsOpenStatement:
                open = openStatement(at: position)
            case .boundary:
                marks.append(significant[position])
                open = openStatement(at: position)
            }
        }
        return marks
    }

    private func isExplainOption(_ word: String, at position: Int) -> Bool {
        if Self.explainOptions.contains(word) || punctuation(position - 1) == "=" { return true }
        guard driver == .mysql else { return false }
        if Self.mySQLExplainOptions.contains(word) || word.hasPrefix("@") { return true }
        let previous = self.word(position - 1)
        return previous == "SCHEMA" || previous == "DATABASE"
    }

    /// Words that change what may continue the open statement without
    /// being statement keywords themselves.
    private func noteClauseWord(_ word: String, in open: inout OpenStatement) {
        switch open.lead {
        case "GRANT", "REVOKE", "DENY":
            if word == "ON" || word == "TO" || word == "FROM" { open.grantObjectReached = true }
        case "INSERT":
            if word == "VALUES" || word == "DEFAULT" { open.insertSourceSeen = true }
        default:
            break
        }
    }

    private func decide(_ word: String, at position: Int, in open: inout OpenStatement) -> Decision {
        let previous = self.word(position - 1)
        let beforePrevious = self.word(position - 2)
        let next = self.word(position + 1)
        let leadsDefinition = open.lead == "CREATE" || open.lead == "ALTER"

        if previous == "ON" {
            return onClauseContinues(word, at: position, leadsDefinition: leadsDefinition) ? .continuation : .boundary
        }
        // A word right after a `WITH` that does not open a common table
        // expression belongs to its clause: `WITH ROLLBACK IMMEDIATE`,
        // `WITH GRANT OPTION`, `WITH CHECK`.
        if previous == "WITH" { return .continuation }
        if word == "FETCH", previous == "ROW" || previous == "ROWS" { return .continuation }
        if word == "SELECT" || word == "WITH",
           ["UNION", "EXCEPT", "INTERSECT", "ALL"].contains(previous ?? "") {
            return .continuation
        }
        // `ON DELETE SET NULL` and `ON UPDATE SET DEFAULT`.
        if word == "SET", leadsDefinition, previous == "DELETE" || previous == "UPDATE",
           beforePrevious == "ON", next == "NULL" || next == "DEFAULT" {
            return .continuation
        }
        // `CREATE TEMP TABLE … ON COMMIT DROP` and `ON COMMIT DELETE ROWS`
        // (https://www.postgresql.org/docs/current/sql-createtable.html).
        if driver == .postgres || driver == nil, word == "DROP" || word == "DELETE",
           previous == "COMMIT", beforePrevious == "ON", open.lead == "CREATE" {
            return .continuation
        }
        if word == "REPLACE" || word == "ALTER", previous == "OR", beforePrevious == "CREATE" {
            return .continuation
        }
        if driver == .sqlserver {
            // `DECLARE c CURSOR FOR SELECT … FOR UPDATE`
            // (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/declare-cursor-transact-sql).
            if word == "UPDATE", previous == "FOR" { return .continuation }
            // `a INNER MERGE JOIN b`
            // (https://learn.microsoft.com/en-us/sql/t-sql/queries/hints-transact-sql-join).
            if word == "MERGE", next == "JOIN" { return .continuation }
        } else if let decision = otherEngineContinuation(word, at: position, in: open) {
            return decision
        }
        return leadContinuation(word, at: position, in: &open)
    }

    /// `ON` continues a statement only with a referential action in a
    /// definition, MySQL's `ON UPDATE CURRENT_TIMESTAMP`, or PostgreSQL's
    /// `ON COMMIT`. Every other statement keyword after `ON` opens a
    /// statement: SQL Server runs `SET NOCOUNT ON` followed by `DELETE FROM
    /// t` as two statements.
    private func onClauseContinues(_ word: String, at position: Int, leadsDefinition: Bool) -> Bool {
        guard leadsDefinition, word == "DELETE" || word == "UPDATE" else { return false }
        let next = self.word(position + 1)
        if let next, Self.referentialActions.contains(next) {
            switch next {
            case "SET": return ["NULL", "DEFAULT"].contains(self.word(position + 2) ?? "")
            case "NO": return self.word(position + 2) == "ACTION"
            default: return true
            }
        }
        if driver == .mysql || driver == nil, word == "UPDATE", let next {
            return Self.currentTimestampSynonyms.contains(next)
        }
        return false
    }

    /// Continuations of PostgreSQL, MySQL and SQLite statements. None of
    /// them applies to SQL Server, where `SHOW`, `DO` and `KEY` are not
    /// reserved and can alias a column, so `SELECT x show` followed by
    /// `DROP TABLE t` is two statements.
    private func otherEngineContinuation(_ word: String, at position: Int,
                                         in open: OpenStatement) -> Decision? {
        let previous = self.word(position - 1)
        let beforePrevious = self.word(position - 2)
        // `FOR UPDATE` and `CREATE POLICY … FOR DELETE`
        // (https://www.postgresql.org/docs/current/sql-createpolicy.html).
        if ["UPDATE", "DELETE", "INSERT"].contains(word), previous == "FOR" { return .continuation }
        if word == "UPDATE", previous == "KEY" {
            // https://www.postgresql.org/docs/current/sql-select.html#SQL-FOR-UPDATE-SHARE,
            // https://dev.mysql.com/doc/refman/8.4/en/insert-on-duplicate.html
            if beforePrevious == "NO", self.word(position - 3) == "FOR" { return .continuation }
            if beforePrevious == "DUPLICATE" { return .continuation }
        }
        // https://www.postgresql.org/docs/current/sql-insert.html#SQL-ON-CONFLICT
        if word == "UPDATE", previous == "DO" { return .continuation }
        // https://www.sqlite.org/lang_insert.html, https://www.sqlite.org/lang_update.html
        if word == "REPLACE", previous == "OR", beforePrevious == "INSERT" || beforePrevious == "UPDATE" {
            return .continuation
        }
        if ["CREATE", "DROP", "ALTER"].contains(word), previous == "SHOW" { return .continuation }
        // https://www.postgresql.org/docs/current/sql-alterdefaultprivileges.html
        if word == "GRANT" || word == "REVOKE", open.alter == .defaultPrivileges { return .leadsOpenStatement }
        return nil
    }

    private func leadContinuation(_ word: String, at position: Int, in open: inout OpenStatement) -> Decision {
        let previous = self.word(position - 1)
        let beforePrevious = self.word(position - 2)
        let next = self.word(position + 1)
        switch open.lead {
        case "DROP", "ALTER":
            if word == "IF", next == "EXISTS", punctuation(position + 2) != "(",
               let previous, Self.ifExistsObjectKinds.contains(previous) {
                return .continuation
            }
            if open.alter == .table { return alterTableContinuation(word, at: position, in: open) }
            if open.alter == .other {
                if word == "SET" { return .continuation }
                if word == "ADD" || word == "DROP",
                   punctuation(position + 1) == "(" || Self.alterObjectParts.contains(next ?? "") {
                    return .continuation
                }
            }
        case "UPDATE":
            if word == "SET", !open.updateSetSeen, !open.updateStatistics {
                open.updateSetSeen = true
                return .continuation
            }
        case "INSERT":
            if !open.insertSourceSeen, ["SELECT", "EXEC", "EXECUTE", "WITH"].contains(word) {
                open.insertSourceSeen = true
                return word == "WITH" ? .leadsOpenStatement : .continuation
            }
        case "MERGE":
            if ["INSERT", "UPDATE", "DELETE"].contains(word), previous == "THEN" { return .continuation }
            if word == "SET", previous == "UPDATE", beforePrevious == "THEN" { return .continuation }
        case "BULK":
            if word == "INSERT", previous == "BULK" { return .continuation }
        case "GRANT", "REVOKE", "DENY":
            if !open.grantObjectReached { return .continuation }
        case "DECLARE":
            if word == "SELECT", previous == "FOR" { return .continuation }
        default:
            break
        }
        return .boundary
    }

    /// `ADD` and `SET` continue `ALTER TABLE` anywhere. `DROP` and `ALTER`
    /// continue it only at an action, right after the table name or a
    /// top-level comma, and only before a word that names part of the
    /// table; T-SQL joins actions with commas, never with whitespace alone,
    /// so `ALTER TABLE t ADD c int` followed by `DROP TABLE u` is two
    /// statements.
    private func alterTableContinuation(_ word: String, at position: Int, in open: OpenStatement) -> Decision {
        let next = self.word(position + 1)
        switch word {
        case "ADD", "SET":
            return .continuation
        case "DROP":
            if isAction(position, in: open) {
                if let next, Self.tableDropTargets.contains(next) { return .continuation }
                if driver == .mysql, let next, Self.mySQLTableDropTargets.contains(next) { return .continuation }
                if next == "IF", self.word(position + 2) == "EXISTS" { return .continuation }
                if namesObject(at: position + 1) { return .continuation }
            }
            if followsAlterColumnName(position), let next, Self.columnProperties.contains(next) {
                return .continuation
            }
        case "ALTER":
            if isAction(position, in: open) {
                if next == "COLUMN" { return .continuation }
                // Only SQL Server requires the word COLUMN.
                if driver != .sqlserver, namesObject(at: position + 1) { return .continuation }
            }
        default:
            break
        }
        return .boundary
    }

    // MARK: Opening a statement

    /// The statement whose lead keyword is at `position`, with the
    /// continuations that keyword allows.
    private func openStatement(at position: Int) -> OpenStatement {
        var open = OpenStatement(lead: word(position))
        switch open.lead {
        case "WITH":
            open.withMainStatementPending = true
        case "EXPLAIN":
            open.explainTargetPending = driver != .sqlserver
        case "DESCRIBE", "DESC":
            // MySQL's synonyms of EXPLAIN
            // (https://dev.mysql.com/doc/refman/8.4/en/explain.html).
            open.explainTargetPending = driver == .mysql
        case "SET":
            open.isSetStatement = (driver == .mysql || driver == nil) && word(position + 1) == "STATEMENT"
        case "UPDATE":
            open.updateStatistics = word(position + 1) == "STATISTICS"
        case "CREATE":
            open.routineBody = opensRoutine(at: position)
        case "ALTER":
            open.routineBody = opensRoutine(at: position)
            var kind = position + 1
            if word(kind) == "IGNORE" || word(kind) == "ONLINE" { kind += 1 }
            if word(kind) == "TABLE" {
                open.alter = .table
                open.tableActionPosition = actionPosition(afterTableKeyword: kind)
            } else if word(kind) == "DEFAULT", word(kind + 1) == "PRIVILEGES", driver != .sqlserver {
                open.alter = .defaultPrivileges
            } else {
                open.alter = .other
            }
        default:
            break
        }
        return open
    }

    /// True for `CREATE` or `ALTER` of a procedure, function, trigger or
    /// view, PostgreSQL's `CREATE RULE`, or MySQL's `CREATE EVENT`.
    private func opensRoutine(at position: Int) -> Bool {
        let creates = word(position) == "CREATE"
        var cursor = position + 1
        if creates, word(cursor) == "OR", word(cursor + 1) == "ALTER" || word(cursor + 1) == "REPLACE" {
            cursor += 2
        }
        var steps = 0
        while steps < 8, let current = word(cursor) {
            steps += 1
            if Self.routineModifiers.contains(current) {
                cursor += 1
            } else if current == "ALGORITHM", punctuation(cursor + 1) == "=" {
                cursor += 3
            } else if current == "SQL", word(cursor + 1) == "SECURITY" {
                cursor += 3
            } else if current == "DEFINER", punctuation(cursor + 1) == "=" {
                cursor = afterAccountName(cursor + 2)
            } else {
                break
            }
        }
        guard let kind = word(cursor) else { return false }
        if Self.routineKinds.contains(kind) { return true }
        guard creates else { return false }
        // https://www.postgresql.org/docs/current/sql-createrule.html,
        // https://dev.mysql.com/doc/refman/8.4/en/create-event.html
        return kind == "RULE" || (kind == "EVENT" && driver != .sqlserver)
    }

    /// The position after a MySQL account name: `user`, `'user'@'host'`,
    /// `` `user`@`host` ``, or `CURRENT_USER[()]`
    /// (https://dev.mysql.com/doc/refman/8.4/en/account-names.html).
    private func afterAccountName(_ position: Int) -> Int {
        var cursor = position + 1
        if word(position) == "CURRENT_USER", punctuation(cursor) == "(", punctuation(cursor + 1) == ")" {
            return cursor + 2
        }
        if punctuation(cursor) == "@" {
            cursor += 2
        } else if let host = word(cursor), host.hasPrefix("@") {
            cursor += 1
        }
        return cursor
    }

    /// The position right after `ALTER TABLE [IF EXISTS] [ONLY] name [*]`.
    private func actionPosition(afterTableKeyword table: Int) -> Int {
        var cursor = table + 1
        if word(cursor) == "IF", word(cursor + 1) == "EXISTS" { cursor += 2 }
        if word(cursor) == "ONLY" { cursor += 1 }
        cursor = afterName(cursor)
        if punctuation(cursor) == "*" { cursor += 1 }
        return cursor
    }

    // MARK: Token helpers

    /// Every lookup of a token goes through `token(_:)` or `word(_:)`,
    /// which count it, so a helper that rescans tokens raises
    /// `tokenLookups` however it is written.
    private func token(_ position: Int) -> SQLToken? {
        lookups.count += 1
        return significant.indices.contains(position) ? tokens[significant[position]] : nil
    }

    private func word(_ position: Int) -> String? {
        lookups.count += 1
        return words.indices.contains(position) ? words[position] : nil
    }

    private func depth(_ position: Int) -> Int? {
        token(position)?.depth
    }

    private func punctuation(_ position: Int) -> Unicode.Scalar? {
        guard case .punctuation(let scalar)? = token(position)?.kind else { return nil }
        return scalar
    }

    private func isQuotedIdentifier(_ position: Int) -> Bool {
        token(position)?.kind == .quotedIdentifier
    }

    /// The position after one part of a name: a word, a quoted name, or a
    /// bracketed name read as punctuation.
    private func afterNamePart(_ position: Int) -> Int? {
        if word(position) != nil || isQuotedIdentifier(position) { return position + 1 }
        guard punctuation(position) == "[", position + 1 < significant.count,
              let close = closingBracketAtOrAfter[position + 1]
        else { return nil }
        return close + 1
    }

    /// The position after a possibly qualified name starting at `position`.
    private func afterName(_ position: Int) -> Int {
        guard var cursor = afterNamePart(position) else { return position }
        while punctuation(cursor) == ".", let next = afterNamePart(cursor + 1) { cursor = next }
        return cursor
    }

    /// The start of the name part that ends at `position`, or nil for a
    /// `]` with no `[` before it.
    private func namePartStart(endingAt position: Int) -> Int? {
        guard punctuation(position) == "]" else { return position }
        return position > 0 ? openingBracketAtOrBefore[position - 1] : nil
    }

    /// A word right after `name.` is part of a qualified name, never a
    /// keyword that opens a statement.
    private func followsQualifier(_ position: Int) -> Bool {
        guard punctuation(position - 1) == "." else { return false }
        return word(position - 2) != nil || isQuotedIdentifier(position - 2) || punctuation(position - 2) == "]"
    }

    /// True when `position` names a column or constraint rather than a
    /// kind of object or a statement keyword.
    private func namesObject(at position: Int) -> Bool {
        if isQuotedIdentifier(position) || punctuation(position) == "[" { return true }
        guard let next = word(position) else { return false }
        return !Self.objectKindWords.contains(next) && !Self.anyEngineStarters.contains(next)
    }

    /// Right after the table name of the open `ALTER TABLE`, or right after
    /// a top-level comma that follows it.
    private func isAction(_ position: Int, in open: OpenStatement) -> Bool {
        if position == open.tableActionPosition { return true }
        return position > open.tableActionPosition && punctuation(position - 1) == ","
    }

    /// True when `DROP` at `position` follows `ALTER [COLUMN] <name>`.
    private func followsAlterColumnName(_ position: Int) -> Bool {
        let nameEnd = position - 1
        guard nameEnd > 0, word(nameEnd) != nil || isQuotedIdentifier(nameEnd) || punctuation(nameEnd) == "]"
        else { return false }
        guard let nameStart = namePartStart(endingAt: nameEnd) else { return false }
        if word(nameStart - 1) == "COLUMN", word(nameStart - 2) == "ALTER" { return true }
        return word(nameStart - 1) == "ALTER" && driver != .sqlserver
    }

    /// True at the name of a common table expression: right after `WITH`,
    /// `RECURSIVE`, or the comma between two of them.
    private func namesCommonTableExpression(at position: Int) -> Bool {
        let previous = word(position - 1)
        return previous == "WITH" || previous == "RECURSIVE" || punctuation(position - 1) == ","
    }

    /// `WITH [RECURSIVE] name [(columns)] AS [[NOT] MATERIALIZED] (` opens
    /// a common table expression
    /// (https://www.postgresql.org/docs/current/sql-select.html#SQL-WITH);
    /// any other `WITH` is a clause, such as the table hint `WITH (NOLOCK)`.
    private func opensCommonTableExpression(at position: Int) -> Bool {
        var cursor = position + 1
        if word(cursor) == "RECURSIVE" { cursor += 1 }
        guard let afterNamePosition = afterNamePart(cursor) else { return false }
        cursor = afterNamePosition
        if punctuation(cursor) == "(" {
            let listDepth = depth(cursor)
            cursor += 1
            while cursor < significant.count, !(punctuation(cursor) == ")" && depth(cursor) == listDepth) {
                guard word(cursor) != nil || isQuotedIdentifier(cursor) || punctuation(cursor) == ","
                else { return false }
                cursor += 1
            }
            cursor += 1
        }
        guard word(cursor) == "AS" else { return false }
        cursor += 1
        if word(cursor) == "NOT" { cursor += 1 }
        if word(cursor) == "MATERIALIZED" { cursor += 1 }
        return punctuation(cursor) == "("
    }
}
