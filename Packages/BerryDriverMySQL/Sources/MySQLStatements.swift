import BerryDriverKit
import Foundation

extension MySQLDialect {
    /// The Performance Schema counts statements that differ only in their
    /// values as one, by schema
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-statement-summary-tables.html).
    /// It is on in MySQL and off in MariaDB unless the server's configuration
    /// says otherwise
    /// (https://mariadb.com/kb/en/performance-schema-overview/). Tried on
    /// MySQL 8.4.13 and MariaDB 11.8.10.
    public var statementStatistics: StatementStatisticsSQL? {
        StatementStatisticsSQL(
            name: "Performance Schema",
            documentation: { version in
                let page = version?.contains("MariaDB") == true
                    ? "https://mariadb.com/kb/en/performance-schema-overview/"
                    : "https://dev.mysql.com/doc/refman/8.4/en/performance-schema-statement-summary-tables.html"
                return URL(string: page)!
            },
            checks: { _ in Self.statementChecks }, lists: Self.statementLists,
            // An unknown column; an access that is denied to a database, to a
            // table and for want of a privilege.
            unknown: [1054], refusals: [1044, 1142, 1227], privilege: "SELECT ON performance_schema.*",
            remedy: { state, _ in
                state == .notGrouped
                    ? "UPDATE performance_schema.setup_consumers SET ENABLED = 'YES' WHERE NAME = 'statements_digest';" : nil
            },
            grant: { privilege, login, _ in MySQLDialect().activity?.grant(privilege, login) },
            plan: .ofSample
        )
    }

    /// Every login may read the first one.
    private static let statementChecks = [
        """
        SELECT CASE WHEN @@performance_schema THEN 'recording' ELSE 'off' END AS state, VERSION() AS version, CURRENT_USER() AS login
        """,
        """
        SELECT CASE WHEN ENABLED = 'YES' THEN 'recording' ELSE 'not_grouped' END AS state
        FROM performance_schema.setup_consumers WHERE NAME = 'statements_digest'
        """,
    ]

    /// Times are in picoseconds. MySQL keeps one statement of each kind with
    /// its values, up to a length that a setting names. One that is longer ends
    /// in three dots, which take the place of its last three characters, so its
    /// length in bytes says nothing (`format_sqltext` in
    /// https://github.com/mysql/mysql-server/blob/8.4/storage/perfschema/table_helper.cc).
    /// MariaDB does not have the column.
    ///
    /// Once the table is full, the server counts every further kind of
    /// statement in one row without a digest
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-statement-summary-tables.html).
    /// It is no statement, so its numbers come beside the list.
    private static func statementLists(_ request: StatementRequest) -> [String] {
        let samples = [
            """
            , QUERY_SAMPLE_TEXT AS sample, RIGHT(QUERY_SAMPLE_TEXT, 3) = '...' AS is_sample_cut
            """,
            "",
        ]
        return samples.map { sample in
            """
            SELECT DIGEST AS id, DIGEST_TEXT AS statement, SCHEMA_NAME AS db, COUNT_STAR AS runs,
                   SUM_TIMER_WAIT / 1e12 AS seconds, AVG_TIMER_WAIT / 1e12 AS average, SUM_ROWS_SENT + SUM_ROWS_AFFECTED AS row_total,
                   (SELECT COUNT(DIGEST) FROM performance_schema.events_statements_summary_by_digest) AS entries,
                   (SELECT UNIX_TIMESTAMP(MIN(FIRST_SEEN)) FROM performance_schema.events_statements_summary_by_digest) AS since,
                   rest_runs, rest_seconds, rest_rows\(sample)
            FROM performance_schema.events_statements_summary_by_digest
            CROSS JOIN (SELECT SUM(COUNT_STAR) AS rest_runs, SUM(SUM_TIMER_WAIT) / 1e12 AS rest_seconds,
                               SUM(SUM_ROWS_SENT + SUM_ROWS_AFFECTED) AS rest_rows
                        FROM performance_schema.events_statements_summary_by_digest WHERE DIGEST IS NULL) rest
            WHERE DIGEST IS NOT NULL
            ORDER BY \(request.ordering)
            LIMIT \(request.limit)
            """
        }
    }
}
