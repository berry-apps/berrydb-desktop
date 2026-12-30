import BerryDriverKit
import Foundation

/// A table or one of its columns that a schema change renames, removes or
/// gives another type, by the names they have before it.
public struct ChangedName: Sendable, Hashable {
    public let table: TableRef
    /// Nil for the whole table.
    public let column: String?

    init(table: TableRef, column: String?) {
        self.table = table
        self.column = column
    }

    /// Those of a review, each once. Code goes on with a new column, index or
    /// key as before, so they are not among them.
    public static func all(in statements: [PlannedStatement]) -> [ChangedName] {
        let changes = statements.flatMap(\.changes)
        let names = NamesBefore(changes)
        var found: [ChangedName] = []
        for change in changes {
            guard let table = names.table(of: change) else { continue }
            if case .rebuildTable(_, let rebuild) = change {
                // Its columns keep their names, and one of another type can
                // answer otherwise.
                for case .alterColumn(_, let old, let new) in rebuild.changes where old.type != new.type {
                    let name = ChangedName(table: table, column: old.name)
                    if !found.contains(name) { found.append(name) }
                }
                continue
            }
            let column: String?
            switch change {
            case .renameTable, .dropTable: column = nil
            case .dropColumn(_, let spec): column = spec.name
            case .renameColumn(_, let from, _): column = from
            case .alterColumn(let ref, let old, let new):
                guard old.type != new.type || old.name != new.name else { continue }
                column = names.renames(of: ref)[new.name] ?? new.name
            case .createTable, .addColumn, .createIndex, .dropIndex, .renameIndex, .addForeignKey, .dropForeignKey, .addKey, .dropKey,
                 .addCheck, .dropCheck, .renameConstraint, .rebuildTable: continue
            }
            let name = ChangedName(table: table, column: column)
            if !found.contains(name) { found.append(name) }
        }
        return found
    }
}

/// What uses the names that a schema change touches, as far as the app
/// knows: from the schema it stored and the statements it logged. A name is
/// looked up in texts, so a match is likely and not certain.
public struct SchemaReach: Sendable, Equatable {
    /// Views whose query names one of them.
    public var views: [TableRef] = []
    /// Tables with a foreign key to one of them.
    public var tables: [TableRef] = []
    /// Different statements of the history, the newest first. Nil when the
    /// statements of the connection are not logged.
    public var queries: [String]?
    /// Views whose query was not read.
    public var unreadViews = 0
    /// False while the schema has not been stored, so that views and tables
    /// are not known.
    public var isSchemaRead = false
    /// Nil while the functions, procedures and triggers are not known.
    public var routines: RoutineReach?

    public init() {}

    /// Not for the main thread.
    /// - Parameters:
    ///   - objects: the tables and views of the connection.
    ///   - rules: what is stored of them.
    ///   - statements: the newest first; nil when they are not logged.
    public init(
        of changed: [ChangedName], objects: [SchemaObject], rules: [(ref: TableRef, rules: TableRules)], statements: [String]?,
        names: TableNames, driver: DriverID
    ) {
        let text = NameSearch(changed: changed, names: names, driver: driver)
        var views: Set<TableRef> = []
        var readViews = 0
        var tables: Set<TableRef> = []
        for (ref, rules) in rules {
            if let query = rules.viewText {
                readViews += 1
                if text.isNamed(in: query) { views.insert(ref) }
            }
            for key in rules.foreignKeys where Self.refers(key, of: ref, toOneOf: changed) { tables.insert(ref) }
        }
        self.views = Self.sorted(views)
        self.tables = Self.sorted(tables)
        isSchemaRead = !rules.isEmpty
        unreadViews = isSchemaRead ? max(0, objects.filter { $0.kind == .view }.count - readViews) : 0
        guard let statements else { return }
        var seen: Set<String> = []
        // Longer than anybody writes: a script with its rows.
        queries = statements.filter { statement in
            statement.utf8.count < 100_000 && seen.insert(statement).inserted && !Task.isCancelled && text.isNamed(in: statement)
        }
    }

    private static func sorted(_ refs: Set<TableRef>) -> [TableRef] {
        refs.sorted { ($0.database ?? "", $0.name) < ($1.database ?? "", $1.name) }
    }

    private static func refers(_ key: TableRules.ForeignKey, of ref: TableRef, toOneOf changed: [ChangedName]) -> Bool {
        let parent = TableRef(database: key.referencedSchema ?? ref.database, name: key.referencedTable ?? "")
        guard parent != ref else { return false }
        return changed.contains { name in
            guard name.table == parent else { return false }
            guard let column = name.column else { return true }
            return key.referencedColumns.contains(column)
        }
    }
}

/// Whether a text names one of the changed tables and, for a column, the
/// column beside it. `SELECT *` names none.
private struct NameSearch {
    let changed: [ChangedName]
    let names: TableNames
    let driver: DriverID

    func isNamed(in sql: String) -> Bool {
        let tables = StatementTables(in: sql, among: names, driver: driver).tables
        let candidates = changed.filter { name in tables.contains { $0.database == name.table.database && $0.name == name.table.name } }
        guard !candidates.isEmpty else { return false }
        if candidates.contains(where: { $0.column == nil }) { return true }
        var words: Set<String> = []
        for statement in SQLLexer.lex(sql, driver: driver).statements {
            for token in statement.tokens {
                switch token.kind {
                case .word: words.insert(token.text(in: sql).lowercased())
                case .quotedIdentifier: words.insert(SQLStatementClassifier.unquoted(token.text(in: sql)).lowercased())
                default: break
                }
            }
        }
        return candidates.contains { name in name.column.map { words.contains($0.lowercased()) } ?? true }
    }
}
