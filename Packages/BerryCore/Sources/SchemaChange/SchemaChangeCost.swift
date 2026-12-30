import BerryDriverKit

/// A table that a statement does not change and that others wait for all the
/// same.
public struct WaitingTable: Sendable, Equatable {
    public let table: TableRef
    public let blocked: StatementCost.Blocked

    public init(table: TableRef, blocked: StatementCost.Blocked) {
        self.table = table
        self.blocked = blocked
    }
}

/// The server a schema change runs on, as far as its engine and version
/// decide what a statement does there.
public struct SchemaServer: Sendable, Equatable {
    public let engine: KeptPlan.Engine?
    /// The numbers of the version. Empty when it was not read.
    let version: [Int]

    /// - Parameter text: what `PlanRouter.serverVersion(of:)` answers.
    public init(driver: DriverID, version text: String?) {
        engine = KeptPlan.Engine(driver, version: text)
        let parts: [Substring] = (text ?? "").split(separator: "-")
        // MariaDB can put a number of MySQL before its own, as in
        // 5.5.5-10.11.6-MariaDB (https://mariadb.com/kb/en/server-system-variables/#version).
        var own: Substring = parts.first ?? ""
        if let name = parts.firstIndex(where: { $0.hasPrefix("MariaDB") }), name > 0 { own = parts[name - 1] }
        let digits = own.prefix { $0.isASCII && ($0.isNumber || $0 == ".") }
        version = digits.split(separator: ".").compactMap { Int($0) }
    }

    func isAtLeast(_ wanted: Int...) -> Bool {
        !version.isEmpty && !version.lexicographicallyPrecedes(wanted)
    }

    /// The newest version whose manual the rules below were taken from. Nil
    /// for SQLite, which is part of the app or of the system.
    public var newestKnown: Int? {
        switch engine {
        case .postgres: 19
        case .mysql: 26
        case .mariadb: 13
        case .sqlserver: 17
        case .sqlite, .libsql, nil: nil
        }
    }

    /// The rules are then those of an older version, and may have changed.
    public var isNewerThanRules: Bool {
        guard let newestKnown, let major = version.first else { return false }
        return major > newestKnown
    }
}

/// What a statement does to the sessions and the rows of its table while it
/// runs. A value that the documentation of the engine does not give, or that
/// depends on a version that was not read, is nil.
public struct StatementCost: Sendable, Equatable {
    /// What other sessions have to wait with.
    public enum Blocked: Int, Sendable, Comparable, CaseIterable {
        case nothing, writes, everything

        public static func < (left: Blocked, right: Blocked) -> Bool { left.rawValue < right.rawValue }
    }

    /// What the server goes through.
    public enum Work: Int, Sendable, Comparable, CaseIterable {
        /// The definition alone, whatever the number of rows.
        case definition
        case readsRows, writesRows

        public static func < (left: Work, right: Work) -> Bool { left.rawValue < right.rawValue }
    }

    public var blocked: Blocked?
    public var work: Work?

    public init(blocked: Blocked?, work: Work?) {
        self.blocked = blocked
        self.work = work
    }

    static let unknown = StatementCost(blocked: nil, work: nil)

    /// Of one statement that does both. An unknown part can only be worse, so
    /// the result is known where the other part is already the worst there is.
    func joined(with other: StatementCost) -> StatementCost {
        StatementCost(
            blocked: Self.worse(blocked, other.blocked, worst: .everything), work: Self.worse(work, other.work, worst: .writesRows)
        )
    }

    private static func worse<Level: Comparable>(_ one: Level?, _ other: Level?, worst: Level) -> Level? {
        if one == worst || other == worst { return worst }
        guard let one, let other else { return nil }
        return max(one, other)
    }
}

