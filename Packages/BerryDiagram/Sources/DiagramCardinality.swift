import BerryDriverKit

/// How many rows each end of a relationship can have for one row at the
/// other. There is no "one or many": no database makes a referenced row have
/// a row that refers to it.
public struct DiagramCardinality: Sendable, Equatable {
    public enum ParentEnd: Sendable { case exactlyOne, zeroOrOne }
    public enum ChildEnd: Sendable { case zeroOrOne, zeroOrMany }

    public let parent: ParentEnd
    public let child: ChildEnd

    public init(parent: ParentEnd, child: ChildEnd) {
        self.parent = parent
        self.child = child
    }

    /// Reads both ends of `key` from the columns and unique keys of the table
    /// that has it. What is not known gives the end that claims less: a
    /// column that was not read may be null, and without `uniqueKeys` many
    /// rows may refer to one.
    public init(of key: ForeignKeyConstraint, columns: [ColumnInfo], uniqueKeys: [UniqueKey]?) {
        let primaryKeyCount = columns.count(where: \.isPrimaryKey)
        let required = Set(
            columns
                .filter { !$0.isNullable || Self.isRowID(type: $0.declaredType, isPrimaryKey: $0.isPrimaryKey, primaryKeyCount: primaryKeyCount) }
                .map(\.name.spelledOut)
        )
        let isRequired = key.pairs.allSatisfy { required.contains($0.column.spelledOut) }

        // Rows that agree on the other columns can have periods that follow
        // one another within one referenced period, so the period does not
        // help to make them unique.
        let equalPairs = key.matchesPeriod ? key.pairs.dropLast() : key.pairs[...]
        let equalColumns = Set(equalPairs.map(\.column.spelledOut))
        let isUnique = (uniqueKeys ?? []).contains { unique in
            !unique.columns.isEmpty && equalColumns.isSuperset(of: unique.columns.map(\.spelledOut))
        }
        self.init(parent: isRequired ? .exactlyOne : .zeroOrOne, child: isUnique ? .zeroOrOne : .zeroOrMany)
    }

    /// SQLite reports the column of an `INTEGER PRIMARY KEY` as one that may
    /// be null, and never stores a null in it. A primary key of any other
    /// type can hold nulls there
    /// (https://www.sqlite.org/lang_createtable.html#rowid).
    static func isRowID(type: String, isPrimaryKey: Bool, primaryKeyCount: Int) -> Bool {
        isPrimaryKey && primaryKeyCount == 1 && type.uppercased() == "INTEGER"
    }
}
