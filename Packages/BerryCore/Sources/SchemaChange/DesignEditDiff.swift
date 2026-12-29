import BerryDriverKit
import Foundation

/// Compares a table's design with an edited copy of it and lists the schema
/// changes between the two.
///
/// Columns, indexes and foreign keys are matched by `id`, which an edit
/// keeps. Matched by name, a renamed column would read as one column removed
/// and another added, and its values would be deleted.
public enum DesignEditDiff {
    /// `driver` decides which edits are blocked: libSQL adds no foreign key
    /// to an existing table, for example.
    public static func plan(original: TableDesign, edited: TableDesign, driver: DriverID) -> SchemaChangePlan {
        var edited = edited
        edited.id = original.id
        return plan(original: SchemaDesign(tables: [original]), edited: SchemaDesign(tables: [edited]), driver: driver)
    }

    /// Drops run first and by the names the tables have now, so a column or
    /// an index can take the name of one the same edit removes. Foreign keys
    /// go before the indexes and columns they use, and are added last.
    /// Indexes go before columns, because SQL Server refuses to drop a column
    /// an index uses
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql),
    /// and are renamed after them, because on PostgreSQL an index removed
    /// with its column keeps its name until the column is gone. Everything
    /// after the renames uses the final names.
    ///
    /// Tables are removed once no key refers to them, and before the indexes
    /// and columns that their own keys may need.
    ///
    /// The tables that SQLite copies come before all of that, since the copy is
    /// written from the text the table has now.
    public static func plan(original: SchemaDesign, edited: SchemaDesign, driver: DriverID) -> SchemaChangePlan {
        let (parts, renames) = compare(original, with: edited, driver: driver)
        func all(_ step: KeyPath<TableChanges, [SchemaChange]>) -> [SchemaChange] { parts.flatMap { $0[keyPath: step] } }
        var changes = all(\.rebuilt)
        changes += all(\.droppedKeys) + all(\.droppedTables) + all(\.droppedIndexes) + all(\.droppedColumns)
        changes += renames + all(\.renamedParts) + all(\.alteredColumns)
        changes += all(\.created) + all(\.addedColumns) + all(\.createdIndexes) + all(\.addedKeys)
        return SchemaChangePlan(
            changes: changes, blocked: parts.flatMap(\.blocked),
            rebuiltIndexes: parts.reduce(into: Set<String>()) { $0.formUnion($1.rebuiltIndexes) },
            convertedColumns: parts.reduce(into: Set<String>()) { $0.formUnion($1.convertedColumns) },
            columnUses: parts.flatMap(\.columnUses)
        )
    }

    /// The blocked edits of `plan`, by the id of the table each belongs to.
    public static func blocked(original: SchemaDesign, edited: SchemaDesign, driver: DriverID) -> [UUID: [BlockedEdit]] {
        var blocked: [UUID: [BlockedEdit]] = [:]
        for part in compare(original, with: edited, driver: driver).parts where !part.blocked.isEmpty {
            blocked[part.table, default: []] += part.blocked
        }
        return blocked
    }

    /// The changes of each table, and the new names of tables, which depend on
    /// each other.
    private static func compare(
        _ original: SchemaDesign, with edited: SchemaDesign, driver: DriverID
    ) -> (parts: [TableChanges], renames: [SchemaChange]) {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let dropped = original.tables.filter { edited.dropped.contains($0.id) }
        let tables = edited.tables.filter { !edited.dropped.contains($0.id) }
        guard driver.schemaChangeEmitter != nil else {
            let changed: [TableDesign] = tables.filter { $0 != originals[$0.id] } + dropped
            let parts: [TableChanges] = changed.map { table in
                let name = (originals[table.id] ?? table).name
                return TableChanges(table: table.id, blocked: [BlockedEdit(subject: .table, name: name, reason: .unsupportedEngine)])
            }
            return (parts, [])
        }
        let names = DesignNames(original: original, edited: edited)
        let existing = tables.compactMap { table in originals[table.id].map { ($0, table) } }
        var parts = existing.map { before, table in
            var comparison = Comparison(original: before, edited: table, driver: driver, names: names)
            return comparison.changes()
        }
        parts += removals(of: dropped, driver: driver)
        let new = tables.filter { originals[$0.id] == nil }
        parts += creations(of: new, beside: Set(existing.map { $1.plainRef }), driver: driver, names: names)
        // SQLite copies a table with the check of the keys switched off, and
        // would then remove one whose rows are still referred to.
        if parts.contains(where: { !$0.rebuilt.isEmpty }) {
            for place in parts.indices where !parts[place].droppedTables.isEmpty {
                let name = originals[parts[place].table]?.name ?? ""
                parts[place].blocked.append(BlockedEdit(subject: .table, name: name, reason: .removedBesideCopy))
            }
        }
        let renames = tableRenames(existing.filter { !$1.name.isBlank && $0.name != $1.name })
        return (parts + renames.blocked, renames.changes)
    }

    /// The referring table goes before the one it refers to, and a key that
    /// closes a circle before both: a server refuses to drop a table that a key
    /// of another one refers to
    /// (https://www.postgresql.org/docs/current/sql-droptable.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-table-transact-sql,
    /// https://dev.mysql.com/doc/refman/8.4/en/create-table-foreign-keys.html).
    /// SQLite has no statement that drops a key.
    private static func removals(of tables: [TableDesign], driver: DriverID) -> [TableChanges] {
        func parent(of key: ForeignKeyDesign, in table: TableDesign) -> TableRef {
            TableRef(database: key.referencedSchema ?? table.database, name: key.referencedTable)
        }
        var needs: [TableRef: Set<TableRef>] = [:]
        for table in tables {
            needs[table.plainRef] = Set(table.foreignKeys.map { parent(of: $0, in: table) }).subtracting([table.plainRef])
        }
        var gone: Set<TableRef> = []
        return DependencyOrder.sorted(tables, by: \.plainRef, needs: needs).reversed().map { table in
            var part = TableChanges(table: table.id)
            let early = table.foreignKeys.filter { driver.changesForeignKeys && gone.contains(parent(of: $0, in: table)) }
            for key in early {
                if key.isUnread {
                    part.blocked.append(BlockedEdit(subject: .foreignKey(key.id), name: key.title, reason: .foreignKeyUnread))
                } else {
                    part.droppedKeys.append(.dropForeignKey(table.plainRef, ForeignKeySpec(key)))
                }
            }
            gone.insert(table.plainRef)
            // Without the keys that went before it, or its inverse would add
            // them twice.
            let own = table.foreignKeys.filter { key in !early.contains { $0.id == key.id } }
            var spec = TableSpec(of: table, columns: table.columns)
            spec.foreignKeys = own.map { ForeignKeySpec($0) }
            part.droppedTables = [.dropTable(table.plainRef, spec)]
            return part
        }
    }

    private static func tableRenames(
        _ tables: [(before: TableDesign, after: TableDesign)]
    ) -> (changes: [SchemaChange], blocked: [TableChanges]) {
        // Two schemas can hold tables of one name, and a move between them
        // is blocked.
        let byDatabase = Dictionary(grouping: tables, by: { $0.before.database ?? "" })
        var changes: [SchemaChange] = []
        var blocked: [TableChanges] = []
        for database in byDatabase.keys.sorted() {
            let renames = (byDatabase[database] ?? []).map { Rename(id: $0.before.id, from: $0.before.name, to: $0.after.name) }
            let (ordered, cyclic) = Rename.runnable(renames)
            let schema = byDatabase[database]?.first?.before.database
            changes += ordered.map { .renameTable(TableRef(database: schema, name: $0.from), to: $0.to) }
            if let first = cyclic.first {
                let edit = BlockedEdit(subject: .table, name: first.from, reason: .renameCycle(cyclic.map(\.from)))
                blocked.append(TableChanges(table: first.id, blocked: [edit]))
            }
        }
        return (changes, blocked)
    }

    // MARK: New tables

    /// Each table after the ones it refers to. A key that has to wait for
    /// something is added after every table and index is there: one that
    /// closes a circle, one to a table that the same design changes, and one
    /// to columns that are not the primary key, which need their index first.
    /// SQLite asks for nothing of that and adds no key to a table that exists
    /// (https://www.sqlite.org/foreignkeys.html#fk_schemacommands), so there
    /// each key stays in its CREATE TABLE.
    private static func creations(
        of tables: [TableDesign], beside existing: Set<TableRef>, driver: DriverID, names: DesignNames
    ) -> [TableChanges] {
        let keepsKeys = !driver.changesForeignKeys
        let byRef = Dictionary(tables.map { ($0.plainRef, $0) }, uniquingKeysWith: { first, _ in first })
        func parent(of key: ForeignKeyDesign, in table: TableDesign) -> TableRef {
            let schema = key.referencedSchema ?? table.database
            return TableRef(database: schema, name: names.after(key.referencedTable, in: schema, isKept: false))
        }
        var needs: [TableRef: Set<TableRef>] = [:]
        for table in tables {
            needs[table.plainRef] = Set(table.foreignKeys.map { parent(of: $0, in: table) }).subtracting([table.plainRef])
        }
        var done: Set<TableRef> = []
        return DependencyOrder.sorted(tables, by: \.plainRef, needs: needs).compactMap { table in
            var part = TableChanges(table: table.id)
            part.blocked = table.unfinishedRows
            let columns = table.columns.filter { !$0.name.isBlank }
            guard !columns.isEmpty else { return nil }
            done.insert(table.plainRef)
            var spec = TableSpec(of: table, columns: columns)
            for key in table.foreignKeys where key.isComplete {
                if names.isDropped(key.referencedTable, in: key.referencedSchema ?? table.database, isKept: false) {
                    let reason = BlockedEdit.Reason.referencesDroppedTable(key.referencedTable)
                    part.blocked.append(BlockedEdit(subject: .foreignKey(key.id), name: key.title, reason: reason))
                    continue
                }
                let target = parent(of: key, in: table)
                let parents = key.pairs.map { names.column($0.referencedColumn, of: target, isKept: false) }
                if let removed = parents.first(where: \.isRemoved) {
                    let reason = BlockedEdit.Reason.usesRemovedColumn(removed.name)
                    part.blocked.append(BlockedEdit(subject: .foreignKey(key.id), name: key.title, reason: reason))
                    continue
                }
                var keySpec = ForeignKeySpec(key)
                keySpec.referencedTable = target.name
                keySpec.pairs = zip(key.pairs, parents).map { .init(column: $0.column, referencedColumn: $1.name) }
                let primaryKey = byRef[target].map { Set($0.columns.filter(\.isPrimaryKey).map(\.name)) }
                let isReady: Bool
                if let primaryKey {
                    let referenced = Set(parents.map(\.name))
                    isReady = done.contains(target) && primaryKey == referenced
                } else {
                    isReady = !existing.contains(target)
                }
                if keepsKeys || isReady {
                    spec.foreignKeys.append(keySpec)
                } else {
                    part.addedKeys.append(.addForeignKey(table.ref, keySpec))
                }
            }
            part.created.append(.createTable(table.ref, spec))
            let indexes = table.indexes.filter { $0.isComplete && $0.constraint == nil }
            part.createdIndexes = indexes.map { .createIndex(table.ref, IndexSpec($0)) }
            return part
        }
    }
}