extension SchemaServer {
    /// What each statement of one review does, by its position. Nil for a
    /// statement that touches no table with rows: a new table, and an index
    /// or a key of one.
    /// - Parameter storage: `SchemaFacts.Table.storage`, by the names the
    ///   tables have now. The rules of MySQL and MariaDB are those of InnoDB.
    public func costs(of statements: [PlannedStatement], storage: [TableRef: String] = [:]) -> [StatementCost?] {
        let names = NamesBefore(statements.flatMap(\.changes))
        let own = ownCosts(of: statements, storage: storage, names)
        let kept = locksBefore(statements, own, names)
        return statements.indices.map { place -> StatementCost? in
            guard let cost = own[place], let change = statements[place].changes.first, let table = names.table(of: change),
                  let lock = kept[place][table] else { return own[place] }
            return StatementCost(blocked: cost.joined(with: lock).blocked, work: cost.work)
        }
    }

    /// Of each statement as if it ran alone.
    private func ownCosts(
        of statements: [PlannedStatement], storage: [TableRef: String], _ names: NamesBefore
    ) -> [StatementCost?] {
        statements.map { statement -> StatementCost? in
            var cost: StatementCost?
            // MySQL drops and adds the primary key of one statement as it
            // adds one.
            let addsKey = statement.changes.contains { if case .addKey = $0 { true } else { false } }
            for change in statement.changes {
                if engine == .mysql, addsKey, case .dropKey = change { continue }
                guard let table = names.table(of: change), !Self.isSetting(statement) else { continue }
                let next = onlineCost(of: change, in: statement)
                    ?? self.cost(of: change, in: statement.sql, storage: storage[table]?.lowercased())
                cost = cost?.joined(with: next) ?? next
            }
            return cost
        }
    }

    /// What the statements before each one still hold when it runs, by the
    /// names the tables have before all of them.
    private func locksBefore(
        _ statements: [PlannedStatement], _ own: [StatementCost?], _ names: NamesBefore
    ) -> [[TableRef: StatementCost]] {
        guard sharesTransaction(statements) else { return statements.map { _ in [:] } }
        var kept: [TableRef: StatementCost] = [:]
        var result: [[TableRef: StatementCost]] = []
        for (statement, cost) in zip(statements, own) {
            result.append(kept)
            guard let change = statement.changes.first else { continue }
            var locks: [(TableRef, StatementCost.Blocked?)] = []
            for other in lockedByKeys(of: statement) { locks.append((names.referenced(other.table, by: change), other.blocked)) }
            if let cost, let table = names.table(of: change) {
                locks.append((table, Self.lockKept(by: statement, blocking: cost.blocked)))
            }
            for (table, blocked) in locks {
                let lock = StatementCost(blocked: blocked, work: .definition)
                kept[table] = kept[table]?.joined(with: lock) ?? lock
            }
        }
        return result
    }

    /// Whether the statements run in one transaction on an engine that keeps
    /// each lock until its end, so that others wait during a later statement
    /// for what an earlier one took
    /// (https://www.postgresql.org/docs/current/explicit-locking.html,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/sql-server-transaction-locking-and-row-versioning-guide).
    private func sharesTransaction(_ statements: [PlannedStatement]) -> Bool {
        switch engine {
        case .sqlserver: true
        case .postgres: !statements.contains { $0.online?.standsAlone == true }
        case .mysql, .mariadb, .sqlite, .libsql, nil: false
        }
    }

