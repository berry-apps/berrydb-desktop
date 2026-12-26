import BerryDriverKit
import Foundation

/// What a text says it does to the definitions of tables and views, read from
/// its words alone. It is used to find the statement behind a recorded
/// change, so whatever is not understood is left out: no answer is better
/// than a wrong one. A statement in the body of a routine has not run when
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
    }

    public enum Step: Hashable, Sendable {
        case added, dropped, altered
    }

    /// What of a column an ALTER sets.
    public enum Trait: Hashable, Sendable {
        case type, nullable, defaultValue
    }

    public enum Action: Hashable, Sendable {
        case created, dropped
        /// The text gives a view that may exist a new query.
        case redefined
        /// `traits` is nil when the text writes the whole column anew.
        case column(Step, String, traits: Set<Trait>?)
        /// Nil where the server chooses the name.
        case index(Step, String?)
        case foreignKeyAdded(columns: [String])
        case primaryKeyAdded(columns: [String])
        /// Nil where the server chooses the name, or the text only says the
        /// kind. A dropped one can be of any kind.
        case constraint(Step, String?)
        case droppedWithDependents
        case other
    }

    public struct Change: Hashable, Sendable {
        public let target: Target
        public let action: Action
        /// False when the statement can succeed without doing it, as with
        /// IF EXISTS.
        public let isCertain: Bool
    }

    public static func changes(in sql: String, driver: DriverID) -> [Change] {
        guard [.postgres, .mysql, .sqlserver, .sqlite, .libsql].contains(driver) else { return [] }
        let lexed = SQLLexer.lex(sql, driver: driver)
        // A server may skip what is in an executable comment.
        var isCertain = !lexed.hazards.contains(.executableComment)
        var changes: [Change] = []
        for statement in lexed.statements {
            let bounds = [0] + statement.transactSQLBoundaries.sorted() + [statement.tokens.count]
            for (start, end) in zip(bounds, bounds.dropFirst()) where start < end {
                var reader = Reader(tokens: Array(statement.tokens[start..<end]), text: sql, driver: driver)
                switch reader.read() {
                case .routine: return changes
                case .conditional: isCertain = false
                case .plain: break
                }
                changes += reader.changes.map {
                    Change(target: $0.target, action: $0.action, isCertain: $0.isCertain && isCertain)
                }
            }
        }
        return changes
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
        changes.append(Change(target: .object(target), action: action, isCertain: isCertain))
    }

    // MARK: Statements

    mutating func read() -> SchemaStatement.Kind {
        guard let lead = keyword() else { return .plain }
        index = 1
        switch lead {
        case "CREATE": return create()
        case "ALTER": return alter()
        case "DROP": drop()
        case "RENAME":
            guard take("TABLE") || take("TABLES") else { break }
            for part in parts() {
                var pair = subreader(of: part)
                guard let from = pair.qualifiedName(), pair.take("TO"), let to = pair.qualifiedName() else { continue }
                rename(from, to: to)
            }
        case "EXEC", "EXECUTE": renameByProcedure()
        case "SELECT", "WITH": selectInto()
        case "IF", "ELSE", "WHILE": return .conditional
        case "BEGIN" where driver == .sqlserver:
            // A block, which can belong to an IF, unless it opens a transaction.
            return ["TRAN", "TRANSACTION", "DISTRIBUTED"].contains(keyword()) ? .plain : .conditional
        default: break
        }
        return .plain
    }

    /// Moves to the kind of object that a CREATE, ALTER or DROP is about.
    /// What can stand before it differs by engine, such as DEFINER or
    /// CLUSTERED.
    private mutating func objectKind() -> (kind: String, words: Set<String>)? {
        var words: Set<String> = []
        while let token = tokens[safe: index] {
            if let word = keyword() {
                if ["TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE", "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "EVENT", "PACKAGE"]
                    .contains(word) {
                    index += 1
                    return (word, words)
                }
                if word == "AS" || word == "ON" { return nil }
                words.insert(word)
            }
            guard token.depth == tokens[0].depth else { return nil }
            index += 1
        }
        return nil
    }

    private mutating func create() -> SchemaStatement.Kind {
        guard let (kind, words) = objectKind() else { return .plain }
        // A temporary object is not among those whose changes are recorded.
        let isRecorded = words.isDisjoint(with: ["TEMP", "TEMPORARY"])
        switch kind {
        case "TABLE", "VIEW":
            let isCertain = !takeCondition()
            guard isRecorded, let name = qualifiedName() else { return .plain }
            add(name, words.contains("REPLACE") || words.contains("ALTER") ? .redefined : .created, isCertain: isCertain)
        case "INDEX":
            _ = take("CONCURRENTLY")
            let isCertain = !takeCondition()
            let index = keyword() == "ON" ? nil : qualifiedName()
            guard take("ON") else { return .plain }
            _ = take("ONLY")
            guard var table = qualifiedName() else { return .plain }
            // SQLite writes the schema before the name of the index
            // (https://www.sqlite.org/lang_createindex.html).
            if table.schema == nil { table.schema = index?.schema }
            add(table, .index(.added, index?.name), isCertain: isCertain)
        case "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "EVENT", "PACKAGE": return .routine
        default: break
        }
        return .plain
    }

    private mutating func drop() {
        guard let (kind, words) = objectKind(), words.isDisjoint(with: ["TEMP", "TEMPORARY"]) else { return }
        _ = take("CONCURRENTLY")
        let isCertain = !takeCondition()
        let takesDependents = driver == .postgres && tokens.last?.kind == .word && tokens.last?.text(in: text).uppercased() == "CASCADE"
        for part in parts() {
            var reader = subreader(of: part)
            guard let name = reader.qualifiedName() else { continue }
            switch kind {
            case "TABLE", "VIEW": add(name, .dropped, isCertain: isCertain)
            case "SCHEMA", "DATABASE":
                changes.append(Change(target: .schema(name.name), action: .dropped, isCertain: false))
            case "INDEX":
                if reader.take("ON"), let table = reader.qualifiedName() {
                    add(table, .index(.dropped, name.name), isCertain: isCertain)
                } else {
                    changes.append(Change(target: .unnamed(schema: name.schema), action: .index(.dropped, name.name), isCertain: isCertain))
                }
            default: return
            }
        }
        if takesDependents { changes.append(Change(target: .unnamed(schema: nil), action: .droppedWithDependents, isCertain: false)) }
    }

    private mutating func alter() -> SchemaStatement.Kind {
        guard let (kind, _) = objectKind() else { return .plain }
        switch kind {
        case "TABLE", "VIEW":
            let isCertain = !takeCondition()
            _ = take("ONLY")
            guard let table = qualifiedName() else { return .plain }
            if kind == "VIEW", driver != .postgres {
                add(table, .redefined, isCertain: isCertain)
                return .plain
            }
            if isMark("*") { index += 1 }
            _ = take("WITH", "CHECK") || take("WITH", "NOCHECK")
            let clauses = parts()
            var verb: [SQLToken] = []
            for clause in clauses {
                var reader = subreader(of: clause)
                // T-SQL writes ADD and DROP COLUMN once for a list
                // (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
                if driver == .sqlserver {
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
                    Change(target: $0.target, action: $0.action, isCertain: $0.isCertain && isCertain)
                }
            }
        case "INDEX":
            let isCertain = !takeCondition()
            guard let index = qualifiedName(), take("RENAME", "TO"), let new = qualifiedName() else { return .plain }
            changes += [(SchemaStatement.Step.dropped, index.name), (.added, new.name)].map {
                Change(target: .unnamed(schema: index.schema), action: .index($0.0, $0.1), isCertain: isCertain)
            }
        case "FUNCTION", "PROCEDURE", "PROC", "TRIGGER", "EVENT", "PACKAGE": return .routine
        default: break
        }
        return .plain
    }

    private mutating func rename(_ from: Name, to: Name) {
        add(from, .dropped)
        add(Name(catalog: to.catalog ?? from.catalog, schema: to.schema ?? from.schema, name: to.name), .created)
    }

    /// `EXEC sp_rename 'path', 'new name'[, 'COLUMN' | 'INDEX' | 'OBJECT']`
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    private mutating func renameByProcedure() {
        guard driver == .sqlserver, let procedure = qualifiedName(), procedure.name.lowercased() == "sp_rename" else { return }
        let arguments = parts()
        let values = arguments.compactMap { argument -> String? in
            guard argument.count == 1, argument[0].kind == .string else { return nil }
            return SQLStatementClassifier.unquoted(argument[0].text(in: text))
        }
        guard values.count == arguments.count, values.count == 2 || values.count == 3 else { return }
        var path = Reader(tokens: SQLLexer.lex(values[0], driver: driver).statements.first?.tokens ?? [], text: values[0], driver: driver)
        guard let last = path.qualifiedName(), path.index == path.tokens.count else { return }
        switch values.count == 3 ? values[2].uppercased() : "OBJECT" {
        case "OBJECT": rename(last, to: Name(name: values[1]))
        case let kind:
            guard let table = last.schema else { return }
            let owner = Name(schema: last.catalog, name: table)
            if kind == "COLUMN" {
                add(owner, .column(.dropped, last.name, traits: nil))
                add(owner, .column(.added, values[1], traits: nil))
            } else if kind == "INDEX" {
                add(owner, .index(.dropped, last.name))
                add(owner, .index(.added, values[1]))
            }
        }
    }

    /// SELECT INTO creates a table on PostgreSQL and SQL Server only.
    private mutating func selectInto() {
        guard driver == .postgres || driver == .sqlserver,
              let into = tokens.firstIndex(where: { $0.depth == tokens[0].depth && $0.kind == .word && $0.text(in: text).uppercased() == "INTO" })
        else { return }
        index = into + 1
        guard keyword() != "TEMP", keyword() != "TEMPORARY" else { return }
        _ = take("UNLOGGED")
        _ = take("TABLE")
        // INSERT INTO after a WITH, and SELECT INTO a variable.
        guard tokens.allSatisfy({ $0.kind != .word || !["INSERT", "MERGE"].contains($0.text(in: text).uppercased()) }),
              let name = qualifiedName() else { return }
        add(name, .created)
    }

    // MARK: Clauses of ALTER TABLE

    /// `isCertain` of the changes only covers the clause.
    private mutating func clause(of table: Name) {
        guard let verb = keyword() else { return }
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
        case "DROP": removal(from: table)
        case "ALTER":
            if !take("COLUMN"), let kind = keyword(), ["INDEX", "CHECK", "CONSTRAINT"].contains(kind) {
                index += 1
                add(table, kind == "INDEX" ? .other : .constraint(.altered, identifier()))
                return
            }
            guard let column = identifier() else { return }
            add(table, .column(.altered, column, traits: driver == .sqlserver ? [.type, .nullable] : writtenTraits()))
        case "MODIFY":
            _ = take("COLUMN")
            let isCertain = !takeCondition()
            guard let column = identifier() else { return }
            add(table, .column(.altered, column, traits: nil), isCertain: isCertain)
        case "CHANGE":
            _ = take("COLUMN")
            let isCertain = !takeCondition()
            guard let old = identifier(), let new = identifier() else { return }
            if old == new {
                add(table, .column(.altered, old, traits: nil), isCertain: isCertain)
            } else {
                add(table, .column(.dropped, old, traits: nil), isCertain: isCertain)
                add(table, .column(.added, new, traits: nil), isCertain: isCertain)
            }
        case "RENAME": renaming(of: table)
        case "SET" where keyword() == "SCHEMA":
            index += 1
            guard let schema = identifier() else { return }
            rename(table, to: Name(schema: schema, name: table.name))
        case "VALIDATE" where take("CONSTRAINT"), "CHECK" where take("CONSTRAINT"), "NOCHECK" where take("CONSTRAINT"):
            let name = keyword() == "ALL" ? nil : identifier()
            add(table, .constraint(.altered, name))
        default: add(table, .other)
        }
    }

    /// What `ALTER COLUMN name` goes on to set; nil when it is not clear.
    private func writtenTraits() -> Set<SchemaStatement.Trait>? {
        let words = tokens[index...].filter { $0.kind == .word }.map { $0.text(in: text).uppercased() }
        return switch (words.first, words.dropFirst().first) {
        case ("TYPE", _), ("SET", "DATA"): [.type]
        case ("SET", "DEFAULT"), ("DROP", "DEFAULT"): [.defaultValue]
        case ("SET", "NOT"), ("DROP", "NOT"): [.nullable]
        default: nil
        }
    }

    private static let itemWords: Set<String> = [
        "PRIMARY", "UNIQUE", "FOREIGN", "CHECK", "EXCLUDE", "PERIOD", "PARTITION", "NOT", "DEFAULT",
    ]

    private mutating func addition(to table: Name, isColumn: Bool, isCertain: Bool) {
        var constraint: String?
        if !isColumn, take("CONSTRAINT"), keyword().map({ !Self.itemWords.contains($0) }) ?? true { constraint = identifier() }
        let namesIndexes = driver == .mysql || driver == .sqlserver
        switch isColumn ? nil : keyword() {
        case "PRIMARY":
            while tokens[safe: index] != nil, !isMark("(") { index += 1 }
            add(table, .index(.added, constraint), isCertain: isCertain)
            add(table, .primaryKeyAdded(columns: listedColumns()), isCertain: isCertain)
        case "UNIQUE":
            index += 1
            _ = take("INDEX") || take("KEY")
            let isNamed = keyword() != "USING" && keyword() != "CLUSTERED" && keyword() != "NONCLUSTERED" && !isMark("(")
            let own = isNamed && driver == .mysql ? identifier() : nil
            add(table, .index(.added, own ?? constraint), isCertain: isCertain)
            add(table, .constraint(.added, own ?? constraint), isCertain: isCertain)
        case "CHECK", "EXCLUDE":
            add(table, .constraint(.added, constraint), isCertain: isCertain)
        case "INDEX" where namesIndexes, "KEY" where driver == .mysql, "FULLTEXT" where driver == .mysql, "SPATIAL" where driver == .mysql:
            index += 1
            _ = take("INDEX") || take("KEY")
            let isCertain = !takeCondition() && isCertain
            add(table, .index(.added, isMark("(") ? nil : identifier()), isCertain: isCertain)
        case "FOREIGN":
            while tokens[safe: index] != nil, !isMark("(") { index += 1 }
            add(table, .foreignKeyAdded(columns: listedColumns()), isCertain: isCertain)
        case let item? where Self.itemWords.contains(item):
            add(table, .other)
        default:
            guard let column = identifier() else { return }
            add(table, .column(.added, column, traits: nil), isCertain: isCertain)
            let words = tokens[index...].filter { $0.kind == .word }.map { $0.text(in: text).uppercased() }
            if words.contains("REFERENCES") { add(table, .foreignKeyAdded(columns: [column]), isCertain: isCertain) }
            if words.contains("UNIQUE") || words.contains("PRIMARY") { add(table, .index(.added, nil), isCertain: isCertain) }
            if words.contains(where: ["UNIQUE", "PRIMARY", "CHECK"].contains) {
                add(table, .constraint(.added, nil), isCertain: isCertain)
            }
        }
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
                add(table, .index(.dropped, identifier()), isCertain: isCertain)
                return
            case "PRIMARY", "FOREIGN":
                add(table, .constraint(.dropped, nil))
                return
            case "PARTITION", "PERIOD", "SYSTEM":
                add(table, .other)
                return
            default: break
            }
        }
        let isCertain = !takeCondition()
        guard let name = identifier() else { return }
        // T-SQL takes the word COLUMN as required, and a name alone is a
        // constraint.
        let isConstraint = driver == .sqlserver && !isColumn
        add(table, isConstraint ? .constraint(.dropped, name) : .column(.dropped, name, traits: nil), isCertain: isCertain)
    }

    private mutating func renaming(of table: Name) {
        if take("COLUMN") {
            let isCertain = !takeCondition()
            guard let old = identifier(), take("TO"), let new = identifier() else { return }
            add(table, .column(.dropped, old, traits: nil), isCertain: isCertain)
            add(table, .column(.added, new, traits: nil), isCertain: isCertain)
        } else if driver == .mysql, take("INDEX") || take("KEY") {
            guard let old = identifier(), take("TO"), let new = identifier() else { return }
            add(table, .index(.dropped, old))
            add(table, .index(.added, new))
        } else if keyword() == "CONSTRAINT" {
            add(table, .other)
        } else if take("TO") || take("AS") {
            if let new = qualifiedName() { rename(table, to: new) }
        } else if let first = qualifiedName() {
            // `RENAME a TO b` renames a column, and MySQL's `RENAME b` the
            // table.
            if take("TO"), let new = identifier() {
                add(table, .column(.dropped, first.name, traits: nil))
                add(table, .column(.added, new, traits: nil))
            } else if driver == .mysql {
                rename(table, to: first)
            }
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
