import BerryDriverKit

/// By what a table is read in parts: each part begins where the one before
/// ended, and the server finds that place without reading what lies before it.
enum ReadingKey: Hashable, Sendable {
    /// The columns of a unique index that has the rows in their order. None
    /// of them can be NULL.
    case columns([String])
    /// The number that SQLite gives each row, under the name that no column
    /// of the table has taken (`SQLiteTableText.rowidName`).
    case rowID(String)
    /// The pages of a PostgreSQL table.
    case pages(PagesOfTable)

    /// Nil when the table can only be read in one go or as a sample.
    ///
    /// - Parameters:
    ///   - detail: from `Introspector.tableDetails(_:)`. `tableDetail(_:)`
    ///     reads no unique keys on most engines.
    ///   - rowID: the name for the number of a row, of a SQLite table that
    ///     has one.
    ///   - pages: of a table or materialized view that PostgreSQL stores as a
    ///     heap. A view and a foreign table have none.
    ///   - rules: tell what `detail` does not: which indexes MySQL and MariaDB
    ///     keep and do not use, and the directions of those of SQLite. Without
    ///     them such an index passes for one in order.
    ///   - definition: of a SQLite table. The index of a primary key is not in
    ///     the catalog when the rows have no number
    ///     (https://www.sqlite.org/fileformat2.html#storage_of_the_sql_database_schema).
    init?(
        of detail: TableDetail, driver: DriverID, version: String? = nil, rowID: String? = nil, pages: PagesOfTable? = nil,
        rules: TableRules? = nil, definition: SQLiteTableText? = nil
    ) {
        if let rowID {
            self = .rowID(rowID)
        } else if let pages, !pages.parts.isEmpty, PagesOfTable.canBeRead(version: version) {
            self = .pages(pages)
        } else if let columns = Self.columns(of: detail, driver: driver, rules: rules, definition: definition) {
            self = .columns(columns)
        } else {
            return nil
        }
    }

    /// The primary key before any other, since the rows of InnoDB and mostly
    /// those of SQL Server are stored in its order. Of the others the one
    /// with the fewest columns. Without the order of an index the server would
    /// sort the rest of the table for each part.
    private static func columns(
        of detail: TableDetail, driver: DriverID, rules: TableRules?, definition: SQLiteTableText?
    ) -> [String]? {
        let columns = Dictionary(detail.columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let primary = Set(detail.columns.filter(\.isPrimaryKey).map(\.name))
        let usable = (detail.uniqueKeys ?? []).filter {
            isInOrder($0, driver: driver, rules: rules, definition: definition)
        }.map(\.columns).filter { key in
            !key.isEmpty && key.allSatisfy { name in
                guard let column = columns[name] else { return false }
                return !column.isNullable && ReadingColumn(column, driver: driver).isKey
            }
        }
        return usable.first { Set($0) == primary } ?? usable.min { $0.count < $1.count }
    }

    /// Whether the server can give the rows in the order of the key without a
    /// sort. On SQLite and libSQL only when the index is known, by the rules or
    /// by the definition: it can be unique by a finer collation than that of
    /// its columns, and the rows after a key would then leave out some that
    /// are equal to it by the column.
    private static func isInOrder(
        _ key: UniqueKey, driver: DriverID, rules: TableRules?, definition: SQLiteTableText?
    ) -> Bool {
        if key.isUnordered { return false }
        if key.name == nil, let primary = definition?.primaryKey, primary.columns == key.columns { return primary.isInOrder }
        // SQLite makes up the name of an index for a constraint, and the key
        // does not have it (https://www.sqlite.org/fileformat2.html#intschema).
        let indexes = (rules?.indexes ?? []).filter { index in
            key.name.map { $0 == index.name }
                ?? (index.name.hasPrefix("sqlite_autoindex_") && index.parts.map(\.text) == key.columns)
        }
        let isSQLite = driver == .sqlite || driver == .libsql
        if isSQLite, indexes.isEmpty { return false }
        return indexes.allSatisfy { index in
            if index.isValid == false { return false }
            return !isSQLite || SQLiteTableText.isInOrder(columns: index.parts.count, options: index.parts.compactMap(\.options))
        }
    }
}

/// The pages of a table, of each partition of a partitioned one, and of each
/// table that inherits from it. A range of pages on the parent would be read
/// in every one of them (PostgreSQL 18.7).
///
/// Only for a login that may select from each of these tables as a whole, and
/// for partitions only where no table of the tree has row security: each is
/// read under its own name, so the rules of the parent do not hold
/// (`ReadableTable`).
struct PagesOfTable: Hashable, Sendable {
    struct Part: Hashable, Sendable {
        let table: TableRef
        /// When the reading began. Rows on later pages came afterwards.
        let pages: Int64
    }

    /// Without those that have no page.
    let parts: [Part]
    /// By the statistics; it only sizes the parts.
    let rowsPerPage: Double

    init(parts: [Part], rowsPerPage: Double) {
        self.parts = parts.filter { $0.pages > 0 }
        self.rowsPerPage = rowsPerPage
    }

    /// How many pages about `rows` rows take.
    func pages(for rows: Int) -> Int64 {
        Int64(min(max(Double(rows) / max(rowsPerPage, 1), 1), Double(Int32.max)))
    }

    /// How many parts of about `rows` rows there are. Each stays in one table.
    func count(ofParts rows: Int) -> Int {
        let size = pages(for: rows)
        return parts.reduce(0) { $0 + Int(($1.pages - 1) / size) + 1 }
    }

    /// Before version 14 PostgreSQL reads the whole table for a range of
    /// pages (https://www.postgresql.org/docs/release/14.0/, observed on
    /// 12.22). The name of the server can stand before its version.
    static func canBeRead(version: String?) -> Bool {
        func isDigit(_ character: Character) -> Bool { character.isASCII && character.isNumber }
        guard let digits = version?.drop(while: { !isDigit($0) }).prefix(while: isDigit), let major = Int(digits) else { return false }
        return major >= 14
    }
}