    /// What others wait with once the statement has run. An online build lets
    /// them write while it works and takes a lock at its end, which then lasts
    /// as long as the transaction
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/indexes/guidelines-for-online-index-operations).
    /// For an index that is a shared lock
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/indexes/how-online-index-operations-work).
    /// ALTER TABLE needs one that nobody else can use the table with
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql,
    /// "Locks and ALTER TABLE"). For a key that is not clustered the page on
    /// the index options names a shared lock instead
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-index-option-transact-sql),
    /// so what such a key keeps is not known. Left to the server, a primary
    /// key is clustered where it can be, and a unique constraint is not.
    private static func lockKept(by statement: PlannedStatement, blocking own: StatementCost.Blocked?) -> StatementCost.Blocked? {
        guard statement.online == .onlineOrRefused, own != nil else { return own }
        switch statement.changes.first {
        case .createIndex?: return .writes
        case .addKey(_, let key)?:
            let isClustered = key.isClustered ?? key.isPrimary
            return isClustered ? .everything : nil
        default: return .everything
        }
    }

    /// For the forms that let others write, and nil for the usual ones. What
    /// MySQL and MariaDB are asked to do with LOCK=NONE costs what it does
    /// without, or is refused.
    ///
    /// PostgreSQL takes SHARE UPDATE EXCLUSIVE for both CONCURRENTLY and
    /// VALIDATE CONSTRAINT, which neither reads nor writes wait for
    /// (https://www.postgresql.org/docs/current/explicit-locking.html). NOT
    /// VALID leaves out the look at the rows and takes the lock of the usual
    /// form (https://www.postgresql.org/docs/current/sql-altertable.html).
    private func onlineCost(of change: SchemaChange, in statement: PlannedStatement) -> StatementCost? {
        switch (engine, statement.online) {
        case (.postgres, .concurrentIndex) where isAtLeast(12):
            let isNew = if case .createIndex = change { true } else { false }
            return StatementCost(blocked: .nothing, work: isNew ? .readsRows : .definition)
        case (.postgres, .unvalidated) where isAtLeast(12):
            let isKey = if case .addForeignKey = change { true } else { false }
            return StatementCost(blocked: isKey ? .writes : .everything, work: .definition)
        case (.postgres, .validation) where isAtLeast(12):
            return StatementCost(blocked: .nothing, work: .readsRows)
        case (.sqlserver, .onlineOrRefused) where isAtLeast(11):
            var cost = Self.sqlServer(change, in: statement.sql)
            cost.blocked = .nothing
            return cost
        default: return nil
        }
    }

    /// For each statement the tables that a key of it refers to and that
    /// others wait for too, with what they wait with by then.
    public func otherTablesWaiting(in statements: [PlannedStatement]) -> [[WaitingTable]] {
        let names = NamesBefore(statements.flatMap(\.changes))
        let kept = locksBefore(statements, ownCosts(of: statements, storage: [:], names), names)
        return zip(statements, kept).map { statement, kept -> [WaitingTable] in
            guard let change = statement.changes.first else { return [] }
            return lockedByKeys(of: statement).map { other -> WaitingTable in
                let earlier: StatementCost.Blocked = kept[names.referenced(other.table, by: change)]?.blocked ?? .nothing
                return WaitingTable(table: other.table, blocked: max(earlier, other.blocked))
            }
        }
    }

    /// PostgreSQL takes the lock of a new key on both tables
    /// (https://www.postgresql.org/docs/current/sql-altertable.html). For one
    /// that is dropped only the source says so, in versions 12 and 18: the
    /// triggers of the key go from the other table as well
    /// (`ATExecDropConstraint` in 12, `dropconstraint_internal` in 18,
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/commands/tablecmds.c).
    /// Empty for the other engines, whose pages on ALTER TABLE do not say what
    /// a key does to the table it refers to.
    private func lockedByKeys(of statement: PlannedStatement) -> [WaitingTable] {
        guard engine == .postgres else { return [] }
        if case .validation? = statement.online { return [] }
        return statement.changes.compactMap { change -> WaitingTable? in
            let key: ForeignKeySpec
            let blocked: StatementCost.Blocked
            switch change {
            case .addForeignKey(_, let added): (key, blocked) = (added, .writes)
            case .dropForeignKey(_, let dropped): (key, blocked) = (dropped, .everything)
            default: return nil
            }
            let other = TableRef(database: key.referencedSchema ?? change.table.database, name: key.referencedTable)
            return other == change.table ? nil : WaitingTable(table: other, blocked: blocked)
        }
    }

    /// The tables that are there before the statements run, by the names they
    /// have then, each once.
    public static func tables(before statements: [PlannedStatement]) -> [TableRef] {
        let changes = statements.flatMap(\.changes)
        let names = NamesBefore(changes)
        var found: [TableRef] = []
        for change in changes {
            if let table = names.table(of: change), !found.contains(table) { found.append(table) }
        }
        return found
    }

    /// A setting that a change needs is a statement before it.
    static func isSetting(_ statement: PlannedStatement) -> Bool { statement.sql.hasPrefix("PRAGMA ") }

    private func cost(of change: SchemaChange, in sql: String, storage: String?) -> StatementCost {
        switch engine {
        case .postgres:
            return isAtLeast(12) ? Self.postgres(change) : .unknown
        case .mysql:
            guard isAtLeast(8), storage == "innodb" else { return .unknown }
            return mysql(change)
        case .mariadb:
            guard isAtLeast(10, 6), storage == "innodb" else { return .unknown }
            return mariadb(change)
        case .sqlserver:
            return isAtLeast(11) ? Self.sqlServer(change, in: sql) : .unknown
        case .sqlite:
            return Self.sqlite(change, in: sql, journal: storage)
        case .libsql, nil:
            return .unknown
        }
    }

    // MARK: PostgreSQL

    /// https://www.postgresql.org/docs/current/sql-altertable.html,
    /// https://www.postgresql.org/docs/current/sql-createindex.html,
    /// https://www.postgresql.org/docs/current/sql-dropindex.html and
    /// https://www.postgresql.org/docs/current/sql-alterindex.html. Only
    /// ACCESS EXCLUSIVE keeps others from reading
    /// (https://www.postgresql.org/docs/current/explicit-locking.html).
    private static func postgres(_ change: SchemaChange) -> StatementCost {
        switch change {
        case .createTable: StatementCost(blocked: .nothing, work: .definition)
        case .dropTable: StatementCost(blocked: .everything, work: nil)
        case .renameTable, .dropColumn, .renameColumn, .dropIndex, .dropForeignKey, .dropKey, .dropCheck, .renameConstraint:
            StatementCost(blocked: .everything, work: .definition)
        case .addKey, .addCheck: StatementCost(blocked: .everything, work: .readsRows)
        case .addColumn(_, let column): StatementCost(blocked: .everything, work: postgresWork(adding: column))
        case .alterColumn(_, let old, let new): StatementCost(blocked: .everything, work: postgresWork(from: old, to: new))
        case .createIndex, .addForeignKey: StatementCost(blocked: .writes, work: .readsRows)
        case .renameIndex: StatementCost(blocked: .nothing, work: .definition)
        case .rebuildTable: .unknown
        }
    }

    /// A volatile default is worked out for every row, a constant one is
    /// kept in the catalog. Nil for a call that is not known to be either,
    /// and for a type that can be a domain with a check.
    private static func postgresWork(adding column: ColumnSpec) -> StatementCost.Work? {
        let words = CatalogToken.all(in: column.type, readsArrays: true).map { $0.name.uppercased() }
        if ColumnTypeRules.isSerial(column.type) || words.contains("STORED") || words.contains("IDENTITY") { return .writesRows }
        guard ColumnTypeRules.isBuiltIn(column.type) else { return nil }
        guard let value = column.defaultValue, value.contains("(") else { return .definition }
        return value.lowercased() == "now()" ? .definition : nil
    }

    private static func postgresWork(from old: ColumnSpec, to new: ColumnSpec) -> StatementCost.Work? {
        if old.type != new.type {
            let keepsValues = ColumnTypeRules.isWidening(from: old.type, to: new.type)
            if !keepsValues || ColumnTypeRules.isWiderInteger(new.type, than: old.type) {
                // `text` becomes `varchar` without a rewrite, as other pairs
                // of the server's own may.
                let isText = ColumnTypeRules.isCharacterType(old.type) && ColumnTypeRules.isCharacterType(new.type)
                return isText && !new.type.contains("(") ? nil : .writesRows
            }
        }
        return old.isNullable && !new.isNullable ? .readsRows : .definition
    }

    // MARK: MySQL and MariaDB

    /// https://dev.mysql.com/doc/refman/8.4/en/innodb-online-ddl-operations.html,
    /// the same in the manuals of 8.0 and 26.10. Without an ALGORITHM clause
    /// the server takes the cheapest way there is.
    private func mysql(_ change: SchemaChange) -> StatementCost {
        switch change {
        case .createTable, .renameTable, .renameColumn, .dropIndex, .renameIndex, .dropForeignKey:
            return StatementCost(blocked: .nothing, work: .definition)
        case .dropTable: return StatementCost(blocked: .everything, work: nil)
        // Noted in the definition alone, or the table is written again: with
        // a full-text index, in the compressed row format, and once it has
        // had too many such changes.
        case .addColumn(_, let column):
            return Self.isPlain(column) ? StatementCost(blocked: .nothing, work: nil) : .unknown
        case .dropColumn:
            return StatementCost(blocked: .nothing, work: isAtLeast(8, 0, 29) ? nil : .writesRows)
        case .alterColumn(_, let old, let new):
            return Self.innoDB(from: old, to: new, copying: .writes)
        case .createIndex: return StatementCost(blocked: .nothing, work: .readsRows)
        // In place only with `foreign_key_checks` off, and it is on unless
        // somebody turned it off.
        case .addForeignKey: return StatementCost(blocked: .writes, work: .writesRows)
        case .addKey(_, let key): return StatementCost(blocked: .nothing, work: key.isPrimary ? .writesRows : .readsRows)
        case .dropKey(_, let key):
            return key.isPrimary ? StatementCost(blocked: .writes, work: .writesRows) : StatementCost(blocked: .nothing, work: .definition)
        // The page has no line on checks.
        case .addCheck, .dropCheck, .renameConstraint, .rebuildTable: return .unknown
        }
    }

    /// https://mariadb.com/docs/server/server-usage/storage-engines/innodb/innodb-online-ddl/innodb-online-ddl-operations-with-the-inplace-alter-algorithm.
    /// From 11.2 on a copy can let others write, with exceptions
    /// (https://mariadb.com/docs/server/reference/sql-statements/data-definition/alter/alter-table/online-schema-change),
    /// so there it is not known.
    private func mariadb(_ change: SchemaChange) -> StatementCost {
        let copying: StatementCost.Blocked? = isAtLeast(11, 2) ? nil : .writes
        switch change {
        case .createTable, .renameColumn, .dropIndex, .dropForeignKey: return StatementCost(blocked: .nothing, work: .definition)
        case .dropTable: return StatementCost(blocked: .everything, work: nil)
        case .renameTable: return StatementCost(blocked: .everything, work: .definition)
        case .renameIndex: return .unknown
        // Written again in place, or only noted, by the shape of the table.
        case .addColumn, .dropColumn: return StatementCost(blocked: .nothing, work: nil)
        case .alterColumn(_, let old, let new): return Self.innoDB(from: old, to: new, copying: copying)
        case .createIndex: return StatementCost(blocked: .nothing, work: .readsRows)
        case .addForeignKey: return StatementCost(blocked: copying, work: .writesRows)
        case .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint, .rebuildTable: return .unknown
        }
    }

    /// - Parameter copying: what a copy of the whole table blocks.
    private static func innoDB(from old: ColumnSpec, to new: ColumnSpec, copying: StatementCost.Blocked?) -> StatementCost {
        if old.type != new.type {
            guard let isLonger = ColumnTypeRules.isLongerInPlace(from: old.type, to: new.type) else { return .unknown }
            guard isLonger else { return StatementCost(blocked: copying, work: .writesRows) }
        }
        guard old.isNullable != new.isNullable else { return StatementCost(blocked: .nothing, work: .definition) }
        // A column that is to refuse NULL is changed in place only in strict
        // mode, and what the server does without it is not documented.
        return StatementCost(blocked: new.isNullable ? .nothing : nil, work: .writesRows)
    }

    /// Not a generated or an automatically numbered column, which are typed
    /// as part of the type.
    private static func isPlain(_ column: ColumnSpec) -> Bool {
        let words = Set(CatalogToken.all(in: column.type).map { $0.name.uppercased() })
        return words.isDisjoint(with: ["GENERATED", "AS", "STORED", "PERSISTENT", "AUTO_INCREMENT", "PRIMARY", "UNIQUE", "CHECK", "REFERENCES"])
    }

    // MARK: SQL Server

    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql
    /// and, for indexes, the ONLINE argument in
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/create-index-transact-sql.
    /// The page on `sp_rename` says nothing about locks.
    private static func sqlServer(_ change: SchemaChange, in sql: String) -> StatementCost {
        switch change {
        case .createTable: StatementCost(blocked: .nothing, work: .definition)
        case .renameTable, .renameColumn, .renameIndex, .renameConstraint, .rebuildTable: .unknown
        case .dropForeignKey, .dropCheck: StatementCost(blocked: .everything, work: .definition)
        // A clustered index leaves its rows to be written elsewhere.
        case .dropTable, .dropIndex, .dropKey: StatementCost(blocked: .everything, work: nil)
        // A clustered key has the rows written in its order, and the server
        // chooses the form when the statement does not.
        case .addKey(_, let key): StatementCost(blocked: .everything, work: key.isClustered == false ? .readsRows : nil)
        // Whether every row is changed depends on the edition and the types.
        case .addColumn(_, let column): StatementCost(blocked: .everything, work: column.isNullable ? .definition : nil)
        case .dropColumn: StatementCost(blocked: .everything, work: nil)
        // The default is taken off and put back in statements of its own.
        case .alterColumn: StatementCost(blocked: .everything, work: sql.contains(" ALTER COLUMN ") ? nil : .definition)
        case .createIndex: StatementCost(blocked: .writes, work: .readsRows)
        case .addForeignKey, .addCheck: StatementCost(blocked: .everything, work: .readsRows)
        }
    }

    // MARK: SQLite

    /// https://www.sqlite.org/lang_altertable.html. A file has one writer at
    /// a time. With a write-ahead log the readers go on
    /// (https://www.sqlite.org/wal.html), in the other modes the file is
    /// taken from them too while it is written
    /// (https://www.sqlite.org/lockingv3.html).
    private static func sqlite(_ change: SchemaChange, in sql: String, journal: String?) -> StatementCost {
        let blocked: StatementCost.Blocked? = switch journal {
        case nil: nil
        case "wal": .writes
        default: .everything
        }
        let work: StatementCost.Work? = switch change {
        case .createTable, .renameTable, .addColumn, .renameColumn, .dropIndex, .renameIndex: .definition
        case .dropColumn: .writesRows
        case .createIndex: .readsRows
        // Refusing NULL is a check of every row, and taking it changes the
        // text of the table alone.
        case .alterColumn(_, _, let new): new.isNullable ? .definition : .readsRows
        case .rebuildTable: rebuildWork(sql)
        case .dropTable, .addForeignKey, .dropForeignKey, .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint: nil
        }
        return StatementCost(blocked: blocked, work: work)
    }

    /// Of one of the statements that copy a table and replace it.
    private static func rebuildWork(_ sql: String) -> StatementCost.Work? {
        if sql.hasPrefix(TableRebuild.copies) { return .writesRows }
        if sql.hasPrefix("CREATE INDEX") || sql.hasPrefix("CREATE UNIQUE INDEX") { return .readsRows }
        // The pages of the old table are put on the list of free ones.
        return sql.hasPrefix("DROP TABLE") ? nil : .definition
    }
}

