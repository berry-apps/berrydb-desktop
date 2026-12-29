import BerryDriverKit

/// A column as a schema change describes it.
public struct ColumnSpec: Sendable, Hashable {
    public var name: String
    public var type: String
    public var isNullable: Bool
    /// Raw SQL default fragment, or nil.
    public var defaultValue: String?
    public var isPrimaryKey: Bool
    /// What the server said about the column when it was read; nil for a new
    /// one.
    public var definition: ColumnDefinition?
    /// Where MySQL and MariaDB put a new column: `FIRST` or ``AFTER `id` ``.
    /// Nil for the end of the table, the one place the other engines have.
    public var placement: String?

    public init(
        name: String, type: String, isNullable: Bool = true, defaultValue: String? = nil, isPrimaryKey: Bool = false,
        definition: ColumnDefinition? = nil
    ) {
        self.name = name
        self.type = type
        self.isNullable = isNullable
        self.defaultValue = defaultValue
        self.isPrimaryKey = isPrimaryKey
        self.definition = definition
    }
}

/// An index as a schema change describes it.
public struct IndexSpec: Sendable, Hashable {
    public var name: String
    public var columns: [String]
    public var isUnique: Bool
    /// The whole definition, for an index that is more than plain columns.
    public var wording: IndexWording?

    public init(name: String, columns: [String], isUnique: Bool = false) {
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
    }
}

/// What CREATE INDEX says beyond the name, the table and UNIQUE.
public struct IndexWording: Sendable, Hashable {
    /// The words in front of INDEX, such as `CLUSTERED` or `FULLTEXT`.
    public var kind: String?
    /// Everything behind the name of the table: `USING gin ("tags") WHERE …`.
    public var definition: String

    public init(kind: String? = nil, definition: String) {
        self.kind = kind
        self.definition = definition
    }
}

/// A foreign key as a schema change describes it.
public struct ForeignKeySpec: Sendable, Hashable {
    /// Nil when the name is not known or when the server is to choose one.
    public var constraintName: String?
    /// In the key's own order.
    public var pairs: [ForeignKeyDesign.Pair]
    /// Nil means the schema of the table that holds the key.
    public var referencedSchema: String?
    public var referencedTable: String
    /// Nil when the key was read from a table and its action was not.
    public var onDelete: ForeignKeyAction?
    public var onUpdate: ForeignKeyAction?
    /// As in `ForeignKeyConstraint`.
    public var match: String?
    public var attributes: String?

    /// A key of one column.
    public init(
        constraintName: String? = nil, column: String, referencedSchema: String? = nil, referencedTable: String,
        referencedColumn: String, onDelete: ForeignKeyAction? = .noAction, onUpdate: ForeignKeyAction? = .noAction
    ) {
        self.constraintName = constraintName
        pairs = [.init(column: column, referencedColumn: referencedColumn)]
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }

    init(_ key: ForeignKeyDesign) {
        self.init(
            constraintName: key.constraintName, column: "", referencedSchema: key.referencedSchema,
            referencedTable: key.referencedTable, referencedColumn: "", onDelete: key.onDelete, onUpdate: key.onUpdate
        )
        pairs = key.pairs
        match = key.match
        attributes = key.attributes
    }
}

/// A new table as a schema change describes it. Its indexes are changes of
/// their own.
public struct TableSpec: Sendable, Hashable {
    public var columns: [ColumnSpec]
    public var foreignKeys: [ForeignKeySpec]
    /// Unique constraints, and a primary key that has a name. Without one in
    /// here the flags of the columns say what the primary key is.
    public var keys: [KeySpec] = []
    public var checks: [CheckSpec] = []
    public var options = TableOptions()

    public init(columns: [ColumnSpec], foreignKeys: [ForeignKeySpec] = []) {
        self.columns = columns
        self.foreignKeys = foreignKeys
    }
}

/// What CREATE TABLE says of a new table as a whole, in the words of the
/// engine.
public struct TableOptions: Sendable, Hashable {
    /// In front of TABLE, such as `UNLOGGED`.
    public var kind: String?
    /// Behind the list of columns, such as `STRICT`.
    public var suffix: String?

    public init(kind: String? = nil, suffix: String? = nil) {
        self.kind = kind
        self.suffix = suffix
    }
}

