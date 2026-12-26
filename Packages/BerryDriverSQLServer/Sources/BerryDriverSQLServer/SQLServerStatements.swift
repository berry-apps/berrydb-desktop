import BerryDriverKit
import Foundation

extension SQLServerDialect {
    /// Each database has a Query Store of its own, from SQL Server 2016 on
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/performance/monitoring-performance-by-using-the-query-store).
    /// Its views are read by the name of the database, so the connection need
    /// not change to it. Tried on SQL Server 2022.
    public var statementStatistics: StatementStatisticsSQL? {
        StatementStatisticsSQL(
            name: "Query Store",
            documentation: { _ in
                URL(string: """
                    https://learn.microsoft.com/en-us/sql/relational-databases/performance/\
                    monitoring-performance-by-using-the-query-store
                    """)!
            },
            checks: { [Self.statementCheck(in: $0)] }, lists: { [Self.statementList($0)] },
            // An object that is not there; a permission that is missing.
            unknown: [208], refusals: [229, 262, 297, 300], privilege: "VIEW DATABASE STATE",
            remedy: { state, database in
                [.off, .paused].contains(state)
                    ? "ALTER DATABASE \(SQLServerDialect().quoteIdentifier(database)) SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE);" : nil
            },
            grant: { privilege, login, database in
                let dialect = SQLServerDialect()
                return "USE \(dialect.quoteIdentifier(database)); GRANT \(privilege) TO \(dialect.quoteIdentifier(login));"
            },
            plan: .stored(.sqlServerShowplanXML, Self.storedPlan)
        )
    }

    /// SQL Server 2022 split the permission
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-query-store-query-transact-sql#permissions);
    /// an earlier one answers NULL for the name it does not know. The options
    /// can be read without it. State 4 records the runs of secondary replicas
    /// too. A store is also read-only when the database is, and 65536 says that
    /// it reached its size
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-database-query-store-options-transact-sql).
    private static func statementCheck(in database: String) -> String {
        let dialect = SQLServerDialect()
        let name = dialect.stringLiteral(database), views = dialect.quoteIdentifier(database) + ".sys"
        return """
            SELECT CASE WHEN \(name) IN ('master', 'tempdb') THEN 'system_database' WHEN p.view_needs IS NOT NULL THEN 'needs_privilege'
                        WHEN o.actual_state IN (2, 4) THEN 'recording' WHEN o.actual_state = 1 THEN 'paused' ELSE 'off' END AS state,
                   COALESCE((SELECT name FROM \(views).database_principals WHERE sid = SUSER_SID()), SUSER_SNAME()) AS login, p.view_needs,
                   CASE WHEN o.readonly_reason & 65536 = 65536 THEN 1 ELSE 0 END AS is_full
            FROM (SELECT CASE WHEN 1 IN (n.new, n.old) THEN NULL WHEN n.new IS NULL THEN 'VIEW DATABASE STATE'
                              ELSE 'VIEW DATABASE PERFORMANCE STATE' END AS view_needs
                  FROM (SELECT HAS_PERMS_BY_NAME(\(name), 'DATABASE', 'VIEW DATABASE PERFORMANCE STATE') AS new,
                               HAS_PERMS_BY_NAME(\(name), 'DATABASE', 'VIEW DATABASE STATE') AS old) n) p
            LEFT JOIN \(views).database_query_store_options o ON 1 = 1
            """
    }

    /// Texts that differ only in their values are apart in the store and
    /// alike in `query_hash`. Times are in microseconds. Whether `"a"` is a
    /// name depends on the session that sent the text: 64 is QUOTED_IDENTIFIER
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-objects/sys-dm-exec-plan-attributes-transact-sql#evaluating-set-options).
    private static func statementList(_ request: StatementRequest) -> String {
        let dialect = SQLServerDialect()
        let views = dialect.quoteIdentifier(request.database) + ".sys"
        return """
            SELECT TOP (\(request.limit)) x.id, t.query_sql_text AS statement, \(dialect.stringLiteral(request.database)) AS db,
                   x.runs, x.seconds, x.average, x.row_total, x.entries,
                   CASE WHEN CONVERT(bigint, c.set_options) & 64 = 64 THEN 1 ELSE 0 END AS quotes_are_names,
                   (SELECT DATEDIFF_BIG(SECOND, '19700101', MIN(start_time)) FROM \(views).query_store_runtime_stats_interval) AS since
            FROM (SELECT CONVERT(varchar(20), q.query_hash, 1) AS id, SUM(r.count_executions) AS runs,
                         SUM(r.avg_duration * r.count_executions) / 1e6 AS seconds,
                         SUM(r.avg_duration * r.count_executions) / SUM(r.count_executions) / 1e6 AS average,
                         SUM(r.avg_rowcount * r.count_executions) AS row_total, COUNT(*) OVER () AS entries, MAX(q.query_id) AS query_id
                  FROM \(views).query_store_runtime_stats r
                  JOIN \(views).query_store_plan p ON p.plan_id = r.plan_id
                  JOIN \(views).query_store_query q ON q.query_id = p.query_id
                  WHERE q.is_internal_query = 0
                  GROUP BY q.query_hash) x
            JOIN \(views).query_store_query q ON q.query_id = x.query_id
            JOIN \(views).query_store_query_text t ON t.query_text_id = q.query_text_id
            LEFT JOIN \(views).query_context_settings c ON c.context_settings_id = q.context_settings_id
            ORDER BY \(request.ordering)
            """
    }

    /// The plan of the last run. `id` is a number in hexadecimal digits.
    @Sendable private static func storedPlan(id: String, database: String) -> String? {
        guard id.wholeMatch(of: /0x[0-9A-Fa-f]{1,16}/) != nil else { return nil }
        let views = SQLServerDialect().quoteIdentifier(database) + ".sys"
        return """
            SELECT TOP (1) p.query_plan FROM \(views).query_store_plan p JOIN \(views).query_store_query q ON q.query_id = p.query_id
            WHERE q.query_hash = \(id) ORDER BY p.last_execution_time DESC
            """
    }
}