/// What the tables and columns of a list of changes are called before it. In
/// a plan everything after the renames uses the final names.
struct NamesBefore {
    private var tables: [TableRef: TableRef] = [:]
    private var created: Set<TableRef> = []
    private var removed: Set<TableRef> = []
    /// Tables, by their new names, that lose their primary key only after the
    /// renames, as on MySQL.
    private var losingKeyLater: Set<TableRef> = []
    private var columns: [TableRef: [String: String]] = [:]
    /// Columns that the same list adds or gives another type.
    private var changed: [TableRef: Set<String>] = [:]
    /// Those of them that hold NULL in every row that is there.
    private var empty: [TableRef: Set<String>] = [:]

    init(_ changes: [SchemaChange]) {
        for change in changes {
            switch change {
            case .createTable(let table, _): created.insert(table)
            case .dropTable(let table, _): removed.insert(table)
            case .renameTable(let table, let name): tables[TableRef(database: table.database, name: name)] = table
            // Each column is renamed once, from the name it has now, also when
            // two swap their names.
            case .renameColumn(let table, let from, let to): columns[table, default: [:]][to] = from
            case .addColumn(let table, let column):
                changed[table, default: []].insert(column.name)
                if column.isNullable, column.defaultValue == nil, !SchemaServer.givesValues(column.type) {
                    empty[table, default: []].insert(column.name)
                }
            case .alterColumn(let table, let old, let new):
                if old.name != new.name { columns[table, default: [:]][new.name] = old.name }
                if old.type != new.type { changed[table, default: []].insert(new.name) }
            case .dropKey(let table, _): if tables[table] != nil { losingKeyLater.insert(table) }
            case .dropColumn, .createIndex, .dropIndex, .renameIndex, .addForeignKey, .dropForeignKey, .addKey,
                 .addCheck, .dropCheck, .renameConstraint, .rebuildTable: break
            }
        }
        // A copy is made before the renames and named by what is there then.
        for case .rebuildTable(let before, let rebuild) in changes {
            let table = tables.first { $0.value == before }?.key ?? before
            for case .alterColumn(_, let old, let new) in rebuild.changes where old.type != new.type {
                let name = columns[table]?.first { $0.value == new.name }?.key ?? new.name
                changed[table, default: []].insert(name)
            }
        }
    }