/// One change to a schema, independent of the engine that runs it.
///
/// The cases that remove something carry its whole definition, not only its
/// name, so that every change has an `inverse`.
public enum SchemaChange: Sendable, Hashable {
    case createTable(TableRef, TableSpec)
    /// Planned only for a table that `SchemaDesign.dropped` names.
    case dropTable(TableRef, TableSpec)
    case renameTable(TableRef, to: String)
    case addColumn(TableRef, ColumnSpec)
    case dropColumn(TableRef, ColumnSpec)
    case renameColumn(TableRef, from: String, to: String)
    /// Another type, NULL rule or default, and on MySQL and MariaDB another
    /// name with it, since one ALTER TABLE cannot rename a column and change
    /// it under the new name.
    case alterColumn(TableRef, from: ColumnSpec, to: ColumnSpec)
    case createIndex(TableRef, IndexSpec)
    case dropIndex(TableRef, IndexSpec)
    case renameIndex(TableRef, from: String, to: String)
    case addForeignKey(TableRef, ForeignKeySpec)
    case dropForeignKey(TableRef, ForeignKeySpec)
    /// A primary key or a unique constraint.
    case addKey(TableRef, KeySpec)
    case dropKey(TableRef, KeySpec)
    case addCheck(TableRef, CheckSpec)
    case dropCheck(TableRef, CheckSpec)
    /// Of a unique constraint or a check.
    case renameConstraint(TableRef, from: String, to: String)
    /// On SQLite: a copy with another definition takes the table's place.
    case rebuildTable(TableRef, TableRebuild)

    public var table: TableRef {
        switch self {
        case .createTable(let table, _), .dropTable(let table, _), .renameTable(let table, _),
             .addColumn(let table, _), .dropColumn(let table, _), .renameColumn(let table, _, _),
             .alterColumn(let table, _, _),
             .createIndex(let table, _), .dropIndex(let table, _), .renameIndex(let table, _, _),
             .addForeignKey(let table, _), .dropForeignKey(let table, _),
             .addKey(let table, _), .dropKey(let table, _), .addCheck(let table, _), .dropCheck(let table, _),
             .renameConstraint(let table, _, _), .rebuildTable(let table, _):
            table
        }
    }

    /// The change that takes the definition back. The inverse of
    /// `dropColumn` or `dropTable` brings back an empty column or table, not
    /// its values, which is why both carry `ChangeRisk.dataLoss`.
    public var inverse: SchemaChange {
        switch self {
        case .createTable(let table, let spec): .dropTable(table, spec)
        case .dropTable(let table, let spec): .createTable(table, spec)
        case .renameTable(let table, let name): .renameTable(TableRef(database: table.database, name: name), to: table.name)
        case .addColumn(let table, let column): .dropColumn(table, column)
        case .dropColumn(let table, let column): .addColumn(table, column)
        case .renameColumn(let table, let from, let to): .renameColumn(table, from: to, to: from)
        case .alterColumn(let table, let from, let to): .alterColumn(table, from: to, to: from)
        case .createIndex(let table, let index): .dropIndex(table, index)
        case .dropIndex(let table, let index): .createIndex(table, index)
        case .renameIndex(let table, let from, let to): .renameIndex(table, from: to, to: from)
        case .addForeignKey(let table, let key): .dropForeignKey(table, key)
        case .dropForeignKey(let table, let key): .addForeignKey(table, key)
        case .addKey(let table, let key): .dropKey(table, key)
        case .dropKey(let table, let key): .addKey(table, key)
        case .addCheck(let table, let check): .dropCheck(table, check)
        case .dropCheck(let table, let check): .addCheck(table, check)
        case .renameConstraint(let table, let from, let to): .renameConstraint(table, from: to, to: from)
        case .rebuildTable(let table, let rebuild): .rebuildTable(table, rebuild.inverse)
        }
    }
}

