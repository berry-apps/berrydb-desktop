import BerryDriverKit
import Foundation

extension PostgresDialect {
    /// The extension keeps its record for the whole server and shows it in the
    /// databases it was created in
    /// (https://www.postgresql.org/docs/current/pgstatstatements.html). Tried
    /// on PostgreSQL 16.16.
    public var statementStatistics: StatementStatisticsSQL? {
        StatementStatisticsSQL(
            name: "pg_stat_statements",
            documentation: { _ in URL(string: "https://www.postgresql.org/docs/current/pgstatstatements.html")! },
            checks: { _ in [Self.statementCheck] }, lists: { [Self.statementList($0)] },
            privilege: "pg_read_all_stats",
            remedy: { state, _ in state == .notInstalled ? "CREATE EXTENSION pg_stat_statements;" : nil },
            grant: { privilege, login, _ in PostgresDialect().activity?.grant(privilege, login) },
            plan: .ofText
        )
    }

    /// Its settings are only there while the library is loaded. A login without
    /// pg_read_all_stats sees what its own roles ran.
    private static let statementCheck = """
        SELECT CASE WHEN l.track IS NULL THEN 'not_loaded' WHEN e.oid IS NULL THEN 'not_installed'
                    WHEN l.track = 'none' THEN 'off' ELSE 'recording' END AS state,
               n.nspname AS schema_name, e.extversion AS version, current_user AS login,
               CASE WHEN pg_has_role('pg_read_all_stats', 'USAGE') THEN NULL ELSE 'pg_read_all_stats' END AS view_needs
        FROM (SELECT max(setting) AS track FROM pg_catalog.pg_settings WHERE name = 'pg_stat_statements.track') l
        LEFT JOIN pg_catalog.pg_extension e ON e.extname = 'pg_stat_statements'
        LEFT JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace
        """

    /// Version 1.8 of the extension renamed the times, and 1.9 brought the
    /// view that says since when it counts
    /// (https://www.postgresql.org/docs/13/release-13.html,
    /// https://www.postgresql.org/docs/14/release-14.html). A statement of
    /// another role has no `queryid` for a login that may not see it.
    private static func statementList(_ request: StatementRequest) -> String {
        let schema = PostgresDialect().quoteIdentifier(request.schema ?? "public")
        let time = request.isAtLeast(1, 8) ? "exec_time" : "time"
        let since = request.isAtLeast(1, 9)
            ? "(SELECT EXTRACT(EPOCH FROM stats_reset)::float8 FROM \(schema).pg_stat_statements_info)" : "NULL::float8"
        return """
            SELECT s.queryid::text AS id, s.query AS statement, d.datname AS db, r.rolname AS login, s.calls AS runs,
                   s.total_\(time) / 1000 AS seconds, s.mean_\(time) / 1000 AS average, s.rows AS row_total,
                   count(*) OVER () AS entries, \(since) AS since
            FROM \(schema).pg_stat_statements s
            LEFT JOIN pg_catalog.pg_database d ON d.oid = s.dbid
            LEFT JOIN pg_catalog.pg_roles r ON r.oid = s.userid
            WHERE s.queryid IS NOT NULL
            ORDER BY \(request.ordering)
            LIMIT \(request.limit)
            """
    }
}
