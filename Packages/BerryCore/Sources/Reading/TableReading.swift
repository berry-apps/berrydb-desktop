import BerryDriverKit

/// What to find out about the rows of a table. It names a table and
/// measures, and never holds SQL: some engines have no read-only connection,
/// and there nothing but the statements written for these measures
/// (`ReadingStatements`) keeps a reading from changing data.
public struct TableReading: Sendable, Hashable {
    public let table: TableRef
    public let measures: [ReadingMeasure]

    public init(table: TableRef, measures: [ReadingMeasure]) {
        self.table = table
        self.measures = measures
    }
}

/// One number, or one list of values, that can be put together from parts of
/// a table that were read one after another. A count of different values is
/// none of them: the server sorts the whole column for it, 23 MB on its disk
/// for 2 million rows (PostgreSQL 18.7).
public enum ReadingMeasure: Hashable, Sendable {
    case rows
    /// The rows in which the column is not NULL.
    case filled(String)
    /// The characters of the longest text in the column.
    case longest(String)
    /// The different values of a column, each with its number of rows. One
    /// value more than `atMost` is read, to tell that there are more.
    case values(String, atMost: Int)
    /// The rows with a value in every column of the key that are in no row of
    /// the parent.
    case withoutParent(ParentKey)
}

/// What a column takes. A reading with one measure that a column does not take
/// is refused as a whole, so ask here before it is put together.
extension ReadingMeasure {
    /// Whether `longest` can be asked of the column, which has to hold texts.
    public static func canMeasureLength(of column: ColumnInfo, on driver: DriverID) -> Bool {
        ReadingColumn(column, driver: driver).isText
    }

    /// Whether `values` can be asked of the column. The server has no order or
    /// equality for some types, and those of bytes are left out.
    public static func canListValues(of column: ColumnInfo, on driver: DriverID) -> Bool {
        ReadingColumn(column, driver: driver).canBeListed
    }

    /// The characters of a text that `values` reads. Longer ones that begin
    /// alike count as one value.
    public static let listedCharacters = 200
}

/// Columns of a table, and the key of another one that should hold their
/// values.
public struct ParentKey: Hashable, Sendable {
    public let columns: [String]
    public let parent: TableRef
    /// In the order of `columns`.
    public let key: [String]

    public init(columns: [String], parent: TableRef, key: [String]) {
        self.columns = columns
        self.parent = parent
        self.key = key
    }
}

/// How much of a table is read, from the cheapest on.
public enum ReadingWay: Sendable, Hashable {
    case sample(rows: Int)
    /// All of it, in short statements one after another.
    case parts
    /// All of it in one statement.
    case whole
}
