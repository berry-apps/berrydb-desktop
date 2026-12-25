import BerryDriverKit
import Foundation
import PostgresNIO

/// Reads the columns of a query as text whose types have no binary form, such
/// as `aclitem` in `pg_class.relacl`.
///
/// PostgresNIO 1.33.0 asks for every column in binary form and has no way to
/// ask for text (`PostgresFrontendMessageEncoder.bind`,
/// https://github.com/vapor/postgres-nio/blob/1.33.0/Sources/PostgresNIO/New/PostgresFrontendMessageEncoder.swift;
/// text results are part of the simple query protocol in
/// https://github.com/vapor/postgres-nio/pull/505). So the server is asked for
/// the columns first, and the query is sent as the table of another one that
/// casts those columns. Remove this once a release lets the caller choose the
/// form of each column.
struct PostgresTextColumns {
    /// The statement that is sent instead of the user's.
    let sql: String
    /// The columns as the user's statement has them.
    let columns: [ColumnMeta]

    /// Whether `sql` looks like one that reads such a column: the columns of
    /// the catalog that hold privileges have names ending in `acl`, and
    /// `SELECT *` or `TABLE` names none. This is a guess to save every other
    /// statement the round trips of asking; one it misses is asked about once
    /// the server has refused it.
    static func mayBeNeeded(by sql: String) -> Bool {
        func has(_ word: String) -> Bool { sql.range(of: word, options: .caseInsensitive) != nil }
        return has("acl") || (has("pg_") && (sql.contains("*") || has("table")))
    }

    /// Returns no rows and runs nothing of `sql`, and tells its columns. The
    /// line break ends a comment behind the statement.
    static func question(about sql: String) -> String {
        "SELECT * FROM (\(body(of: sql))\n) AS berrydb_rows LIMIT 0"
    }

    /// Which of `types` the server writes only as text: those without a send
    /// function, and those made of one, an array, a domain, a row or a range.
    /// An `anyarray`, which only `pg_statistic` and its views have, can hold
    /// arrays of such a type in some of its rows. Verified against PostgreSQL
    /// 16.16 and 19.0.
    static func typesWithoutBinaryForm(among types: Set<UInt32>) -> String {
        """
        WITH RECURSIVE part(root, oid) AS (
          SELECT oid, oid FROM pg_type WHERE oid IN (\(types.sorted().map(String.init).joined(separator: ", ")))
          UNION
          SELECT part.root, inside.oid FROM part JOIN pg_type t ON t.oid = part.oid CROSS JOIN LATERAL (
            SELECT t.typelem AS oid UNION ALL SELECT t.typbasetype
            UNION ALL SELECT rngsubtype FROM pg_range WHERE rngtypid = t.oid
            UNION ALL SELECT atttypid FROM pg_attribute WHERE attrelid = t.typrelid AND attnum > 0 AND NOT attisdropped
          ) inside WHERE inside.oid <> 0
        )
        SELECT DISTINCT part.root::bigint FROM part JOIN pg_type t ON t.oid = part.oid WHERE t.typsend::oid = 0 OR t.oid = 'anyarray'::regtype
        """
    }

    /// Columns are found by position, since a query can have two of one name.
    init(of sql: String, columns: [(name: String, type: PostgresDataType)], asText types: Set<UInt32>) {
        let list = columns.enumerated().map { index, column in
            let cast = types.contains(column.type.rawValue) ? "::text" : ""
            let name = column.name.replacingOccurrences(of: "\"", with: "\"\"")
            return "c\(index)\(cast) AS \"\(name)\""
        }
        let names = columns.indices.map { "c\($0)" }.joined(separator: ", ")
        self.sql = "SELECT \(list.joined(separator: ", ")) FROM (\(Self.body(of: sql))\n) AS berrydb_rows(\(names))"
        self.columns = columns.map { ColumnMeta(name: $0.name, declaredType: String(describing: $0.type)) }
    }

    /// `sql` without the semicolon at its end and the comments behind it. A
    /// semicolon in a text or a comment that looks like the last one leaves
    /// that open, which the server refuses when it is asked for the columns.
    private static func body(of sql: String) -> String {
        let end = sql.range(of: #";(\s|;|--[^\n]*|/\*([^*]|\*(?!/))*\*/)*\z"#, options: .regularExpression)
        return sql[..<(end?.lowerBound ?? sql.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