    /// For what the copies of tables themselves do, which run while every
    /// table and column still has its old name.
    static func copying(_ changes: [SchemaChange]) -> NamesBefore {
        NamesBefore(changes.flatMap { change -> [SchemaChange] in
            if case .rebuildTable(_, let rebuild) = change { rebuild.changes } else { [] }
        })
    }

    /// Nil for a table that is not there before.
    func table(_ table: TableRef) -> TableRef? { created.contains(table) ? nil : tables[table] ?? table }

    /// The table a change is about. What is removed or copied goes before the
    /// tables are renamed or made, so its name can be one that another table
    /// takes.
    func table(of change: SchemaChange) -> TableRef? {
        switch change {
        case .dropKey(let table, _) where losingKeyLater.contains(table): break
        case .renameTable, .dropTable, .dropColumn, .dropIndex, .dropForeignKey, .dropKey, .dropCheck, .rebuildTable:
            if removed.contains(change.table) || tables.values.contains(change.table) { return change.table }
        case .createTable, .addColumn, .renameColumn, .alterColumn, .createIndex, .renameIndex, .addForeignKey, .addKey, .addCheck,
             .renameConstraint:
            break
        }
        return table(change.table)
    }

    /// The table that a key of `change` refers to. Keys are dropped before the
    /// tables are renamed and added after it.
    func referenced(_ other: TableRef, by change: SchemaChange) -> TableRef {
        if case .addForeignKey = change { return table(other) ?? other }
        return other
    }

    /// Nil for a column that is not there before, or holds other values than
    /// it will.
    func column(_ name: String, of table: TableRef) -> String? {
        if changed[table]?.contains(name) == true { return nil }
        return renames(of: table)[name] ?? name
    }

    /// Whether a new column holds NULL in every row that is there.
    func isEmpty(_ column: String, of table: TableRef) -> Bool { empty[table]?.contains(column) == true }

    /// Whether a column is renamed, added or gets another type.
    func changesColumns(of table: TableRef) -> Bool { !(columns[table] ?? [:]).isEmpty || !(changed[table] ?? []).isEmpty }

    /// The names that columns have now, by the ones they get.
    func renames(of table: TableRef) -> [String: String] { columns[table] ?? [:] }
}