extension SchemaChange {
    /// A key or an index to add, by the names its tables and columns have
    /// after a statement that makes `changes`; any other change as it is.
    /// MySQL swaps two names in one statement, so the columns are looked up by
    /// the names they have before it.
    func renamed(by changes: [SchemaChange]) -> SchemaChange {
        switch self {
        case .createIndex(let table, var index):
            index.columns = index.columns.map { Self.name(of: $0, in: table, after: changes) ?? $0 }
            return .createIndex(Self.name(of: table, after: changes), index)
        case .addKey(let table, var key):
            key.columns = key.columns.map { Self.name(of: $0, in: table, after: changes) ?? $0 }
            return .addKey(Self.name(of: table, after: changes), key)
        case .addCheck(let table, let check):
            return .addCheck(Self.name(of: table, after: changes), check)
        default: break
        }
        guard case .addForeignKey(var table, var key) = self else { return self }
        let pairs = key.pairs
        for change in changes {
            let isParent = change.table == TableRef(database: key.referencedSchema ?? table.database, name: key.referencedTable)
            let isOwn = change.table == table
            let names: (from: String, to: String)
            switch change {
            case .renameTable(_, let name):
                if isParent { key.referencedTable = name }
                if isOwn { table = TableRef(database: table.database, name: name) }
                continue
            case .renameColumn(_, let from, let to): names = (from, to)
            case .alterColumn(_, let from, let to): names = (from.name, to.name)
            default: continue
            }
            for (place, pair) in pairs.enumerated() {
                if isOwn, pair.column == names.from { key.pairs[place].column = names.to }
                if isParent, pair.referencedColumn == names.from { key.pairs[place].referencedColumn = names.to }
            }
        }
        return .addForeignKey(table, key)
    }

    private static func name(of table: TableRef, after changes: [SchemaChange]) -> TableRef {
        for case .renameTable(table, let name) in changes { return TableRef(database: table.database, name: name) }
        return table
    }

    /// What `column` of `table` is called after `changes`, nil once it is
    /// gone. The table is followed through its new names, since another one can
    /// have had them before, or get the old one. A table changes its columns
    /// only once in a run, so the first change that names one decides, also
    /// when two columns swap their names.
    package static func name(of column: String, in table: TableRef, after changes: [SchemaChange]) -> String? {
        var table = TableRef(database: table.database, name: table.name)
        for change in changes where change.table == table {
            switch change {
            case .renameTable(_, let name): table = TableRef(database: table.database, name: name)
            case .renameColumn(_, let from, let to) where from == column: return to
            case .alterColumn(_, let from, let to) where from.name == column: return to.name
            case .dropColumn(_, let dropped) where dropped.name == column: return nil
            default: break
            }
        }
        return column
    }
}

extension ForeignKeyDesign {
    /// This key of `table` by the names that the table it refers to and its
    /// columns have after `changes`. Its own columns stay as they are.
    public func following(_ changes: [SchemaChange], in table: TableDesign) -> ForeignKeyDesign {
        let change = SchemaChange.addForeignKey(table.plainRef, ForeignKeySpec(self)).renamed(by: changes)
        guard case .addForeignKey(_, let spec) = change else { return self }
        var key = self
        key.referencedTable = spec.referencedTable
        for (place, pair) in spec.pairs.enumerated() { key.pairs[place].referencedColumn = pair.referencedColumn }
        return key
    }
}

/// What a statement can cost beyond the change it makes.
public enum ChangeRisk: Sendable, Hashable {
    /// The values of the column are deleted with it.
    case dataLoss(column: String)
    /// Other objects use the removed column: some go with it, and some keep
    /// the server from removing it.
    case columnUsed(RemovedColumnUses)
    /// The values of the column are converted to another type, or to one
    /// that is not NULL.
    case valuesConverted(column: String)
    /// The server stores another value for one that the column cannot hold,
    /// instead of refusing it.
    case valuesReplaced(column: String)
    /// Every value is kept, and the server writes the whole table again.
    case tableRewritten
    /// The table is removed and a copy of it takes its place.
    case tableCopied
    /// SQLite: the column becomes the number of the row, so the numbers the
    /// rows had give way to its values.
    case rowsNumbered(column: String)
    /// PostgreSQL: the sequence that numbers a widened column is not widened
    /// with it, and can end where the old type did
    /// (https://www.postgresql.org/docs/current/datatype-numeric.html#DATATYPE-SERIAL).
    case sequenceKept(column: String)
    /// Views, routines and applications can still use the old name.
    case tableRenamed
    /// The old key is gone before the new one is there, and stays gone when
    /// the server refuses the new one.
    case foreignKeyGap
    /// An existing index is dropped and built again.
    case indexRebuild
    /// The statement is one of several that the engine does not undo
    /// together, so a failure leaves the ones before it applied.
    case nonTransactional
}
