import BerryDriverKit
import Foundation

/// What a text says it does to the definitions of tables and views, read from
/// its words alone. It is used to find the statement behind a recorded
/// change, and also to say that there is none. So only words known to leave
/// every recorded definition alone are passed over, and all others are given
/// as `Action.unread`. A statement in the body of a routine has not run when
/// the text ran, and one after an IF may not have, so neither counts.
public enum SchemaStatement {
    /// A name as the server compares it: PostgreSQL folds an unquoted one to
    /// lower case
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS).
    public struct Name: Hashable, Sendable {
        public var catalog: String?
        /// The database on MySQL and MariaDB.
        public var schema: String?
        public var name: String
    }

    public enum Target: Hashable, Sendable {
        case object(Name)
        /// Every object in it.
        case schema(String)
        /// The text names an index, in the schema if it is written, and not
        /// its table, or it takes along what depends on what it drops.
        case unnamed(schema: String?)
        /// Any object there is, for `Action.unread`.
        case anything
    }

    public enum Step: Hashable, Sendable {
        case added, dropped, altered
    }

    /// What of a column an ALTER can set. The rules are all the rest, such as
    /// its collation.
    public enum Trait: Hashable, Sendable {
        case type, nullable, defaultValue, rules
    }

    /// What an ALTER of one column writes, nil where it writes nothing.
    public struct ColumnChange: Hashable, Sendable {
        public var type: String?
        public var isNullable: Bool?
        /// Empty when the column has none afterwards.
        public var defaultValue: String?
        /// What it can change without writing the new value here.
        public var open: Set<Trait> = []
    }

    public enum Action: Hashable, Sendable {
        case created, dropped
        /// A table or view of the session alone, which is not recorded. A name
        /// without a schema means it from then on.
        case temporaryCreated
        /// The object has another name from then on, which names it wherever
        /// others refer to it.
        case renamed(to: Name)
        /// The text gives a view that may exist a new query.
        case redefined
        case columnAdded(String), columnDropped(String)
        case columnRenamed(String, to: String)
        case columnAltered(String, ColumnChange)
        /// Nil where the server chooses the name.
        case index(Step, String?)
        case foreignKeyAdded(columns: [String])
        case foreignKeyDropped
        /// The keys of the table and those that refer to it are checked from
        /// then on, or no longer. It can be only one of them.
        case foreignKeysChecked(Bool)
        /// No columns where the text names an index in their place.
        case primaryKeyAdded(columns: [String])
        case primaryKeyDropped
        /// Nil where the server chooses the name, or the text only says the
        /// kind. A dropped one can be of any kind.
        case constraint(Step, String?)
        case droppedWithDependents
        /// It can have changed anything.
        case unread
    }

    public struct Change: Hashable, Sendable {
        public let target: Target
        public let action: Action
        /// False when the statement can succeed without doing it, as with
        /// IF EXISTS.
        public let isCertain: Bool
        /// The text that says how the part of the table is made, for an
        /// action that only has its name.
        public var written: WrittenDefinition?
    }

    public static func changes(in text: String, driver: DriverID) -> [Change] {
        guard [.postgres, .mysql, .sqlserver, .sqlite, .libsql].contains(driver) else { return [] }
        let sql = driver == .sqlserver ? RepeatedRounds.statement(of: text) : text
        let lexed = SQLLexer.lex(sql, driver: driver)
        // A server may skip what is in an executable comment.
        var isCertain = !lexed.hazards.contains(.executableComment)
        var changes: [Change] = []
        for statement in lexed.statements {
            // Elsewhere than on SQL Server only a semicolon ends an ALTER, and
            // a second one in it is a clause: `ALTER TABLE t …, ALTER CHECK c …`.
            let lead = statement.tokens.first { $0.kind == .word }?.text(in: sql).uppercased()
            let isOneAlter = driver != .sqlserver && lead == "ALTER"
            let starts = isOneAlter ? [] : statement.transactSQLBoundaries.sorted()
            let bounds = [0] + starts + [statement.tokens.count]
            for (start, end) in zip(bounds, bounds.dropFirst()) where start < end {
                var reader = Reader(tokens: Array(statement.tokens[start..<end]), text: sql, driver: driver)
                switch reader.read() {
                case .routine:
                    // The rest of the text is its body. One with several
                    // statements closes with END, but takes a whole batch on
                    // SQL Server.
                    let isWhole = driver == .sqlserver || lexed.statements.count == 1 || endsWithEnd(lexed.statements, in: sql)
                    if !isWhole { changes.append(Change(target: .anything, action: .unread, isCertain: false)) }
                    return changes
                case .conditional: isCertain = false
                case .plain: break
                }
                changes += reader.changes.map {
                    Change(target: $0.target, action: $0.action, isCertain: $0.isCertain && isCertain, written: $0.written)
                }
            }
        }
        return changes
    }

    private static func endsWithEnd(_ statements: [SQLStatementTokens], in sql: String) -> Bool {
        let words = (statements.last?.tokens ?? []).filter { $0.kind == .word }.suffix(2)
        return words.contains { $0.text(in: sql).uppercased() == "END" }
    }

    /// What a text that failed can have done all the same. Of several
    /// statements those before the error stay, unless a transaction held them.
    /// A single one is undone whole, except for those that work in steps.
    public static func changes(leftByFailed sql: String, driver: DriverID) -> [Change] {
        let found = changes(in: sql, driver: driver)
        let statements = SQLLexer.lex(sql, driver: driver).statements
        guard statements.count == 1, let only = statements.first else { return found }
        if driver == .sqlserver, !only.transactSQLBoundaries.isEmpty { return found }
        let words = only.tokens.filter { $0.kind == .word }.map { $0.text(in: sql).uppercased() }
        let isConcurrent = driver == .postgres && words.contains("CONCURRENTLY")
        switch words.first {
        // An index that could not be built stays, marked as invalid, and so
        // does the new one of a REINDEX under a name of its own
        // (https://www.postgresql.org/docs/current/sql-reindex.html#SQL-REINDEX-CONCURRENTLY).
        case "CREATE" where isConcurrent, "DROP" where isConcurrent: return found
        case "REINDEX" where isConcurrent: return [Change(target: .anything, action: .unread, isCertain: false)]
        // MySQL 5.7 and MariaDB drop those of a list that exist and fail for
        // the others
        // (https://dev.mysql.com/doc/refman/5.7/en/drop-table.html).
        case "DROP" where driver == .mysql:
            let isDatabase = words.count > 1 && ["DATABASE", "SCHEMA"].contains(words[1])
            return found.count > 1 || isDatabase ? found : []
        case "DROP" where driver == .sqlserver: return found.count > 1 ? found : []
        // SELECT INTO creates the table first. Only the rows are undone when
        // they cannot be written
        // (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-into-clause-transact-sql).
        case "SELECT" where driver == .sqlserver, "WITH" where driver == .sqlserver: return found
        // What a procedure or a block saved before the error is not told.
        case "CALL", "DO", "EXEC", "EXECUTE", "BEGIN": return found.filter { $0.action == .unread }
        default: return []
        }
    }

    /// Whether the text starts like one that changes a table or a view. Only
    /// its start is read.
    public static func leadsWithChange(_ sql: String) -> Bool {
        let start = String(sql.prefix(2000))
        let tokens = SQLLexer.lex(start, driver: nil).statements.first?.tokens ?? []
        guard let first = tokens.first(where: { $0.kind == .word }) else { return false }
        return ["CREATE", "ALTER", "DROP", "RENAME", "EXEC", "EXECUTE"].contains(first.text(in: start).uppercased())
    }

    fileprivate enum Kind {
        case plain, conditional, routine
    }
}

