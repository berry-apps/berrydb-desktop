/// One foreign key as a whole. `ForeignKeyInfo` and `ForeignKeyRelation` are
/// one element per column pair, which loses which pairs belong together: two
/// keys to the same table and one key of two columns look alike there.
///
/// Every name has the spelling of the catalog, or it matches no table and no
/// column that was read. SQLite reports the parent as the key spells it:
/// `REFERENCES P(ID)` gives `P` and `ID` for the table `p` with the column
/// `id` (observed with `PRAGMA foreign_key_list` of SQLite 3.54.0).
public struct ForeignKeyConstraint: Sendable, Hashable {
    public struct Pair: Sendable, Hashable {
        public let column: String
        /// Nil when the server cannot say which column it is, as SQLite
        /// cannot for a key that names none when its parent table does not
        /// exist. A column that such a key names is given as it is spelled.
        public let referencedColumn: String?

        public init(column: String, referencedColumn: String?) {
            self.column = column
            self.referencedColumn = referencedColumn
        }
    }

    /// The table that has the key, without a `catalog`.
    public let source: TableRef
    /// The table the key refers to, without a `catalog`; `unknownTarget`
    /// when the server shows the key and not this table.
    public let target: TableRef
    /// Nil on SQLite and libSQL, whose catalog does not report the name.
    public let name: String?
    /// What tells two unnamed keys of a table apart: the `id` column of
    /// `PRAGMA foreign_key_list`. Zero where keys have names.
    public let ordinal: Int
    /// In the key's own column order.
    public let pairs: [Pair]
    /// False when the key can have more columns than `pairs`: MySQL lists of a
    /// key only the columns that the account may read. Such a key says that
    /// the two tables are related and not by which columns, so nothing may
    /// compare, join or make it again by its pairs.
    public let isWhole: Bool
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
    /// False when the server has not checked every existing row. Nil when
    /// that is not known: SQLite takes a row without a parent while
    /// enforcement is off and keeps no record of it.
    public let isValidated: Bool?
    /// Whether the last column pair is a PERIOD, matched by range instead of
    /// by equality (PostgreSQL 18).
    public let matchesPeriod: Bool
    /// What the statement that makes the key says between its columns and its
    /// actions, and after them, as SQL: `MATCH FULL`, `DEFERRABLE`. Nil for
    /// what every key has.
    public let match: String?
    public let attributes: String?

    /// The parent of a key whose own table the account may see and whose
    /// parent it may not: SQL Server then lists the key without saying where
    /// it leads. The columns it refers to are nil as well. The name is empty,
    /// which no table on SQL Server has, so it matches none that was read.
    public static let unknownTarget = TableRef(name: "")

    public var isTargetKnown: Bool { target != Self.unknownTarget }

    /// `ordinal`, `isEnforced` and `isValidated` have no default: a driver
    /// that forgets the first makes one key of two, and one that forgets the
    /// others claims something about the rows that it did not read.
    public init(
        source: TableRef, target: TableRef, name: String? = nil, ordinal: Int, pairs: [Pair], isWhole: Bool = true,
        onDelete: ForeignKeyAction? = nil, onDeleteColumns: [String]? = nil, onUpdate: ForeignKeyAction? = nil,
        isEnforced: Bool?, isValidated: Bool?, matchesPeriod: Bool = false, match: String? = nil, attributes: String? = nil
    ) {
        self.source = source
        self.target = target
        self.name = name
        self.ordinal = ordinal
        self.pairs = pairs
        self.isWhole = isWhole
        self.onDelete = onDelete
        self.onDeleteColumns = onDeleteColumns
        self.onUpdate = onUpdate
        self.isEnforced = isEnforced
        self.isValidated = isValidated
        self.matchesPeriod = matchesPeriod
        self.match = match
        self.attributes = attributes
    }
}

/// Columns no two rows of a table agree on: the primary key, a unique
/// constraint, or a unique index over every row and whole columns. A partial
/// index, one on an expression or a column prefix, and one that is invalid or
/// disabled say nothing about every row, so they are not listed as one.
public struct UniqueKey: Sendable, Hashable {
    public let name: String?
    public let columns: [String]
    /// Whether the server would have to sort to give the rows in the order of
    /// `columns`: the index mixes ascending and descending, sorts by other
    /// rules than the columns, is divided by a column that is not its first,
    /// or has no order at all, as a hash index. False also where the catalog
    /// was not asked, as for SQLite.
    public let isUnordered: Bool

    public init(name: String?, columns: [String], isUnordered: Bool = false) {
        self.name = name
        self.columns = columns
        self.isUnordered = isUnordered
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
