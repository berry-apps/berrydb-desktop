import BerryDriverKit
import Foundation

/// Reads rows of a table by primary key after a save, so that a grid shows
/// what the server made of the values it sent: defaults, triggers, rounding.
public enum SavedRowReader {
    /// One row and the columns it came with, which on DynamoDB are those of
    /// the item.
    public struct Row: Equatable, Sendable {
        public let columns: [String]
        public let values: [BerryValue]

        public init(columns: [String], values: [BerryValue]) {
            self.columns = columns
            self.values = values
        }

        /// Nil when the row has no such column.
        public func value(of column: String) -> BerryValue? {
            guard let index = columns.firstIndex(of: column)
                ?? columns.firstIndex(where: { $0.caseInsensitiveCompare(column) == .orderedSame }),
                index < values.count
            else { return nil }
            return values[index]
        }
    }

    /// The key of a row that was inserted with `values`, for `rows`. Nil when
    /// the table has none or the server filled in part of it.
    ///
    /// Text typed into a new row becomes a number when it looks like one,
    /// whatever the column is. As a number it cannot be compared with a text
    /// column on PostgreSQL, and on MySQL and SQL Server the column would be
    /// converted instead, so it is written as text, which each of them reads
    /// as the column's type. SQLite converts the number itself
    /// (https://www.sqlite.org/datatype3.html#type_conversions_prior_to_comparison)
    /// and DynamoDB converts nothing.
    public static func key(
        ofInserted values: ChangeSet.RowKey, in changes: ChangeSet, driver: DriverID?
    ) -> ChangeSet.RowKey? {
        guard changes.canEdit else { return nil }
        let keepsType = switch driver {
        case .sqlite, .libsql, .dynamodb: true
        default: false
        }
        var key: ChangeSet.RowKey = [:]
        for column in changes.pkColumns {
            guard let value = values.first(where: { $0.key.caseInsensitiveCompare(column) == .orderedSame })?.value,
                  !value.isNull
            else { return nil }
            key[column] = keepsType ? value : comparable(value)
        }
        return key
    }

    /// Enough to save most round trips, and far from the 1000 levels an
    /// expression may nest in SQLite, where each OR is one
    /// (https://www.sqlite.org/limits.html#max_expr_depth).
    static let keysPerStatement = 100

    /// The rows with `keys`, by position in `keys`. A row that is not found
    /// is left out. The reads are not recorded in the query history: the user
    /// wrote none of them. Inside an open transaction they run behind a
    /// savepoint, since on PostgreSQL a failed read would end it.
    public static func rows(
        withKeys keys: [ChangeSet.RowKey], of changes: ChangeSet, on session: Session
    ) async throws -> [Int: Row] {
        guard !keys.isEmpty else { return [:] }
        let session = session.requiring(database: changes.table.catalog)
        var options = TransactionScope.Options(recordHistory: false)
        options.joinsOnly = true
        return try await TransactionScope.run(on: session, options: options) { _ -> ([Int: Row], TransactionScope.End) in
            // A SELECT whose WHERE clause is not an equality on the partition
            // key reads, and bills, the whole table
            // (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/ql-reference.select.html).
            let size = session.config.driver == .dynamodb ? 1 : keysPerStatement
            var found: [Int: Row] = [:]
            for start in stride(from: 0, to: keys.count, by: size) {
                let chunk = Array(start..<min(start + size, keys.count))
                try await read(chunk, of: keys, changes: changes, on: session, into: &found)
            }
            return (found, .commit)
        }.value
    }

    /// Reads the rows of `chunk`, positions in `keys`, and puts each at its
    /// key. A key the user typed can be stored in another form, such as a
    /// padded `CHAR` or another letter case. When a row comes back that no
    /// key explains, the keys still without one are read one by one, where
    /// the row that comes back is the one asked for.
    private static func read(
        _ chunk: [Int], of keys: [ChangeSet.RowKey], changes: ChangeSet, on session: Session,
        into found: inout [Int: Row]
    ) async throws {
        let rows = try await select(chunk.map { keys[$0] }, changes: changes, on: session)
        if chunk.count == 1 {
            if rows.count == 1 { found[chunk[0]] = rows[0] }
            return
        }
        var positions: [[BerryValue]: Int] = [:]
        for position in chunk {
            positions[changes.pkColumns.map { comparable(keys[position][$0] ?? .null) }] = position
        }
        var hasUnexplainedRow = false
        for row in rows {
            let key = changes.pkColumns.map { comparable(row.value(of: $0) ?? .null) }
            if let position = positions[key] { found[position] = row } else { hasUnexplainedRow = true }
        }
        guard hasUnexplainedRow else { return }
        for position in chunk where found[position] == nil {
            let rows = try await select([keys[position]], changes: changes, on: session)
            if rows.count == 1 { found[position] = rows[0] }
        }
    }

    /// The value as text where typing it gives another case than the server:
    /// a typed `7` is a number, and text in a `varchar` column. Other values
    /// stay as they are, since their text is shortened or rounded.
    private static func comparable(_ value: BerryValue) -> BerryValue {
        switch value {
        case .int, .double, .decimal, .bool, .uuid: .text(value.displayString ?? "")
        default: value
        }
    }

    private static func select(
        _ keys: [ChangeSet.RowKey], changes: ChangeSet, on session: Session
    ) async throws -> [Row] {
        let dialect = session.dialect
        let conditions = keys.map { changes.whereClause(pk: $0, dialect: dialect) }
        let sql = dialect.select(
            from: changes.table,
            whereClause: conditions.count == 1 ? conditions[0] : conditions.map { "(\($0))" }.joined(separator: " OR "),
            orderBy: nil, limit: nil
        )
        var columns: [String] = []
        var rows: [Row] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows += batch.map { Row(columns: columns, values: $0) }
            case .complete: break
            }
        }
        // A stream that is cancelled ends without an error.
        try Task.checkCancellation()
        return rows
    }
}
