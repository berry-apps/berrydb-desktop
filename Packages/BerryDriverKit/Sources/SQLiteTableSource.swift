import Foundation

/// Everything that is lost with a SQLite table and has to be made again when
/// a copy takes its place.
package struct SQLiteTableSource: Sendable, Hashable {
    package enum Obstacle: Sendable, Hashable {
        /// Its module decides what its columns are, or it holds the data of
        /// such a table.
        case virtualTable
        /// The statement in the catalog was not understood to its last word.
        case unreadable
        /// This connection has a temporary object that would go with the
        /// table, or that takes its name.
        case temporaryObject
    }

    package struct Reference: Sendable, Hashable {
        package let table: String
        /// Those of the referenced table.
        package let columns: Set<String>
    }

    /// The CREATE TABLE statement.
    package var sql: String
    /// Without generated columns, which no statement may write to.
    package let writtenColumns: [String]
    /// The statements of its indexes and then of its triggers, each in the
    /// order they were made in.
    package let followers: [String]
    /// The foreign keys of other tables to it.
    package let references: [Reference]
    /// One that nothing in the file has yet.
    package let temporaryName: String
    /// Whether ALTER TABLE can set and drop NOT NULL.
    package let changesNullRule: Bool
    package let obstacle: Obstacle?

    package init(
        sql: String, writtenColumns: [String], followers: [String] = [], references: [Reference] = [], temporaryName: String,
        changesNullRule: Bool = false, obstacle: Obstacle? = nil
    ) {
        self.sql = sql
        self.writtenColumns = writtenColumns
        self.followers = followers
        self.references = references
        self.temporaryName = temporaryName
        self.changesNullRule = changesNullRule
        self.obstacle = obstacle
    }
}

/// An introspector of a file whose tables may be copied and replaced. libSQL
/// keeps the same catalog and is not one: a server decides there on its own
/// what a connection may set and when a transaction ends.
package protocol TableSourceReading: Sendable {
    /// Nil for a table that is not there.
    func tableSource(of ref: TableRef) async throws -> SQLiteTableSource?
}

package struct SQLiteTableSourceReader: Sendable {
    private let query: SQLiteKeys.Query
    private let dialect: any SQLDialect

    package init(dialect: any SQLDialect, query: @escaping SQLiteKeys.Query) {
        self.dialect = dialect
        self.query = query
    }

    package func source(of table: String) async throws -> SQLiteTableSource? {
        let name = dialect.stringLiteral(table)
        guard let sql = try await query("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = \(name)").first?.text(0) else {
            return nil
        }
        let version = try await query("SELECT sqlite_version()").first?.text(0) ?? ""
        let followers = try await query(
            """
            SELECT sql FROM sqlite_schema
            WHERE type IN ('index', 'trigger') AND tbl_name = \(name) COLLATE NOCASE AND sql IS NOT NULL
            ORDER BY type, rowid
            """
        )
        // Generated columns have 2 or 3 in the last field
        // (https://www.sqlite.org/pragma.html#pragma_table_xinfo).
        let columns = try await query("PRAGMA table_xinfo(\(dialect.quoteIdentifier(table)))")
        let keys = try await SQLiteKeys(dialect: dialect, query: query).foreignKeys(.touching([TableRef(name: table)]))
        let ownKeys = keys.filter { $0.source.name == table }.count
        let isRead = Self.agrees(SQLiteTableText(sql), with: columns, keys: ownKeys)
        let found = try await obstacle(of: name) ?? (isRead ? nil : .unreadable)
        return SQLiteTableSource(
            sql: sql, writtenColumns: columns.filter { $0.last == .int(0) }.compactMap { $0.text(1) },
            followers: followers.compactMap { $0.text(0) },
            references: keys.filter { $0.target.name == table && $0.source.name != table }.map {
                .init(table: $0.source.name, columns: Set($0.pairs.compactMap(\.referencedColumn)))
            },
            temporaryName: try await freeName(for: table), changesNullRule: Self.changesNullRule(version), obstacle: found
        )
    }

    /// `ALTER COLUMN … SET NOT NULL` came with 3.53.0
    /// (https://www.sqlite.org/lang_altertable.html).
    static func changesNullRule(_ version: String) -> Bool {
        let numbers = version.split(separator: ".").compactMap { Int($0) }
        return !numbers.isEmpty && !numbers.lexicographicallyPrecedes([3, 53])
    }

    private func obstacle(of name: String) async throws -> SQLiteTableSource.Obstacle? {
        // `virtual`, or `shadow` for a table that holds the data of one
        // (https://www.sqlite.org/pragma.html#pragma_table_list).
        let kind = try await query("SELECT type FROM pragma_table_list(\(name)) WHERE schema = 'main'").first?.text(0)
        if kind != "table" { return .virtualTable }
        // A trigger here goes with the table and is in no file, and a table
        // or a view here is the one that a statement without a schema means
        // (https://www.sqlite.org/lang_naming.html).
        let others = try await query(
            "SELECT 1 FROM sqlite_temp_schema WHERE (name = \(name) COLLATE NOCASE OR tbl_name = \(name) COLLATE NOCASE) LIMIT 1"
        )
        return others.isEmpty ? nil : .temporaryObject
    }

    /// Whether the text was read as SQLite reads it. A difference means that
    /// a part was taken for another one.
    static func agrees(_ text: SQLiteTableText?, with columns: [[BerryValue]], keys: Int) -> Bool {
        guard let text, text.columnNames == columns.compactMap({ $0.text(1) }), text.foreignKeys.count == keys else { return false }
        func plain(_ type: String) -> String { type.filter { !$0.isWhitespace }.uppercased() }
        for column in columns {
            guard let name = column.text(1), let type = text.typeName(of: name), plain(type) == plain(column.text(2) ?? "") else { return false }
        }
        let key = columns
            .compactMap { row in row.integer(5).flatMap { place in row.text(1).map { (place: place, name: $0) } } }
            .filter { $0.place > 0 }
            .sorted { $0.place < $1.place }
        return (text.primaryKey?.columns ?? []) == key.map(\.name)
    }

    private func freeName(for table: String) async throws -> String {
        let base = "berrydb_new_" + table
        let taken = Set(
            try await query("SELECT lower(name) FROM sqlite_schema WHERE name LIKE 'berrydb\\_new\\_%' ESCAPE '\\'").compactMap { $0.text(0) }
        )
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base)_\(number)"
            number += 1
        }
        return name
    }
}