private struct Reader {
    typealias Change = SchemaStatement.Change
    typealias Name = SchemaStatement.Name

    let tokens: [SQLToken]
    let text: String
    let driver: DriverID
    var index = 0
    var changes: [Change] = []

    init(tokens: [SQLToken], text: String, driver: DriverID) {
        self.tokens = tokens.filter {
            if case .executableComment = $0.kind { return false }
            return $0.kind != .punctuation(";") || $0.depth > 0
        }
        self.text = text
        self.driver = driver
    }

    // MARK: Words and names

    private func keyword(_ offset: Int = 0) -> String? {
        guard tokens.indices.contains(index + offset), tokens[index + offset].kind == .word else { return nil }
        return tokens[index + offset].text(in: text).uppercased()
    }

    private func isMark(_ mark: Unicode.Scalar, at offset: Int = 0) -> Bool {
        tokens.indices.contains(index + offset) && tokens[index + offset].kind == .punctuation(mark)
    }

    private mutating func take(_ words: String...) -> Bool {
        guard words.enumerated().allSatisfy({ keyword($0.offset) == $0.element }) else { return false }
        index += words.count
        return true
    }

    /// Whether an IF EXISTS or IF NOT EXISTS stood here.
    private mutating func takeCondition() -> Bool { take("IF", "EXISTS") || take("IF", "NOT", "EXISTS") }

    private mutating func identifier() -> String? {
        guard tokens.indices.contains(index) else { return nil }
        let written = tokens[index].text(in: text)
        switch tokens[index].kind {
        case .word:
            index += 1
            return driver == .postgres ? written.lowercased() : written
        case .quotedIdentifier:
            index += 1
            return SQLStatementClassifier.unquoted(written)
        default: return nil
        }
    }

    private mutating func qualifiedName() -> Name? {
        guard var parts = identifier().map({ [$0] }) else { return nil }
        while isMark(".") {
            index += 1
            guard let part = identifier() else { return nil }
            parts.append(part)
        }
        guard let last = parts.popLast(), parts.count < 3 else { return nil }
        let schema = parts.popLast()
        return Name(catalog: parts.last, schema: schema, name: last)
    }

    /// The names in the parentheses that start here, without what follows a
    /// name, such as a length or DESC.
    private mutating func listedColumns() -> [String] {
        guard isMark("("), let depth = tokens[safe: index]?.depth else { return [] }
        index += 1
        var columns: [String] = []
        var isStart = true
        while let token = tokens[safe: index], token.depth > depth {
            if isStart, let column = identifier() {
                columns.append(column)
                isStart = false
                continue
            }
            isStart = token.depth == depth + 1 && token.kind == .punctuation(",")
            index += 1
        }
        index += 1
        return columns
    }

    /// The rest of the statement, cut at the commas outside parentheses.
    private func parts() -> [[SQLToken]] {
        guard let depth = tokens[safe: index]?.depth else { return [] }
        return tokens[index...].split { $0.depth == depth && $0.kind == .punctuation(",") }.map(Array.init)
    }

    private func subreader(of tokens: [SQLToken]) -> Reader { Reader(tokens: tokens, text: text, driver: driver) }

    private mutating func add(_ target: Name, _ action: SchemaStatement.Action, isCertain: Bool = true) {
        changes.append(Change(target: .object(target), action: action, isCertain: isCertain, written: definition(for: action)))
    }

    /// The words of the clause, or of the statement, for what they define.
    private func definition(for action: SchemaStatement.Action) -> WrittenDefinition? {
        switch action {
        case .redefined, .index(.added, _), .constraint(.added, _), .constraint(.altered, _), .foreignKeyAdded, .primaryKeyAdded: break
        default: return nil
        }
        // A new name leaves the rest as it was.
        guard let first = tokens.first?.text(in: text).uppercased(), !["RENAME", "EXEC", "EXECUTE"].contains(first) else { return nil }
        return WrittenDefinition(tokens, in: text, driver: driver)
    }