private struct Rename {
    let id: UUID
    let from: String
    let to: String

    private var takesOwnName: Bool { from.lowercased() == to.lowercased() }

    /// `renames` in an order where each new name is free by the time it is
    /// taken, and those that wait for each other.
    static func runnable(_ renames: [Rename]) -> (ordered: [Rename], cyclic: [Rename]) {
        var ordered: [Rename] = []
        var pending = renames
        while !pending.isEmpty {
            let taken = Set(pending.map { $0.from.lowercased() })
            let ready = pending.filter { $0.takesOwnName || !taken.contains($0.to.lowercased()) }
            if ready.isEmpty { break }
            ordered += ready
            let done = Set(ready.map(\.id))
            pending.removeAll { done.contains($0.id) }
        }
        return (ordered, pending)
    }
}

private struct Comparison {
    private enum ColumnReference: Hashable {
        case column(UUID)
        case removed(String)
        /// A name neither design has as a column.
        case unknown(String)
    }

    let original: TableDesign
    let edited: TableDesign
    let driver: DriverID
    private let names: DesignNames
    /// The table by the name it has, and by the one it gets.
    private let table: TableRef
    private let renamedTable: TableRef
    private let originalNames: ColumnNames
    private let editedNames: ColumnNames
    /// Names once every change has run. A column whose name was cleared
    /// keeps the one it had.
    private let finalNames: [UUID: String]
    private var blocked: [BlockedEdit] = []
    private var converted: Set<String> = []
    /// Takes the edits that SQLite has no statement for. Nil on every other
    /// engine and for a table that cannot be copied.
    private var rebuild: SQLiteRebuild?

