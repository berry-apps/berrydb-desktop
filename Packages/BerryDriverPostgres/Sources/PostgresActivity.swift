import BerryDriverKit

extension PostgresDialect {
    /// `pg_backend_pid()` leaves out only the connection that reads the
    /// list; the app's other sessions are listed and marked by the reader.
    /// `backend_start` is printed as text, so the session's start compares
    /// exactly between two reads. `host()` gives the client's address
    /// without the netmask a cast of `inet` to text appends
    /// (https://www.postgresql.org/docs/current/functions-net.html). The
    /// columns are those of
    /// https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW.
    ///
    /// `end_needs` follows the server's own rule: a superuser's session can
    /// be signalled only by a superuser, any other by a member of its role
    /// or of `pg_signal_backend`
    /// (https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-SIGNAL).
    public func processListSQL() -> String? {
        """
        SELECT a.pid, a.usename AS user, a.datname AS db,
               COALESCE(a.state, a.backend_type) AS state,
               CASE WHEN a.backend_type <> 'client backend' OR a.usesysid IS NULL THEN 'background'
                    WHEN a.wait_event_type = 'Lock' THEN 'waiting' ELSE a.state END AS phase,
               a.query, EXTRACT(EPOCH FROM (now() - a.query_start))::int AS seconds,
               a.application_name AS application, host(a.client_addr) AS client,
               EXTRACT(EPOCH FROM a.backend_start)::text AS session_start,
               EXTRACT(EPOCH FROM a.query_start)::float8 AS statement_start,
               EXTRACT(EPOCH FROM (now() - a.xact_start))::int AS transaction_seconds,
               a.wait_event_type || ': ' || a.wait_event AS wait,
               (a.wait_event_type = 'Lock')::int AS lock_wait,
               CASE WHEN me.rolsuper THEN NULL WHEN r.rolsuper THEN 'superuser'
                    WHEN pg_has_role(a.usesysid, 'USAGE') OR pg_has_role('pg_signal_backend', 'USAGE') THEN NULL
                    ELSE 'pg_signal_backend' END AS end_needs
        FROM pg_stat_activity a
        JOIN pg_roles me ON me.rolname = current_user
        LEFT JOIN pg_roles r ON r.oid = a.usesysid
        WHERE a.pid <> pg_backend_pid() AND a.query IS NOT NULL
        ORDER BY a.query_start DESC NULLS LAST
        """
    }

    /// Progress has a view for each kind of operation
    /// (https://www.postgresql.org/docs/current/progress-reporting.html).
    /// Those for COPY came with version 14, for ANALYZE and base backups
    /// with 13, for index builds and CLUSTER with 12.
    public var activity: ActivitySQL? {
        let builds = """
            SELECT pid, 100.0 * blocks_done / NULLIF(blocks_total, 0) AS progress, phase AS step
            FROM pg_stat_progress_create_index
            UNION ALL
            SELECT pid, 100.0 * heap_blks_scanned / NULLIF(heap_blks_total, 0), phase FROM pg_stat_progress_vacuum
            UNION ALL
            SELECT pid, 100.0 * heap_blks_scanned / NULLIF(heap_blks_total, 0), phase FROM pg_stat_progress_cluster
            """
        let all = builds + "\n" + """
            UNION ALL
            SELECT pid, 100.0 * sample_blks_scanned / NULLIF(sample_blks_total, 0), phase FROM pg_stat_progress_analyze
            UNION ALL
            SELECT pid, 100.0 * backup_streamed / NULLIF(backup_total, 0), phase FROM pg_stat_progress_basebackup
            UNION ALL
            SELECT pid, 100.0 * bytes_processed / NULLIF(bytes_total, 0), command FROM pg_stat_progress_copy
            """
        return ActivitySQL(
            access: """
                SELECT current_user AS login, current_user AS user,
                       CASE WHEN pg_has_role('pg_read_all_stats', 'USAGE') THEN NULL ELSE 'pg_read_all_stats' END AS view_needs
                """,
            progress: [all, builds],
            cancel: { Self.isValidSessionID($0) ? "SELECT pg_cancel_backend(\($0))" : nil },
            grant: { privilege, login in
                // Nothing less than a superuser reaches a superuser's
                // session, and that is no privilege to hand out for it.
                privilege == "superuser" ? nil : "GRANT \(privilege) TO \(PostgresDialect().quoteIdentifier(login));"
            }
        )
    }
}
