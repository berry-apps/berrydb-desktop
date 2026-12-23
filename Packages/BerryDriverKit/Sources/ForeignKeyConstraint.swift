/// One foreign key as a whole. `ForeignKeyInfo` and `ForeignKeyRelation` are
/// one element per column pair, which loses which pairs belong together: two
/// keys to the same table and one key of two columns look alike there.
public struct ForeignKeyConstraint: Sendable, Hashable {
    public struct Pair: Sendable, Hashable {
        public let column: String
        /// Nil when the server cannot say which column it is, as SQLite
        /// cannot for a parent table that does not exist.
        public let referencedColumn: String?

        public init(column: String, referencedColumn: String?) {
            self.column = column
            self.referencedColumn = referencedColumn
        }
    }

    /// The table that has the key, without a `catalog`.
    public let source: TableRef
    /// The table the key refers to, without a `catalog`.
    public let target: TableRef
    /// Nil on SQLite and libSQL, whose catalog does not report the name.
    public let name: String?
    /// What tells two unnamed keys of a table apart: the `id` column of
    /// `PRAGMA foreign_key_list`. Zero where keys have names.
    public let ordinal: Int
    /// In the key's own column order.
    public let pairs: [Pair]
    /// Nil when the catalog's answer is missing or not a known action, as in
    /// `ForeignKeyInfo`.
    public let onDelete: ForeignKeyAction?
    /// The columns `onDelete` sets, nil for all of the key's. PostgreSQL
    /// takes a list after SET NULL and SET DEFAULT
    /// (https://www.postgresql.org/docs/current/sql-createtable.html).
    public let onDeleteColumns: [String]?
    public let onUpdate: ForeignKeyAction?
    /// Nil when it depends on the connection rather than on the key: SQLite
    /// checks foreign keys only while `PRAGMA foreign_keys` is on
    /// (https://www.sqlite.org/foreignkeys.html#fk_enable).
    public let isEnforced: Bool?
    /// False when the server has not checked every existing row.
    public let isValidated: Bool
    /// Whether the last column pair is a PERIOD, matched by range instead of
    /// by equality (PostgreSQL 18).
    public let matchesPeriod: Bool

    public init(
        source: TableRef, target: TableRef, name: String? = nil, ordinal: Int = 0, pairs: [Pair],
        onDelete: ForeignKeyAction? = nil, onDeleteColumns: [String]? = nil, onUpdate: ForeignKeyAction? = nil,
        isEnforced: Bool? = nil, isValidated: Bool = true, matchesPeriod: Bool = false
    ) {
        self.source = source
        self.target = target
        self.name = name
        self.ordinal = ordinal
        self.pairs = pairs
        self.onDelete = onDelete
        self.onDeleteColumns = onDeleteColumns
        self.onUpdate = onUpdate
        self.isEnforced = isEnforced
        self.isValidated = isValidated
        self.matchesPeriod = matchesPeriod
    }
}

/// Columns no two rows of a table agree on: the primary key, a unique
/// constraint, or a unique index over every row and whole columns. A partial
/// index, one on an expression or a column prefix, and one that is invalid or
/// disabled say nothing about every row, so they are not listed as one.
public struct UniqueKey: Sendable, Hashable {
    public let name: String?
    public let columns: [String]

    public init(name: String?, columns: [String]) {
        self.name = name
        self.columns = columns
    }
}

/// Which foreign keys to read.
public enum ForeignKeyReach: Sendable, Hashable {
    /// Keys these tables have and keys that refer to them, from any schema.
    case touching([TableRef])
    /// Only keys these tables have. Read for every table on a diagram, it
    /// also finds the keys between two tables that `touching` reached from a
    /// third.
    case from([TableRef])
    /// Keys whose own table is in the scope.
    case inScope(SchemaScope)
}