    init(original: TableDesign, edited: TableDesign, driver: DriverID, names: DesignNames) {
        self.names = names
        self.original = original
        self.edited = edited
        self.driver = driver
        table = original.plainRef
        renamedTable = TableRef(database: original.database, name: edited.name.isBlank ? original.name : edited.name)
        originalNames = ColumnNames(original.columns)
        editedNames = ColumnNames(edited.columns)
        var namesByID = editedNames.byID
        for (id, name) in originalNames.byID where namesByID[id]?.isBlank == true { namesByID[id] = name }
        finalNames = namesByID
        rebuild = driver == .sqlite ? SQLiteRebuild(original) : nil
    }

    mutating func changes() -> TableChanges {
        if edited.database != original.database || edited.name.isBlank {
            block(.table, original.name, .tableMoved)
        } else if edited.name != original.name, driver == .libsql {
            block(.table, original.name, .tableRenamed)
        }
        let columns = compareColumns()
        let indexes = compareIndexes()
        let keys = compareForeignKeys()
        let primaryKey = constraints.primaryKey()
        let checks = constraints.checks()
        blocked += primaryKey.blocked + checks.blocked
        var copy = rebuild
        copy?.changePrimaryKey(to: edited)
        let copied = copy?.finish(renamed: renamedTable) ?? (rebuilt: [], altered: [])
        rebuild = copy
        blocked += copy?.blocked ?? []
        converted.formUnion(copy?.converted ?? [])
        // MySQL drops and adds the primary key in one statement, or the table
        // would be without one when the server refuses the new one.
        let isOneStatement = driver == .mysql && !primaryKey.added.isEmpty
        return TableChanges(
            table: original.id, rebuilt: copied.rebuilt, droppedKeys: keys.dropped + checks.dropped,
            droppedIndexes: indexes.dropped + (isOneStatement ? [] : primaryKey.dropped),
            droppedColumns: columns.dropped, renamedParts: indexes.renamed + columns.renamed + primaryKey.renamed + checks.renamed,
            alteredColumns: columns.altered + copied.altered, addedColumns: columns.added,
            createdIndexes: (isOneStatement ? primaryKey.dropped : []) + primaryKey.added + indexes.created + checks.added,
            addedKeys: keys.added, blocked: blocked, rebuiltIndexes: indexes.rebuilt, convertedColumns: converted,
            columnUses: usesOfRemovedColumns(besides: indexes.dropped + primaryKey.dropped + checks.dropped)
        )
    }

    private var constraints: ConstraintComparison {
        ConstraintComparison(
            original: original, edited: edited, driver: driver, table: table, renamedTable: renamedTable, finalNames: finalNames
        )
    }

    /// Whether the flags of the columns can become another primary key.
    private var changesPrimaryKey: Bool { original.keys != nil && driver.changesConstraints }
    private var primaryKeyObstacle: BlockedEdit.Reason {
        driver.changesConstraints ? .keyUnread : rebuildObstacle ?? .primaryKeyChanged
    }
    /// Why the table cannot be copied, where that is how it would change.
    private var rebuildObstacle: BlockedEdit.Reason? { driver == .sqlite ? original.rebuildSource?.obstacle?.reason : nil }

    private mutating func block(_ subject: BlockedEdit.Subject, _ name: String, _ reason: BlockedEdit.Reason) {
        blocked.append(BlockedEdit(subject: subject, name: name, reason: reason))
    }

    // MARK: Columns