    private mutating func addUnread() {
        changes.append(Change(target: .anything, action: .unread, isCertain: false))
    }

    /// Whether a word stands anywhere from here on.
    private func contains(_ words: String...) -> Bool {
        tokens.dropFirst(index).contains { $0.kind == .word && words.contains($0.text(in: text).uppercased()) }
    }

    private var isTransactSQL: Bool { driver == .sqlserver }
    private var isSQLite: Bool { driver == .sqlite || driver == .libsql }

    // MARK: Statements

    /// First words of statements that leave every definition alone, whatever
    /// follows them. A function that a query calls can still change some,
    /// which its text does not tell.
    private static let harmless: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "TRUNCATE", "VALUES", "TABLE", "SHOW", "DESCRIBE", "DESC", "SET", "RESET", "USE",
        "START", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "SAVE", "RELEASE", "XA", "GRANT", "REVOKE", "DENY",
        "ANALYZE", "ANALYSE", "VACUUM", "OPTIMIZE", "CHECKSUM", "CHECKPOINT", "FLUSH", "LOCK", "UNLOCK", "KILL",
        "DECLARE", "OPEN", "FETCH", "MOVE", "CLOSE", "DEALLOCATE", "PREPARE", "DISCARD", "LISTEN", "NOTIFY", "UNLISTEN",
        "COPY", "LOAD", "REPLACE", "HANDLER", "SIGNAL", "REFRESH", "REASSIGN", "SECURITY", "ATTACH", "DETACH",
        "PRINT", "RAISERROR", "THROW", "WAITFOR", "RETURN", "GOTO", "BREAK", "CONTINUE", "GO", "DBCC", "BACKUP", "ENABLE", "DISABLE",
        "REINDEX", "COMMENT", "REVERT",
    ]

    /// Kinds of object whose creation, change or removal leaves the
    /// definitions of tables and views alone. What depends on one is named
    /// in it, so renaming one is not among them, nor is CASCADE.
    private static let otherKinds: Set<String> = [
        "SEQUENCE", "ROLE", "USER", "GROUP", "LOGIN", "POLICY", "STATISTICS", "PUBLICATION", "SUBSCRIPTION", "SERVER", "COLLATION",
        "OPERATOR", "LANGUAGE", "SYNONYM", "TABLESPACE", "AUTHORIZATION", "TYPE", "DOMAIN",
    ]

    private static let routines: Set<String> = ["FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "EVENT", "PACKAGE"]

    mutating func read() -> SchemaStatement.Kind {
        guard let lead = keyword() else {
            // A query can stand in parentheses.
            if !tokens.isEmpty, !isMark("(") { addUnread() }
            return .plain
        }
        index = 1
        switch lead {
        case "CREATE": return create()
        case "ALTER": return alter()
        case "DROP": drop()
        case "RENAME" where keyword() == "USER": break
        case "RENAME":
            guard take("TABLE") || take("TABLES") else {
                addUnread()
                break
            }
            for part in parts() {
                var pair = subreader(of: part)
                if let from = pair.qualifiedName(), pair.take("TO"), let to = pair.qualifiedName() {
                    rename(from, to: to)
                } else {
                    addUnread()
                }
            }
        // On PostgreSQL what was prepared is a query or a write.
        case "EXECUTE" where driver == .postgres: break
        case "EXEC", "EXECUTE": callProcedure()
        case "SELECT", "WITH": selectInto()
        // Such a write can leave the constraints of the table unchecked.
        case "INSERT" where contains("IGNORE_CONSTRAINTS"): addUnread()
        case "EXPLAIN":
            // With ANALYZE it runs a CREATE TABLE AS.
            if contains("CREATE") { addUnread() }
        case "PRAGMA":
            if contains("WRITABLE_SCHEMA") { addUnread() }
        // An expression on MySQL, a block of code on PostgreSQL.
        case "DO" where driver == .mysql: break
        case "IF", "ELSE", "WHILE": return .conditional
        case "BEGIN" where isTransactSQL:
            // A block, which can belong to an IF, unless it opens a transaction.
            return ["TRAN", "TRANSACTION", "DISTRIBUTED"].contains(keyword()) ? .plain : .conditional
        // MariaDB runs such a block outside of a procedure
        // (https://mariadb.com/kb/en/begin-end/).
        case "BEGIN" where driver == .mysql && keyword() == "NOT":
            addUnread()
            return .conditional
        case "BEGIN": break
        case "CLUSTER": cluster()
        // Of an index only its presence is recorded, not of what else can
        // have a comment.
        case "COMMENT" where take("ON", "INDEX"):
            guard let index = qualifiedName() else {
                addUnread()
                break
            }
            alteredIndex(index)
        // It can move the indexes to another place.
        case "REINDEX" where contains("TABLESPACE"): addUnread()
        // It saves what another session can have prepared.
        case "COMMIT" where driver == .postgres && keyword() == "PREPARED": addUnread()
        case let word where Self.harmless.contains(word): break
        default: addUnread()
        }
        return .plain
    }

    /// What can stand between CREATE, ALTER or DROP and the kind of object,
    /// which differs by engine.
    private static let modifiers: Set<String> = [
        "OR", "REPLACE", "ALTER", "TEMP", "TEMPORARY", "GLOBAL", "LOCAL", "UNLOGGED", "FOREIGN", "EXTERNAL", "MATERIALIZED", "RECURSIVE",
        "VIRTUAL", "UNIQUE", "CLUSTERED", "NONCLUSTERED", "COLUMNSTORE", "FULLTEXT", "SPATIAL", "PRIMARY", "XML", "VECTOR", "JSON",
        "ONLINE", "OFFLINE", "IGNORE", "AGGREGATE", "CONSTRAINT", "ALGORITHM", "DEFINER", "SQL", "SECURITY", "INVOKER",
    ]

    /// Moves behind the kind of object that a CREATE, ALTER or DROP is about.
    private mutating func objectKind() -> (kind: String, words: Set<String>)? {
        var words: Set<String> = []
        while tokens[safe: index] != nil {
            // As in `DEFINER = 'ada'@'%'` and `ALGORITHM = MERGE`.
            let isValue = index > 0 && (isMark("=", at: -1) || isMark("@", at: -1))
            guard !isValue, let word = keyword() else {
                guard words.contains("DEFINER") || words.contains("ALGORITHM") else { return nil }
                index += 1
                continue
            }
            index += 1
            let isKind = ["TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE"].contains(word)
            if isKind || Self.routines.contains(word) || Self.otherKinds.contains(word) { return (word, words) }
            guard Self.modifiers.contains(word) || words.contains("DEFINER") else { return nil }
            words.insert(word)
        }
        return nil
    }

    private mutating func create() -> SchemaStatement.Kind {
        guard let (kind, words) = objectKind() else {
            addUnread()
            return .plain
        }
        if !words.isDisjoint(with: ["TEMP", "TEMPORARY"]) {
            guard kind == "TABLE" || kind == "VIEW" else { return .plain }
            let isCertain = !takeCondition()
            if let name = qualifiedName() { add(name, .temporaryCreated, isCertain: isCertain) }
            return .plain
        }
        switch kind {
        case "TABLE", "VIEW":
            let isCertain = !takeCondition()
            guard let name = qualifiedName() else { break }
            add(name, words.contains("REPLACE") || words.contains("ALTER") ? .redefined : .created, isCertain: isCertain)
            return .plain
        case "INDEX":
            _ = take("CONCURRENTLY")
            let isCertain = !takeCondition()
            let index = keyword() == "ON" ? nil : qualifiedName()
            guard take("ON") else { break }
            _ = take("ONLY")
            guard var table = qualifiedName() else { break }
            // SQLite writes the schema before the name of the index
            // (https://www.sqlite.org/lang_createindex.html).
            if table.schema == nil { table.schema = index?.schema }
            add(table, .index(.added, index?.name), isCertain: isCertain)
            // The server lists each unique index as a constraint, too.
            if driver == .mysql, words.contains("UNIQUE") { add(table, .constraint(.added, index?.name), isCertain: isCertain) }
            return .plain
        case "SCHEMA":
            // It can create the tables in it at once.
            if words.contains("XML") || !contains("CREATE") { return .plain }
        case "DATABASE": return .plain
        case let routine where Self.routines.contains(routine):
            // A body in quotes ends with its statement.
            return driver == .postgres && !contains("ATOMIC") ? .plain : .routine
        default: return .plain
        }
        addUnread()
        return .plain
    }

    private mutating func drop() {
        guard let (kind, words) = objectKind() else { return addUnread() }
        guard words.isDisjoint(with: ["TEMP", "TEMPORARY"]) else { return }
        _ = take("CONCURRENTLY")
        let isCertain = !takeCondition()
        defer { addDependents() }
        guard ["TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE"].contains(kind) else { return }
        // Elsewhere than on MySQL a database is no schema, and it can have
        // been the recorded one.
        guard kind != "DATABASE" || driver == .mysql else { return addUnread() }
        for part in parts() {
            var reader = subreader(of: part)
            guard let name = reader.qualifiedName() else {
                addUnread()
                continue
            }
            switch kind {
            case "TABLE", "VIEW": add(name, .dropped, isCertain: isCertain)
            case "SCHEMA", "DATABASE":
                changes.append(Change(target: .schema(name.name), action: .dropped, isCertain: false))
            default:
                if reader.take("ON"), let table = reader.qualifiedName() {
                    dropIndex(name.name, of: table, isCertain: isCertain)
                } else if isTransactSQL, let table = name.schema {
                    // The older form, `DROP INDEX table.index`.
                    add(Name(schema: name.catalog, name: table), .index(.dropped, name.name), isCertain: isCertain)
                } else {
                    changes.append(Change(target: .unnamed(schema: name.schema), action: .index(.dropped, name.name), isCertain: isCertain))
                }
            }
        }
    }

    /// What a CASCADE at the end takes along is not in the text.
    private mutating func addDependents() {
        guard driver == .postgres, tokens.last?.kind == .word, tokens.last?.text(in: text).uppercased() == "CASCADE" else { return }
        changes.append(Change(target: .unnamed(schema: nil), action: .droppedWithDependents, isCertain: false))
    }

    /// MySQL's primary key is the index of that name.
    private mutating func dropIndex(_ name: String?, of table: Name, isCertain: Bool) {
        add(table, .index(.dropped, name), isCertain: isCertain)
        if driver == .mysql, name?.uppercased() == "PRIMARY" { add(table, .primaryKeyDropped, isCertain: isCertain) }
    }

    private mutating func alter() -> SchemaStatement.Kind {
        // `ALTER DEFAULT PRIVILEGES` and `ALTER SYSTEM` name no object.
        if take("DEFAULT", "PRIVILEGES") || take("SYSTEM") { return .plain }
        guard let (kind, _) = objectKind() else {
            addUnread()
            return .plain
        }
        switch kind {
        case "TABLE", "VIEW": alterTable(isView: kind == "VIEW")
        case "INDEX": alterIndex()
        case "DATABASE": if !contains("SET") { addUnread() }
        case let routine where Self.routines.contains(routine) && driver != .postgres: return .routine
        case "ROLE", "USER", "GROUP", "LOGIN": break
        case "TYPE": if !contains("VALUE") || contains("RENAME") { addUnread() }
        case "SCHEMA", "DOMAIN": addUnread()
        default: if contains("RENAME", "SCHEMA") { addUnread() }
        }
        return .plain
    }

    /// `CLUSTER [(option, …)] [VERBOSE] [table [USING index]]`, and in the
    /// older form `CLUSTER index ON table`
    /// (https://www.postgresql.org/docs/current/sql-cluster.html). Without an
    /// index it follows the one that was chosen before.
    private mutating func cluster() {
        _ = listedColumns()
        _ = take("VERBOSE")
        guard let first = qualifiedName() else { return }
        if take("USING") {
            choosesIndex(of: first)
        } else if take("ON") {
            guard let table = qualifiedName() else { return addUnread() }
            choosesIndex(of: table)
        }
    }

    /// One index of the table gets a mark, and the one that had it before,
    /// which the text does not name, loses it.
    private mutating func choosesIndex(of table: Name) { add(table, .index(.altered, nil)) }

    /// An index whose table is not named.
    private mutating func alteredIndex(_ index: Name, isCertain: Bool = true) {
        changes.append(Change(target: .unnamed(schema: index.schema), action: .index(.altered, index.name), isCertain: isCertain))
    }

    private mutating func alterIndex() {
        let isCertain = !takeCondition()
        let isEvery = isTransactSQL && keyword() == "ALL"
        guard let index = qualifiedName() else { return addUnread() }
        if take("RENAME", "TO"), let new = qualifiedName() {
            changes += [(SchemaStatement.Step.dropped, index.name), (.added, new.name)].map {
                Change(target: .unnamed(schema: index.schema), action: .index($0.0, $0.1), isCertain: isCertain)
            }
        } else if take("ON"), let table = qualifiedName() {
            switch keyword() {
            case "REORGANIZE": break
            // Without options it keeps those it has.
            case "REBUILD" where !contains("WITH"): break
            case "REBUILD", "SET": add(table, .index(.altered, isEvery ? nil : index.name), isCertain: isCertain)
            // A disabled index can disable the keys that rest on it.
            default: addUnread()
            }
        } else if ["SET", "RESET"].contains(keyword()) {
            alteredIndex(index, isCertain: isCertain)
        } else {
            addUnread()
        }
    }

    private mutating func alterTable(isView: Bool) {
        let isCertain = !takeCondition()
        _ = take("ONLY")
        guard let table = qualifiedName() else { return addUnread() }
        if isView, driver != .postgres {
            add(table, .redefined, isCertain: isCertain)
            return
        }
        if isMark("*") { index += 1 }
        _ = take("WITH", "CHECK") || take("WITH", "NOCHECK")
        var verb: [SQLToken] = []
        for clause in parts() {
            var reader = subreader(of: clause)
            // T-SQL writes ADD and DROP COLUMN once for a list
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
            if isTransactSQL {
                if ["ADD", "DROP", "ALTER"].contains(reader.keyword()) {
                    let isColumn = ["COLUMN", "CONSTRAINT"].contains(reader.keyword(1)) && reader.keyword() == "DROP"
                    verb = Array(clause.prefix(isColumn ? 2 : 1))
                } else if ["COLUMN", "CONSTRAINT"].contains(reader.keyword()), !verb.isEmpty {
                    reader = subreader(of: verb.prefix(1) + clause)
                } else {
                    reader = subreader(of: verb + clause)
                }
            }
            reader.clause(of: table)
            changes += reader.changes.map {
                Change(target: $0.target, action: $0.action, isCertain: $0.isCertain && isCertain, written: $0.written)
            }
        }
    }

    private mutating func rename(_ from: Name, to: Name) {
        let new = Name(catalog: to.catalog ?? from.catalog, schema: to.schema ?? from.schema, name: to.name)
        add(from, .renamed(to: new))
        add(new, .created)
    }

    /// System procedures that only read.
    private static let readingProcedures: Set<String> = [
        "sp_who", "sp_who2", "sp_lock", "sp_columns", "sp_tables", "sp_pkeys", "sp_fkeys", "sp_statistics", "sp_databases",
        "sp_spaceused", "sp_depends",
    ]

    /// `EXEC sp_rename 'path', 'new name'[, 'COLUMN' | 'INDEX' | 'OBJECT']`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    /// What another procedure does is not told.
    private mutating func callProcedure() {
        guard isTransactSQL, let procedure = qualifiedName() else { return addUnread() }
        let called = procedure.name.lowercased()
        if Self.readingProcedures.contains(called) || called.hasPrefix("sp_help") { return }
        let arguments = parts()
        let values = arguments.compactMap { literal($0) }
        guard called == "sp_rename", values.count == arguments.count, values.count == 2 || values.count == 3 else { return addUnread() }
        var path = Reader(tokens: SQLLexer.lex(values[0], driver: driver).statements.first?.tokens ?? [], text: values[0], driver: driver)
        guard let last = path.qualifiedName(), path.index == path.tokens.count else { return addUnread() }
        let kind = values.count == 3 ? values[2].uppercased() : "OBJECT"
        let owner = last.schema.map { Name(schema: last.catalog, name: $0) }
        switch (kind, owner) {
        case ("OBJECT", _):
            rename(last, to: Name(name: values[1]))
            // It can be a constraint, whose table is not told.
            let steps = [(SchemaStatement.Step.dropped, last.name), (.added, values[1])]
            changes += steps.flatMap { step, name in
                [SchemaStatement.Action.constraint(step, name), .index(step, name)].map {
                    Change(target: .unnamed(schema: last.schema), action: $0, isCertain: false)
                }
            }
        case let ("COLUMN", owner?): add(owner, .columnRenamed(last.name, to: values[1]))
        case let ("INDEX", owner?):
            add(owner, .index(.dropped, last.name))
            add(owner, .index(.added, values[1]))
        default: addUnread()
        }
    }

    /// The value of an argument that is nothing but a string. The N of
    /// `N'…'` is a token of its own.
    private func literal(_ argument: [SQLToken]) -> String? {
        guard let last = argument.last, last.kind == .string else { return nil }
        if argument.count > 1 {
            guard argument.count == 2, argument[0].kind == .word, argument[0].text(in: text).uppercased() == "N" else { return nil }
        }
        return SQLStatementClassifier.unquoted(last.text(in: text))
    }

    /// SELECT INTO creates a table on PostgreSQL and SQL Server only.
    private mutating func selectInto() {
        guard driver == .postgres || isTransactSQL,
              let into = tokens.firstIndex(where: { $0.depth == tokens[0].depth && $0.kind == .word && $0.text(in: text).uppercased() == "INTO" })
        else { return }
        // INSERT INTO after a WITH.
        guard !tokens.contains(where: { $0.kind == .word && ["INSERT", "MERGE"].contains($0.text(in: text).uppercased()) }) else { return }
        index = into + 1
        let isTemporary = driver == .postgres && (take("TEMP") || take("TEMPORARY"))
        _ = take("UNLOGGED")
        _ = take("TABLE")
        guard let name = qualifiedName() else { return addUnread() }
        add(name, isTemporary ? .temporaryCreated : .created)
    }

    // MARK: Clauses of ALTER TABLE

    /// First words of clauses that leave every recorded definition alone.
    private static let harmlessClauses: Set<String> = [
        "OWNER", "ENABLE", "DISABLE", "FORCE", "RESET", "AUTO_INCREMENT", "ROW_FORMAT", "COMMENT", "ALGORITHM",
        "LOCK", "ORDER", "KEY_BLOCK_SIZE", "MAX_ROWS", "MIN_ROWS", "AVG_ROW_LENGTH", "CHECKSUM", "DELAY_KEY_WRITE", "PACK_KEYS",
        "STATS_AUTO_RECALC", "STATS_PERSISTENT", "STATS_SAMPLE_PAGES", "COMPRESSION", "ENCRYPTION", "TABLESPACE", "PARTITION",
        "REMOVE", "TRUNCATE", "REORGANIZE", "REBUILD", "OPTIMIZE", "ANALYZE", "REPAIR", "COALESCE", "EXCHANGE", "SWITCH",
    ]

    /// `isCertain` of the changes only covers the clause.
    private mutating func clause(of table: Name) {
        guard let verb = keyword() else { return addUnread() }
        index = 1
        switch verb {
        case "ADD":
            let isColumn = take("COLUMN")
            let isCertain = !takeCondition()
            if isMark("(") {
                // MySQL takes a list of columns in parentheses.
                index += 1
                let inside = subreader(of: Array(tokens[index..<max(index, tokens.count - 1)]))
                for part in inside.parts() {
                    var item = subreader(of: part)
                    item.addition(to: table, isColumn: false, isCertain: isCertain)
                    changes += item.changes
                }
            } else {
                addition(to: table, isColumn: isColumn, isCertain: isCertain)
            }
        case "DROP":
            removal(from: table)
            addDependents()
        case "ALTER":
            if !take("COLUMN"), let kind = keyword(), ["INDEX", "CHECK", "CONSTRAINT"].contains(kind) {
                index += 1
                // An index can only be made visible or invisible, which is not
                // recorded.
                if kind != "INDEX" { add(table, .constraint(.altered, identifier())) }
                return
            }
            guard let column = identifier() else { return addUnread() }
            alterColumn(column, of: table)
        case "MODIFY", "CHANGE":
            _ = take("COLUMN")
            let isCertain = !takeCondition()
            guard let old = identifier(), let new = verb == "CHANGE" ? identifier() : old else { return addUnread() }
            if old != new { add(table, .columnRenamed(old, to: new), isCertain: isCertain) }
            var definition = self
            var written = definition.writtenColumn([
                "AUTO_INCREMENT", "COMMENT", "CHARACTER", "CHARSET", "FIRST", "AFTER", "KEY", "VISIBLE", "INVISIBLE",
            ])
            written.open = [.nullable, .defaultValue, .rules]
            add(table, .columnAltered(new, written), isCertain: isCertain)
            columnConstraints(of: new, in: table, isCertain: isCertain)
        case "RENAME": renaming(of: table)
        case "SET" where take("SCHEMA"):
            guard let schema = identifier() else { return addUnread() }
            rename(table, to: Name(schema: schema, name: table.name))
        case "CLUSTER", "REPLICA": choosesIndex(of: table)
        case "SET" where take("WITHOUT", "CLUSTER"): choosesIndex(of: table)
        case "SET" where setsStorage: break
        // On SQL Server the options go to the clustered index.
        case "REBUILD" where isTransactSQL && contains("WITH"): add(table, .index(.altered, nil))
        case "NO" where keyword() == "FORCE": break
        case "ENABLE" where driver == .postgres, "DISABLE" where driver == .postgres:
            if let isChecked = checksForeignKeys(after: verb) { add(table, .foreignKeysChecked(isChecked)) }
        // Another engine can build other indexes.
        case "ENGINE" where contains("INNODB") && !contains("CHARSET", "CHARACTER", "COLLATE"): add(table, .index(.altered, nil))
        case "VALIDATE" where take("CONSTRAINT"), "CHECK" where take("CONSTRAINT"), "NOCHECK" where take("CONSTRAINT"):
            let name = keyword() == "ALL" ? nil : identifier()
            add(table, .constraint(.altered, name))
        case let word where Self.harmlessClauses.contains(word) && !contains("CHARSET", "CHARACTER", "COLLATE", "ENGINE"): break
        default: addUnread()
        }
    }

    /// Whether foreign keys are checked after ENABLE or DISABLE TRIGGER, nil
    /// when it is about the triggers of users. PostgreSQL checks keys with
    /// triggers of its own, which ALL includes and which can be named, too
    /// (https://www.postgresql.org/docs/current/sql-altertable.html). One that
    /// is enabled for replicas does not fire in an ordinary session.
    private mutating func checksForeignKeys(after verb: String) -> Bool? {
        let isForReplicas = take("REPLICA")
        _ = take("ALWAYS")
        guard take("TRIGGER") else { return nil }
        if keyword() != "ALL" {
            guard let name = identifier(), name.hasPrefix("RI_ConstraintTrigger") else { return nil }
        }
        return verb == "ENABLE" && !isForReplicas
    }

    /// On SQL Server SET can also give the table a second one for its history.
    private var setsStorage: Bool {
        if isTransactSQL { return contains("LOCK_ESCALATION") && !contains("SYSTEM_VERSIONING") }
        return isMark("(") || ["TABLESPACE", "LOGGED", "UNLOGGED", "WITHOUT", "ACCESS"].contains(keyword())
    }

    /// What follows `ALTER COLUMN name`.
    private mutating func alterColumn(_ column: String, of table: Name) {
        var written = SchemaStatement.ColumnChange()
        if isTransactSQL {
            if let verb = keyword(), verb == "ADD" || verb == "DROP" {
                index += 1
                switch keyword() {
                case "PERSISTED": written.open = [.rules]
                case "MASKED", "SPARSE", "ROWGUIDCOL", "HIDDEN", "NOT": return
                default: return addUnread()
                }
            } else {
                written = writtenColumn(["SPARSE", "WITH", "ENCRYPTED", "GENERATED", "MASKED"])
                written.open = [.nullable, .rules]
            }
            add(table, .columnAltered(column, written))
            return
        }
        if take("TYPE") || take("SET", "DATA", "TYPE") {
            written.type = upTo(["COLLATE", "USING"])
            // The server writes the default and a generated value anew.
            written.open = [.defaultValue, .rules]
        } else if take("SET", "DEFAULT") {
            written.defaultValue = rest()
        } else if take("DROP", "DEFAULT") {
            written.defaultValue = ""
        } else if take("SET", "NOT", "NULL") {
            written.isNullable = false
        } else if take("DROP", "NOT", "NULL") {
            written.isNullable = true
        } else if take("SET", "VISIBLE") || take("SET", "INVISIBLE") {
            written.open = [.rules]
        } else if take("SET", "STATISTICS") || take("SET", "STORAGE") || take("SET", "COMPRESSION") {
            return
        } else if ["SET", "RESET"].contains(keyword()), isMark("(", at: 1) {
            return
        } else if contains("IDENTITY", "GENERATED", "EXPRESSION", "RESTART") {
            written.open = [.defaultValue, .rules]
        } else {
            return addUnread()
        }
        add(table, .columnAltered(column, written))
    }

    private func rest() -> String {
        guard let first = tokens[safe: index], let last = tokens.last else { return "" }
        return String(text.unicodeScalars[first.range.lowerBound..<last.range.upperBound])
    }

    /// The text from here up to one of the words `ends`.
    private mutating func upTo(_ ends: Set<String>) -> String? {
        let start = index
        let depth = tokens[safe: index]?.depth ?? 0
        while let token = tokens[safe: index] {
            if token.depth == depth, let word = keyword(), ends.contains(word) { break }
            index += 1
        }
        guard index > start else { return nil }
        return String(text.unicodeScalars[tokens[start].range.lowerBound..<tokens[index - 1].range.upperBound])
    }

    /// The type of a column that is written whole and, where the text has
    /// them, whether it takes NULL and its default.
    private mutating func writtenColumn(_ ends: Set<String>) -> SchemaStatement.ColumnChange {
        let words: Set<String> = [
            "NOT", "NULL", "DEFAULT", "COLLATE", "ON", "AS", "PRIMARY", "UNIQUE", "CHECK", "REFERENCES", "CONSTRAINT",
        ]
        var column = SchemaStatement.ColumnChange()
        column.type = upTo(words.union(ends))
        let depth = tokens[0].depth
        while let token = tokens[safe: index] {
            if token.depth > depth {
                index += 1
            } else if take("NOT", "NULL") {
                column.isNullable = false
            } else if take("NULL") {
                column.isNullable = true
            } else if take("DEFAULT") {
                column.defaultValue = upTo(words.union(ends).subtracting(["NULL"]))
            } else {
                index += 1
            }
        }
        return column
    }

    /// What a column that is written whole brings along.
    private mutating func columnConstraints(of column: String, in table: Name, isCertain: Bool) {
        let words = Set(tokens.dropFirst(index).filter { $0.kind == .word }.map { $0.text(in: text).uppercased() })
        if words.contains("REFERENCES") { add(table, .foreignKeyAdded(columns: [column]), isCertain: isCertain) }
        let isKey = words.contains("PRIMARY") || driver == .mysql && words.contains("KEY") && !words.contains("UNIQUE")
        if isKey || words.contains("UNIQUE") { add(table, .index(.added, nil), isCertain: isCertain) }
        if isKey { add(table, .primaryKeyAdded(columns: [column]), isCertain: isCertain) }
        if words.contains("UNIQUE") || words.contains("CHECK") { add(table, .constraint(.added, nil), isCertain: isCertain) }
    }

    private static let itemWords: Set<String> = [
        "PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "EXCLUDE", "PERIOD", "PARTITION", "NOT", "DEFAULT", "CONNECTION",
    ]

    private mutating func addition(to table: Name, isColumn: Bool, isCertain: Bool) {
        var constraint: String?
        if !isColumn, take("CONSTRAINT"), keyword().map({ !Self.itemWords.contains($0) }) ?? true { constraint = identifier() }
        let namesIndexes = driver == .mysql || driver == .sqlserver
        switch isColumn ? nil : keyword() {
        case "PRIMARY":
            let used = usedIndex()
            while tokens[safe: index] != nil, !isMark("(") { index += 1 }
            if let used { add(table, .index(.dropped, used), isCertain: isCertain) }
            add(table, .index(.added, driver == .mysql ? "PRIMARY" : constraint), isCertain: isCertain)
            add(table, .primaryKeyAdded(columns: used == nil ? listedColumns() : []), isCertain: isCertain)
        case "UNIQUE":
            index += 1
            let used = usedIndex()
            _ = take("INDEX") || take("KEY")
            let isNamed = keyword() != "USING" && keyword() != "CLUSTERED" && keyword() != "NONCLUSTERED" && !isMark("(")
            let own = isNamed && driver == .mysql ? identifier() : nil
            if let used { add(table, .index(.dropped, used), isCertain: isCertain) }
            add(table, .index(.added, own ?? constraint), isCertain: isCertain)
            add(table, .constraint(.added, own ?? constraint), isCertain: isCertain)
        case "CHECK":
            add(table, .constraint(.added, constraint), isCertain: isCertain)
        case "EXCLUDE":
            add(table, .index(.added, constraint), isCertain: isCertain)
            add(table, .constraint(.added, constraint), isCertain: isCertain)
        case "INDEX" where namesIndexes, "KEY" where driver == .mysql, "FULLTEXT" where driver == .mysql, "SPATIAL" where driver == .mysql:
            index += 1
            _ = take("INDEX") || take("KEY")
            let isCertain = !takeCondition() && isCertain
            add(table, .index(.added, isMark("(") ? nil : identifier()), isCertain: isCertain)
        case "FOREIGN":
            while tokens[safe: index] != nil, !isMark("(") { index += 1 }
            add(table, .foreignKeyAdded(columns: listedColumns()), isCertain: isCertain)
        case "PARTITION": break
        case "NOT":
            guard take("NOT", "NULL"), let column = identifier() else { return addUnread() }
            add(table, .columnAltered(column, .init(isNullable: false)), isCertain: isCertain)
        case "DEFAULT":
            // `ADD CONSTRAINT name DEFAULT value FOR column`, on SQL Server.
            index += 1
            let value = upTo(["FOR"])
            guard take("FOR"), let column = identifier() else { return addUnread() }
            add(table, .columnAltered(column, .init(defaultValue: value)), isCertain: isCertain)
        case let item? where Self.itemWords.contains(item): addUnread()
        default:
            guard let column = identifier() else { return addUnread() }
            add(table, .columnAdded(column), isCertain: isCertain)
            columnConstraints(of: column, in: table, isCertain: isCertain)
        }
    }

    /// The index that `USING INDEX name` turns into the one of a constraint.
    private func usedIndex() -> String? {
        var ahead = self
        while ahead.tokens[safe: ahead.index] != nil, !ahead.isMark("(") {
            if ahead.take("USING", "INDEX") { return ahead.identifier() }
            ahead.index += 1
        }
        return nil
    }

    private mutating func removal(from table: Name) {
        let isColumn = take("COLUMN")
        if !isColumn {
            switch keyword() {
            case "CONSTRAINT":
                index += 1
                let isCertain = !takeCondition()
                add(table, .constraint(.dropped, identifier()), isCertain: isCertain)
                return
            case "CHECK":
                index += 1
                add(table, .constraint(.dropped, identifier()))
                return
            case "INDEX" where driver == .mysql, "KEY" where driver == .mysql:
                index += 1
                let isCertain = !takeCondition()
                dropIndex(identifier(), of: table, isCertain: isCertain)
                return
            case "PRIMARY":
                add(table, .index(.dropped, "PRIMARY"))
                add(table, .primaryKeyDropped)
                return
            case "FOREIGN":
                add(table, .foreignKeyDropped)
                return
            case "PARTITION": return
            case "PERIOD", "SYSTEM": return addUnread()
            default: break
            }
        }
        let isCertain = !takeCondition()
        guard let name = identifier() else { return addUnread() }
        // T-SQL takes the word COLUMN as required, and a name alone is a
        // constraint.
        add(table, isTransactSQL && !isColumn ? .constraint(.dropped, name) : .columnDropped(name), isCertain: isCertain)
    }

    private mutating func renaming(of table: Name) {
        if take("COLUMN") {
            let isCertain = !takeCondition()
            guard let old = identifier(), take("TO"), let new = identifier() else { return addUnread() }
            add(table, .columnRenamed(old, to: new), isCertain: isCertain)
        } else if driver == .mysql, take("INDEX") || take("KEY") {
            guard let old = identifier(), take("TO"), let new = identifier() else { return addUnread() }
            add(table, .index(.dropped, old))
            add(table, .index(.added, new))
            add(table, .constraint(.dropped, old), isCertain: false)
            add(table, .constraint(.added, new), isCertain: false)
        } else if take("CONSTRAINT") {
            guard let old = identifier(), take("TO"), let new = identifier() else { return addUnread() }
            // With the constraint its index gets the name, if it has one.
            for (step, name) in [(SchemaStatement.Step.dropped, old), (.added, new)] {
                add(table, .constraint(step, name))
                add(table, .index(step, name))
            }
        } else if take("TO") || take("AS") {
            guard let new = qualifiedName() else { return addUnread() }
            rename(table, to: new)
        } else if let first = qualifiedName() {
            // `RENAME a TO b` renames a column, and MySQL's `RENAME b` the
            // table.
            if take("TO"), let new = identifier() {
                add(table, .columnRenamed(first.name, to: new))
            } else if driver == .mysql {
                rename(table, to: first)
            } else {
                addUnread()
            }
        } else {
            addUnread()
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