    private mutating func compareColumns() -> (
        dropped: [SchemaChange], renamed: [SchemaChange], altered: [SchemaChange], added: [SchemaChange]
    ) {
        let originals = Dictionary(original.columns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var added: [SchemaChange] = []
        var altered: [SchemaChange] = []
        var renames: [Rename] = []
        for column in edited.columns {
            let subject = BlockedEdit.Subject.column(column.id)
            guard let before = originals[column.id] else {
                if column.name.isBlank {
                    block(subject, "", .incomplete)
                } else if column.isPrimaryKey, !changesPrimaryKey {
                    block(subject, column.name, rebuild == nil ? primaryKeyObstacle : .usesNewColumn(column.name))
                } else {
                    // The key is a change of its own.
                    var spec = ColumnSpec(column)
                    if spec.isPrimaryKey { (spec.isPrimaryKey, spec.isNullable) = (false, false) }
                    added.append(.addColumn(renamedTable, spec))
                }
                continue
            }
            if column.name.isBlank {
                block(subject, before.name, .incomplete)
            }
            let change = alteration(from: before, to: column)
            // Its own statement renames the column as well.
            let isRenamedWithIt = driver == .mysql && change != nil
            if let change { altered.append(change) }
            if !column.name.isBlank, column.name != before.name, !isRenamedWithIt {
                renames.append(Rename(id: column.id, from: before.name, to: column.name))
            }
            if column.isPrimaryKey != before.isPrimaryKey, !changesPrimaryKey, rebuild == nil {
                block(subject, before.name, primaryKeyObstacle)
            }
        }
        // A generated column goes before those it is computed from, which the
        // server keeps as long as it is there.
        let removed = original.columns.filter { editedNames.byID[$0.id] == nil }
        // Another obstacle can stand before that of a computed one.
        func isComputed(_ column: ColumnDesign) -> Bool {
            column.definition?.obstacle == .generated || column.definition?.text?.has(.generated) == true
        }
        let computed = removed.filter(isComputed)
        let others = removed.filter { !isComputed($0) }
        var dropped: [SchemaChange] = []
        for column in Array(computed.reversed()) + others {
            let spec = ColumnSpec(column)
            if let holder = whatKeeps(spec) {
                block(.column(column.id), column.name, .columnKept(by: holder))
            } else {
                dropped.append(.dropColumn(table, spec))
            }
        }

        var (ordered, cyclic) = Rename.runnable(renames)
        if driver == .mysql {
            // One ALTER TABLE can swap names
            // (https://dev.mysql.com/doc/refman/8.4/en/alter-table.html).
            ordered += cyclic
        } else if let first = cyclic.first {
            block(.column(first.id), first.from, .renameCycle(cyclic.map(\.from)))
        }
        return (dropped, ordered.map { .renameColumn(renamedTable, from: $0.from, to: $0.to) }, altered, added)
    }

    /// What SQL Server does not remove a column with and no statement here
    /// takes off it: a default without a name to drop it by, or a default or
    /// a rule that is an object of its own
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    private func whatKeeps(_ column: ColumnSpec) -> String? {
        guard driver == .sqlserver else { return nil }
        if case .attribute(let name) = column.definition?.obstacle, name.hasPrefix("sp_bind") { return name }
        let isNamed = column.definition?.defaultConstraint != nil
        return column.defaultValue != nil && !isNamed ? "DEFAULT" : nil
    }

    /// The change of a column's type, NULL rule and default, or nil when they
    /// are the same or the change is blocked.
    private mutating func alteration(from before: ColumnDesign, to column: ColumnDesign) -> SchemaChange? {
        var old = ColumnSpec(before)
        var new = ColumnSpec(column)
        // No engine takes NULL in a primary key, and SQL Server refuses the
        // key for a column that allows it. SQLite takes one unless the column
        // says NOT NULL, and then finds no row by it
        // (https://www.sqlite.org/lang_createtable.html#primkeyconst).
        if column.isPrimaryKey, !before.isPrimaryKey, changesPrimaryKey || rebuild != nil { new.isNullable = false }
        let isRetyped = old.type != new.type
        // The designer keeps what was read. A script can ask for another
        // collation or comment.
        let isRedefined = new.definition != nil && old.definition != new.definition
        guard isRetyped || old.isNullable != new.isNullable || old.defaultValue != new.defaultValue || isRedefined else { return nil }
        let subject = BlockedEdit.Subject.column(column.id)
        if rebuild != nil {
            if new.type.isBlank, isRetyped { block(subject, before.name, .typeMissing) }
            guard !new.name.isBlank, !new.type.isBlank || !isRetyped else { return nil }
            let finalName = new.name
            new.name = old.name
            rebuild?.columns.append(.init(subject: subject, old: old, new: new, finalName: finalName))
            return nil
        }
        if let obstacle = rebuildObstacle {
            block(subject, before.name, obstacle)
            return nil
        }
        if driver == .sqlite || driver == .libsql {
            if isRetyped { block(subject, before.name, .typeChanged) }
            if old.isNullable != new.isNullable { block(subject, before.name, .nullabilityChanged) }
            if old.defaultValue != new.defaultValue { block(subject, before.name, .defaultChanged) }
            return nil
        }
        if let reason = obstacle(from: old, to: new) {
            block(subject, before.name, reason)
            return nil
        }
        guard !new.name.isBlank else { return nil }
        // The rename has run by then.
        if driver != .mysql { old.name = new.name }
        let keepsValues = driver == .postgres && ColumnTypeRules.isWidening(from: old.type, to: new.type)
        // PostgreSQL and SQL Server refuse NOT NULL while there is a NULL.
        // MySQL does so only in strict mode, and stores 0 or '' otherwise
        // (https://dev.mysql.com/doc/refman/8.4/en/sql-mode.html#sql-mode-strict).
        let replacesNull = driver == .mysql && old.isNullable && !new.isNullable
        if (isRetyped && !keepsValues) || replacesNull { converted.insert(new.name) }
        return .alterColumn(renamedTable, from: old, to: new)
    }

    private func obstacle(from old: ColumnSpec, to new: ColumnSpec) -> BlockedEdit.Reason? {
        guard let definition = old.definition else { return .columnUnreadable }
        switch definition.obstacle {
        // The text of the column goes back with its expression in it.
        case .generated where Self.differOnlyInComment(old, new): break
        case .generated: return .columnIsGenerated
        case .unreadable: return .columnUnreadable
        case .attribute(let name): return .columnHas(name)
        case nil: break
        }
        if new.type.isBlank { return .typeMissing }
        // MariaDB does not write whether a generated column takes NULL.
        let isUnsaid = definition.obstacle == .generated && definition.text?.has(.null) != true
        if definition.timestampsAreImplicit, ColumnTypeRules.base(new.type) == "timestamp",
           isUnsaid || (!new.isNullable && new.defaultValue == nil) {
            return .columnHas("explicit_defaults_for_timestamp = OFF")
        }
        // MariaDB writes the check of a column into it, and RENAME COLUMN
        // follows the name there while CHANGE takes the text as it is.
        let checks = (definition.text?.clauses ?? []).filter { $0.kind == .other("CHECK") }
        let namesItself = checks.contains { check in
            CatalogToken.all(in: check.text, readsBackslashes: true).contains { $0.name.lowercased() == old.name.lowercased() }
        }
        return old.name != new.name && namesItself ? .checkNamesColumn : nil
    }

    /// False where the text has no expression, as for the period of a table
    /// that MariaDB keeps the history of. With a backslash outside of the
    /// comment, in the expression or in a check, it is not known here whether
    /// the session reads it as the server wrote it, so that is false as well.
    private static func differOnlyInComment(_ old: ColumnSpec, _ new: ColumnSpec) -> Bool {
        func rest(_ column: ColumnSpec) -> ColumnSpec {
            var column = column
            column.definition?.text?.set(.other("COMMENT"), to: nil)
            return column
        }
        let bare = rest(old)
        guard let text = bare.definition?.text, text.generation != nil, !text.definition.contains("\\") else { return false }
        return bare == rest(new)
    }

    // MARK: What uses a removed column

    /// Without what a statement of the plan removes or a blocked edit names.
    private func usesOfRemovedColumns(besides dropped: [SchemaChange]) -> [RemovedColumnUses] {
        let removed = original.columns.map(\.name).filter(isRemoved)
        guard let dependents = original.dependents else {
            return removed.map { RemovedColumnUses(table: table, column: $0, dependents: nil) }
        }
        var settled: Set<String> = []
        var settledChecks: Set<String> = []
        for change in dropped {
            switch change {
            case .dropIndex(_, let index): settled.insert(index.name)
            case .dropKey(_, let key): settled.insert(key.name ?? "PRIMARY")
            case .dropCheck(_, let check): settledChecks.insert(check.name ?? "")
            default: break
            }
        }
        for edit in blocked {
            if case .index = edit.subject, case .usesRemovedColumn = edit.reason { settled.insert(edit.name) }
        }
        return removed.compactMap { column in
            var uses: [ColumnDependent] = []
            for var use in dependents where use.column == column {
                let isSettled = switch use.kind {
                case _ where use.table != nil: false
                case .index, .uniqueIndex: settled.contains(use.name)
                case .generatedColumn: removed.contains(use.name)
                case .constraint: settledChecks.contains(use.name)
                case .statistics, .other: false
                }
                guard !isSettled else { continue }
                use.outcome = outcome(of: use)
                if let all = use.columns, all.allSatisfy(isRemoved) { use.losesRule = false }
                uses.append(use)
            }
            return uses.isEmpty ? nil : RemovedColumnUses(table: table, column: column, dependents: uses)
        }
    }

    /// PostgreSQL drops indexes and constraints with a column
    /// (https://www.postgresql.org/docs/current/sql-altertable.html). MariaDB
    /// does so with a check once the column it is written at, or else every
    /// column it uses, is removed, and one ALTER TABLE removes all that this
    /// plan removes (`MySQLIntrospector.settled` answers for MySQL). Otherwise
    /// the server refuses, as do SQLite
    /// (https://www.sqlite.org/lang_altertable.html#altertabdropcol) and SQL
    /// Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/alter-table-transact-sql).
    private func outcome(of use: ColumnDependent) -> ColumnDependent.Outcome {
        if let known = use.outcome { return known }
        switch driver {
        case .postgres: return .removed
        case .mysql where use.kind == .constraint:
            guard let columns = use.owners ?? use.columns else { return .unsettled }
            return columns.allSatisfy(isRemoved) ? .removed : .refused
        default: return .refused
        }
    }

    // MARK: Column names in indexes and foreign keys

    /// The column a name in an index or a foreign key stands for. Both store
    /// names, and an edit that renames a column leaves them as they were:
    /// `unchanged` says the names are still the original's, which then keep
    /// their original meaning even when another column has taken the name.
    private func reference(_ name: String, unchanged: Bool) -> ColumnReference {
        let before = originalNames.id(of: name)
        let isKept = before.map { editedNames.byID[$0] != nil } ?? false
        if unchanged, isKept, let before { return .column(before) }
        if let now = editedNames.id(of: name) { return .column(now) }
        guard let before else { return .unknown(name) }
        return isKept ? .column(before) : .removed(originalNames.byID[before] ?? name)
    }

    private func originalReference(_ name: String) -> ColumnReference {
        originalNames.id(of: name).map { .column($0) } ?? .unknown(name)
    }

    private func finalName(_ reference: ColumnReference) -> String {
        switch reference {
        case .column(let id): finalNames[id] ?? ""
        case .removed(let name), .unknown(let name): name
        }
    }

    private func removedColumn(in references: [ColumnReference]) -> String? {
        for case .removed(let name) in references { return name }
        return nil
    }

    private func isRemoved(_ name: String) -> Bool {
        originalNames.id(of: name).map { editedNames.byID[$0] == nil } ?? false
    }

    // MARK: Indexes

    private mutating func compareIndexes() -> (
        dropped: [SchemaChange], renamed: [SchemaChange], created: [SchemaChange], rebuilt: Set<String>
    ) {
        let originals = Dictionary(original.indexes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var dropped: [SchemaChange] = []
        var created: [SchemaChange] = []
        var rebuilt: Set<String> = []
        var renames: [Rename] = []
        for index in edited.indexes {
            let subject = BlockedEdit.Subject.index(index.id)
            let before = originals[index.id]
            let spec = IndexSpec(index)
            let beforeSpec = before.map(IndexSpec.init)
            let references = resolve(spec.columns, before: beforeSpec?.columns)
            if let before, original.keys != nil, isKeyIndex(before) {
                let hasSameColumns = index.columns == before.columns || references == before.columns.map(originalReference)
                let isSame = hasSameColumns && index.name == before.name && index.isUnique == before.isUnique
                if !isSame { block(subject, before.name, .primaryKeyChanged) }
                continue
            }
            let isRedefined = differs(spec, from: beforeSpec) || index.constraint != before?.constraint
            if let removed = removedColumn(in: references) {
                block(subject, before?.name ?? index.name, .usesRemovedColumn(removed))
                continue
            }
            if index.name.isBlank || (isRedefined && spec.columns.isEmpty && spec.wording == nil) {
                block(subject, before?.name ?? index.name, .incomplete)
                continue
            }
            var target = spec
            target.columns = references.map(finalName)
            guard let beforeSpec else {
                created.append(creation(of: target, as: index))
                continue
            }
            guard isRedefined || index.name != beforeSpec.name else { continue }
            if let before, isKeyIndex(before) {
                block(subject, beforeSpec.name, .primaryKeyChanged)
            } else if isRedefined, let before, before.extras != [] {
                block(subject, beforeSpec.name, .indexHas(before.extras ?? []))
            } else if isRedefined, let before, let reason = removalObstacle(of: before) {
                block(subject, beforeSpec.name, reason)
            } else if isRedefined, let before {
                dropped.append(removal(of: before))
                created.append(creation(of: target, as: index))
                rebuilt.insert(beforeSpec.name)
            } else if driver == .sqlite || driver == .libsql {
                // SQLite has no statement for it: ALTER TABLE renames tables
                // and columns only (https://www.sqlite.org/lang_altertable.html).
                block(subject, beforeSpec.name, .indexRenamed)
            } else {
                renames.append(Rename(id: index.id, from: beforeSpec.name, to: index.name))
            }
        }

        let kept = Set(edited.indexes.map(\.id))
        for index in original.indexes where !kept.contains(index.id) {
            let spec = IndexSpec(index)
            if isKeyIndex(index) {
                block(.index(index.id), index.name, .primaryKeyChanged)
            } else if let reason = removalObstacle(of: index) {
                block(.index(index.id), index.name, reason)
            } else if driver == .postgres, spec.columns.contains(where: isRemoved) {
                // PostgreSQL drops the index with the column
                // (https://www.postgresql.org/docs/current/sql-altertable.html),
                // also one that belongs to a UNIQUE or PRIMARY KEY
                // constraint, which DROP INDEX refuses.
                continue
            } else {
                dropped.append(removal(of: index))
            }
        }

        let (ordered, cyclic) = Rename.runnable(renames)
        if let first = cyclic.first {
            block(.index(first.id), first.from, .renameCycle(cyclic.map(\.from)))
        }
        let owned = Set(original.indexes.filter { $0.constraint != nil }.map(\.id))
        let renamed = ordered.map { rename -> SchemaChange in
            owned.contains(rename.id)
                ? .renameConstraint(renamedTable, from: rename.from, to: rename.to)
                : .renameIndex(renamedTable, from: rename.from, to: rename.to)
        }
        return (dropped, renamed, created, rebuilt)
    }

    /// The index of the primary key follows the flags of the columns.
    private func isKeyIndex(_ index: IndexDesign) -> Bool {
        index.constraint?.kind == .primaryKey || isPrimaryKey(IndexSpec(index))
    }

    private func removal(of index: IndexDesign) -> SchemaChange {
        guard let constraint = index.constraint else { return .dropIndex(table, IndexSpec(index)) }
        return .dropKey(table, Self.key(IndexSpec(index), constraint))
    }

    private func creation(of spec: IndexSpec, as index: IndexDesign) -> SchemaChange {
        guard let constraint = index.constraint, spec.isUnique else { return .createIndex(renamedTable, spec) }
        return .addKey(renamedTable, Self.key(spec, constraint))
    }

    private static func key(_ index: IndexSpec, _ constraint: IndexConstraint) -> KeySpec {
        let name = constraint.isNamedByServer ? nil : index.name
        var key = KeySpec(name: name, columns: index.columns, isClustered: constraint.isClustered)
        key.wording = constraint.wording
        return key
    }

    private func removalObstacle(of index: IndexDesign) -> BlockedEdit.Reason? {
        if index.constraint?.kind == .exclusion { return .exclusionConstraint }
        guard index.isUnique, original.keys != nil else { return nil }
        guard let tables = constraints.referencing(index.columns) else { return .keyUnread }
        return tables.isEmpty ? nil : .keyReferenced(by: tables)
    }

    /// In more than its name.
    private func differs(_ index: IndexSpec, from before: IndexSpec?) -> Bool {
        guard let before else { return true }
        let references = resolve(index.columns, before: before.columns)
        return references != before.columns.map(originalReference) || index.isUnique != before.isUnique || index.wording != before.wording
    }

    /// MySQL lists the primary key as an index of this name, which no other
    /// index can have (https://dev.mysql.com/doc/refman/8.4/en/create-table.html).
    private func isPrimaryKey(_ index: IndexSpec) -> Bool {
        driver == .mysql && index.name.uppercased() == "PRIMARY"
    }

    // MARK: Foreign keys

    /// No engine changes the columns or the rules of a key, so a changed one
    /// is dropped and added again under its name.
    private mutating func compareForeignKeys() -> (dropped: [SchemaChange], added: [SchemaChange]) {
        let originals = Dictionary(original.foreignKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let isFixed = !driver.changesForeignKeys
        let copyObstacle = rebuildObstacle
        let changeObstacle: BlockedEdit.Reason = copyObstacle ?? .foreignKeyChanged
        let kept = Set(edited.foreignKeys.map(\.id))
        if rebuild != nil {
            // The text of a table finds a key by its columns and its parent, so
            // the old one has to be gone before another one like it comes in.
            for key in original.foreignKeys where !kept.contains(key.id) { rebuild?.removeForeignKey(key) }
        }
        var replaced: [SchemaChange] = []
        var added: [SchemaChange] = []
        for key in edited.foreignKeys {
            let subject = BlockedEdit.Subject.foreignKey(key.id)
            let before = originals[key.id]
            let (columns, referenced) = resolveColumns(of: key, before: before)
            if let removed = removedColumn(in: columns + referenced) {
                block(subject, before?.title ?? key.title, .usesRemovedColumn(removed))
                continue
            }
            let isKept = hasSameParent(key, before)
            if names.isDropped(key.referencedTable, in: referencedSchema(key), isKept: isKept) {
                block(subject, before?.title ?? key.title, .referencesDroppedTable(key.referencedTable))
                continue
            }
            if let before, isSame(key, as: before) { continue }
            if rebuild != nil {
                rebuildKey(key, before: before, columns: columns, target: referenced, isOwn: referencesItself(key))
            } else if let before, let reason = isFixed ? changeObstacle : Self.obstacle(toReplacing: before) {
                block(subject, before.title, reason)
            } else if !key.isComplete {
                block(subject, before?.title ?? key.title, .incomplete)
            } else if before == nil, isFixed {
                block(subject, key.title, copyObstacle ?? .foreignKeyAdded)
            } else {
                if let before { replaced.append(.dropForeignKey(table, ForeignKeySpec(before))) }
                var spec = ForeignKeySpec(key)
                spec.referencedTable = referencedTable(key, before: before)
                spec.pairs = zip(columns, referenced).map { .init(column: finalName($0), referencedColumn: finalName($1)) }
                added.append(.addForeignKey(renamedTable, spec))
            }
        }
        var removed: [SchemaChange] = []
        for key in original.foreignKeys where rebuild == nil && !kept.contains(key.id) {
            if isFixed {
                block(.foreignKey(key.id), key.title, copyObstacle ?? .foreignKeyRemoved)
            } else if key.isUnread {
                block(.foreignKey(key.id), key.title, .foreignKeyUnread)
            } else {
                removed.append(.dropForeignKey(table, ForeignKeySpec(key)))
            }
        }
        return (replaced + removed, added)
    }

    /// The columns of a key, and those it refers to.
    private func resolveColumns(
        of key: ForeignKeyDesign, before: ForeignKeyDesign?
    ) -> (columns: [ColumnReference], referenced: [ColumnReference]) {
        let columns = resolve(key.pairs.map(\.column), before: before?.pairs.map(\.column))
        guard referencesItself(key) else { return (columns, parentColumns(of: key, before: before)) }
        return (columns, resolve(key.pairs.map(\.referencedColumn), before: before?.pairs.map(\.referencedColumn)))
    }

    private func isSame(_ key: ForeignKeyDesign, as before: ForeignKeyDesign) -> Bool {
        guard key.onDelete == before.onDelete, key.onUpdate == before.onUpdate, referencedSchema(key) == referencedSchema(before),
              referencedTable(key, before: before) == referencedTable(before, before: before) else { return false }
        let (columns, referenced) = resolveColumns(of: key, before: before)
        // By the names of afterwards on both sides: the server lets an
        // untouched key follow a renamed column.
        let referencedBefore: [ColumnReference] = referencesItself(before)
            ? before.pairs.map { originalReference($0.referencedColumn) } : parentColumns(of: before, before: before)
        return referenced == referencedBefore && columns == before.pairs.map { originalReference($0.column) }
    }

    /// SQLite: writes a new or changed key into the copy of the table, by the
    /// names that tables and columns have before the renames, which then
    /// change them here too.
    private mutating func rebuildKey(
        _ key: ForeignKeyDesign, before: ForeignKeyDesign?, columns: [ColumnReference], target: [ColumnReference], isOwn: Bool
    ) {
        let subject = BlockedEdit.Subject.foreignKey(key.id)
        let title = before?.title ?? key.title
        guard key.isComplete else { return block(subject, title, .incomplete) }
        let own = columns.compactMap { nameNow($0) }
        var parents = key.pairs.map(\.referencedColumn)
        if isOwn { parents = target.compactMap { nameNow($0) } }
        guard own.count == columns.count, parents.count == target.count else {
            let new = (columns + target).first { nameNow($0) == nil }
            return block(subject, title, .usesNewColumn(new.map { finalName($0) } ?? ""))
        }
        var spec = ForeignKeySpec(key)
        spec.pairs = zip(own, parents).map { .init(column: $0, referencedColumn: $1) }
        if isOwn {
            spec.referencedTable = original.name
        } else {
            // What the renames make of the names has to be what is meant.
            let schema = referencedSchema(key)
            let meant = referencedTable(key, before: before)
            let parent = TableRef(database: schema, name: meant)
            let becomes = parents.map { names.column($0, of: parent, isKept: true).name }
            guard names.after(key.referencedTable, in: schema, isKept: true) == meant, becomes == target.map({ finalName($0) }) else {
                return block(subject, title, .usesTakenName(meant))
            }
        }
        rebuild?.addForeignKey(spec, for: key, replacing: before)
    }

    /// The name from before the edit; nil for a column it adds.
    private func nameNow(_ reference: ColumnReference) -> String? {
        switch reference {
        case .column(let id): originalNames.byID[id]
        case .removed(let name), .unknown(let name): name
        }
    }

    private func resolve(_ names: [String], before: [String]?) -> [ColumnReference] {
        names.map { reference($0, unchanged: names == before) }
    }

    /// Why the key cannot be made again with all it has.
    private static func obstacle(toReplacing key: ForeignKeyDesign) -> BlockedEdit.Reason? {
        key.isUnread || !key.isReadWhole ? .foreignKeyUnread : key.obstacle.map { .foreignKeyHas($0) }
    }

    private func referencesItself(_ key: ForeignKeyDesign) -> Bool {
        [original.name, edited.name].contains(key.referencedTable) && referencedSchema(key) == original.database
    }

    /// The name the parent has once every change has run.
    private func referencedTable(_ key: ForeignKeyDesign, before: ForeignKeyDesign?) -> String {
        names.after(key.referencedTable, in: referencedSchema(key), isKept: hasSameParent(key, before))
    }

    private func hasSameParent(_ key: ForeignKeyDesign, _ before: ForeignKeyDesign?) -> Bool {
        guard let before else { return false }
        return key.referencedTable == before.referencedTable && key.referencedSchema == before.referencedSchema
    }

    /// The columns of another table that the key refers to, by the names they
    /// have once every change has run.
    private func parentColumns(of key: ForeignKeyDesign, before: ForeignKeyDesign?) -> [ColumnReference] {
        let parent = TableRef(database: referencedSchema(key), name: referencedTable(key, before: before))
        let asked = key.pairs.map(\.referencedColumn)
        // Another table can have the name of a removed one by then.
        guard !names.isDropped(key.referencedTable, in: parent.database, isKept: hasSameParent(key, before)) else {
            return asked.map { .unknown($0) }
        }
        let isKept = hasSameParent(key, before) && asked == before?.pairs.map(\.referencedColumn)
        return asked.map { name -> ColumnReference in
            let column = names.column(name, of: parent, isKept: isKept)
            return column.isRemoved ? .removed(column.name) : .unknown(column.name)
        }
    }

    private func referencedSchema(_ key: ForeignKeyDesign) -> String? { key.referencedSchema ?? original.database }

    // MARK: What differs

    /// The parts that somebody edited. An index that only loses a column with
    /// the column itself is not one of them; the plan has it as blocked.
    func edits() -> [DesignEdit] {
        var edits: [DesignEdit] = []
        if edited.name != original.name || edited.database != original.database {
            edits.append(DesignEdit(subject: .table, kind: .changed, name: edited.name, formerName: original.name))
        }
        edits += differences(original.columns, edited.columns, { .column($0) }, name: \.name) { ColumnSpec($0) != ColumnSpec($1) }
        edits += differences(original.indexes, edited.indexes, { .index($0) }, name: \.name) { before, after in
            let (old, new) = (IndexSpec(before), IndexSpec(after))
            return before.constraint != after.constraint || old != new && (old.name != new.name || differs(new, from: old))
        }
        edits += differences(original.foreignKeys, edited.foreignKeys, { .foreignKey($0) }, name: \.title) { before, after in
            ForeignKeySpec(before) != ForeignKeySpec(after) && !isSame(after, as: before)
        }
        // As the plan does: one side alone says that they were not read.
        if let before = original.checks, let after = edited.checks {
            edits += differences(before, after, { .check($0) }, name: \.name) { $0.spec != $1.spec }
        }
        // Its columns say themselves whether they are part of it.
        if let before = original.keys?.primaryKey, let after = edited.keys?.primaryKey,
           before.name != after.name || before.isClustered != after.isClustered {
            edits.append(DesignEdit(subject: .primaryKey, kind: .changed, name: after.name ?? "", formerName: before.name))
        }
        return edits
    }

    private func differences<Element: Identifiable>(
        _ old: [Element], _ new: [Element], _ subject: (UUID) -> BlockedEdit.Subject, name: (Element) -> String,
        isChanged: (_ before: Element, _ after: Element) -> Bool
    ) -> [DesignEdit] where Element.ID == UUID {
        let originals = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(new.map(\.id))
        let present: [DesignEdit] = new.compactMap { element in
            guard let before = originals[element.id] else {
                return DesignEdit(subject: subject(element.id), kind: .added, name: name(element))
            }
            guard isChanged(before, element) else { return nil }
            return DesignEdit(subject: subject(element.id), kind: .changed, name: name(element), formerName: name(before))
        }
        return present + old.filter { !kept.contains($0.id) }.map {
            DesignEdit(subject: subject($0.id), kind: .removed, name: name($0))
        }
    }

    /// The edited copy with the final names of columns and tables in its
    /// indexes and keys, which keep the old ones while something is renamed.
    func settled() -> TableDesign {
        var table = edited
        let indexes = Dictionary(original.indexes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for place in table.indexes.indices {
            let index = table.indexes[place]
            table.indexes[place].columns = resolve(index.columns, before: indexes[index.id]?.columns).map(finalName)
        }
        let keys = Dictionary(original.foreignKeys.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for place in table.foreignKeys.indices {
            let key = table.foreignKeys[place]
            let (columns, referenced) = resolveColumns(of: key, before: keys[key.id])
            table.foreignKeys[place].pairs = zip(columns, referenced).map {
                ForeignKeyDesign.Pair(column: finalName($0), referencedColumn: finalName($1))
            }
            table.foreignKeys[place].referencedTable = referencedTable(key, before: keys[key.id])
        }
        return table
    }
}

extension DesignEditDiff {
    /// What somebody edited, by the id of each table. A new table is one edit,
    /// whatever it has, and so is one that is removed. It says the same as
    /// `plan`: a design without edits has neither changes nor blocked edits.
    public static func edits(original: SchemaDesign, edited: SchemaDesign, driver: DriverID) -> [UUID: [DesignEdit]] {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = DesignNames(original: original, edited: edited)
        var edits: [UUID: [DesignEdit]] = [:]
        for table in edited.tables where !edited.dropped.contains(table.id) {
            let found = originals[table.id].map { Comparison(original: $0, edited: table, driver: driver, names: names).edits() }
            let all = found ?? [DesignEdit(subject: .table, kind: .added, name: table.name)]
            if !all.isEmpty { edits[table.id] = all }
        }
        for table in original.tables where edited.dropped.contains(table.id) {
            edits[table.id] = [DesignEdit(subject: .table, kind: .removed, name: table.name)]
        }
        return edits
    }

    /// `edited` with the final names of its columns wherever one is named.
    static func settled(_ edited: TableDesign, from original: TableDesign, driver: DriverID) -> TableDesign {
        let names = DesignNames(original: SchemaDesign(tables: [original]), edited: SchemaDesign(tables: [edited]))
        return Comparison(original: original, edited: edited, driver: driver, names: names).settled()
    }
}

extension SchemaDesign {
    /// This design as it reads once every change has run: an index or a key
    /// that somebody left as it was follows the columns and tables that get
    /// another name.
    public func settled(from original: SchemaDesign, driver: DriverID) -> SchemaDesign {
        let originals = Dictionary(original.tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let names = DesignNames(original: original, edited: self)
        var result = self
        for place in tables.indices {
            let table = tables[place]
            if let before = originals[table.id] {
                result.tables[place] = Comparison(original: before, edited: table, driver: driver, names: names).settled()
                continue
            }
            for (position, key) in table.foreignKeys.enumerated() {
                let schema = key.referencedSchema ?? table.database
                let parent = TableRef(database: schema, name: names.after(key.referencedTable, in: schema, isKept: false))
                result.tables[place].foreignKeys[position].referencedTable = parent.name
                for (index, pair) in key.pairs.enumerated() {
                    let column = names.column(pair.referencedColumn, of: parent, isKept: false)
                    result.tables[place].foreignKeys[position].pairs[index].referencedColumn = column.name
                }
            }
        }
        return result
    }
}

extension DriverID {
    /// Whether the engine adds and drops keys of a table that exists. SQLite
    /// does not (https://www.sqlite.org/foreignkeys.html#fk_schemacommands).
    public var changesForeignKeys: Bool { self != .sqlite && self != .libsql }
}

extension ForeignKeyDesign {
    /// The server did not give the name, the target or a rule of an existing
    /// key.
    fileprivate var isUnread: Bool { constraintName == nil || onDelete == nil || onUpdate == nil || referencedTable.isEmpty }
}

extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}

// MARK: - Definitions without ids

extension TableSpec {
    /// Without the foreign keys, which can have to wait for another table. The
    /// flags of the columns tell the primary key unless it was given whole.
    init(of table: TableDesign, columns: [ColumnDesign]) {
        self.init(columns: columns.map { ColumnSpec($0) })
        if let key = table.keys?.primaryKey, key.name != nil || key.wording != nil || key.isClustered != nil { keys = [key] }
        for index in table.indexes where index.isComplete {
            guard let constraint = index.constraint, constraint.kind != .primaryKey else { continue }
            let name = constraint.isNamedByServer ? nil : index.name
            var key = KeySpec(name: name, columns: index.columns, isClustered: constraint.isClustered)
            key.wording = constraint.wording
            keys.append(key)
        }
        keys += table.writtenKeys
        checks = (table.checks ?? []).map(\.spec)
        options = table.options
    }
}

extension ColumnSpec {
    init(_ column: ColumnDesign) {
        let hasDefault = column.defaultValue.map { !$0.isBlank } ?? false
        self.init(
            name: column.name, type: column.type.trimmingCharacters(in: .whitespaces), isNullable: column.isNullable,
            defaultValue: hasDefault ? column.defaultValue : nil, isPrimaryKey: column.isPrimaryKey,
            definition: column.definition
        )
        placement = column.placement
    }
}

extension TableRules.Index {
    /// In `extras`: the server does not use the index.
    static let incomplete = "INVALID"

    /// What it is beyond its name, columns and uniqueness, in the words of
    /// SQL; nil when the server did not give all of it. `more` is what
    /// `TableRulesReading.indexProperties` says of it.
    func extras(and more: [String] = []) -> [String]? {
        guard unknown == nil else { return nil }
        var extras: [String] = []
        if let method, !["BTREE", "NONCLUSTERED"].contains(method.uppercased()) { extras.append(method) }
        for part in parts {
            if part.isExpression == true { extras.append(part.text) }
            if let options = part.options { extras.append(options) }
        }
        if let included { extras.append("INCLUDE (\(included.joined(separator: ", ")))") }
        if let filter { extras.append("WHERE \(filter)") }
        let named = (properties ?? []) + more
        if isValid == false, named.isEmpty { extras.append(Self.incomplete) }
        return extras + named
    }
}

extension IndexDesign {
    /// What its `IndexSpec` leaves out.
    fileprivate var rest: [String?] {
        [name, constraint.map { "\($0.kind) \($0.isClustered == true)" }] + (extras ?? [nil])
    }
}

extension ForeignKeyDesign {
    /// What its `ForeignKeySpec` leaves out.
    fileprivate var rest: [String?] { [constraintName, obstacle] }
}

extension IndexSpec {
    init(_ index: IndexDesign) {
        self.init(name: index.name, columns: index.columns.filter { !$0.isBlank }, isUnique: index.isUnique)
        wording = index.wording
    }
}

extension TableDesign {
    /// What a removed column can take along without a statement of its own.
    fileprivate var silentDependents: [ColumnDependent] { (dependents ?? []).filter { $0.outcome != .refused } }

    /// The table without its catalog, as the statements name it.
    public var plainRef: TableRef { TableRef(database: database, name: name) }

    /// Whether both describe the same table, whatever the ids. Indexes and
    /// foreign keys are compared without their order, which not every
    /// introspection query fixes, and with what decides whether they can be
    /// built again. What goes with a column counts too: a review names it.
    func hasSameDefinition(as other: TableDesign) -> Bool {
        func count<Element: Hashable>(_ elements: [Element]) -> [Element: Int] {
            Dictionary(elements.map { ($0, 1) }, uniquingKeysWith: +)
        }
        guard name == other.name, database == other.database,
              columns.map(ColumnSpec.init) == other.columns.map(ColumnSpec.init),
              count(indexes.map(IndexSpec.init)) == count(other.indexes.map(IndexSpec.init)),
              count(indexes.map(\.rest)) == count(other.indexes.map(\.rest)),
              count(foreignKeys.map(\.rest)) == count(other.foreignKeys.map(\.rest)),
              hasSameConstraints(as: other),
              count(silentDependents) == count(other.silentDependents) else { return false }
        return count(foreignKeys.map { ForeignKeySpec($0) }) == count(other.foreignKeys.map { ForeignKeySpec($0) })
    }
}
