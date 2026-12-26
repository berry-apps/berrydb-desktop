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
    /// Before membership counts, it names pg_read_all_stats for a session
    /// that is shown without the time it began: without that role the view
    /// gives neither this nor the statement of another role's session
    /// (`pg_stat_get_activity` in
    /// https://github.com/postgres/postgres/blob/REL_16_STABLE/src/backend/utils/adt/pgstatfuncs.c),
    /// and a signal by pid alone could reach a later session with the same
    /// pid.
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
                    WHEN a.backend_start IS NULL THEN 'pg_read_all_stats'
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
                SELECT current_user AS login,
                       CASE WHEN pg_has_role('pg_read_all_stats', 'USAGE') THEN NULL ELSE 'pg_read_all_stats' END AS view_needs
                """,
            progress: [all, builds],
            lockWaits: [.init([Self.lockWaits(since: "w.waitstart"), Self.lockWaits(since: "NULL::timestamptz")])],
            cancel: { Self.isValidSessionID($0) ? "SELECT pg_cancel_backend(\($0))" : nil },
            plan: .estimate(
                check: { Self.isValidSessionID($0) ? Self.statementCheck(id: $0) : nil },
                searchPath: "SELECT array_to_string(current_schemas(false), ', ')"
            ),
            grant: { privilege, login in
                // Nothing less than a superuser reaches a superuser's
                // session, and that is no privilege to hand out for it.
                privilege == "superuser" ? nil : "GRANT \(privilege) TO \(PostgresDialect().quoteIdentifier(login));"
            }
        )
    }

    /// A statement is cut to `track_activity_query_size` bytes, of which one
    /// ends the text, and before a character that does not fit whole
    /// (`pgstat_clip_activity` in
    /// https://github.com/postgres/postgres/blob/REL_16_STABLE/src/backend/utils/activity/backend_status.c).
    /// A character has up to four bytes, so a text that is that much shorter
    /// may have been cut as well. `plan_cache_mode`, which a plan without
    /// values takes, is there from version 12 on
    /// (https://www.postgresql.org/docs/12/release-12.html).
    private static func statementCheck(id: String) -> String {
        """
        SELECT (octet_length(a.query) < s.setting::int - 4)::int AS is_whole,
               (current_setting('server_version_num')::int >= 120000)::int AS plans_placeholders
        FROM pg_stat_activity a, pg_settings s
        WHERE a.pid = \(id) AND s.name = 'track_activity_query_size'
        """
    }

    /// `pg_blocking_pids` also names those who wait further ahead, and says
    /// 0 for a prepared transaction, whose locks have no pid
    /// (https://www.postgresql.org/docs/current/functions-info.html#FUNCTIONS-INFO-SESSION).
    /// Its call briefly takes the lock manager's own locks, so each waiting
    /// session is asked about once.
    ///
    /// A session that waits for a row waits for the transaction that changed
    /// it and holds a lock on the row meanwhile, which names the table
    /// (https://www.postgresql.org/docs/current/view-pg-locks.html). Only
    /// names of the connected database can be read. `waitstart` came with
    /// version 14.
    ///
    /// The answer is cut at 10,000 pairs, those with a holder first: of
    /// sessions that queue for one lock each is paired with every one ahead.
    private static func lockWaits(since: String) -> String {
        """
        WITH locks AS (
            SELECT l.*, ROW(l.locktype, l.database, l.relation, l.page, l.tuple, l.virtualxid, l.transactionid,
                            l.classid, l.objid, l.objsubid)::text AS tag
            FROM pg_locks l
        ), waits AS (
            SELECT DISTINCT w.pid, w.tag, w.locktype, w.database, w.relation, \(since) AS since, b.pid AS blocker
            FROM (SELECT *, pg_blocking_pids(pid) AS blockers FROM locks WHERE NOT granted) w
            CROSS JOIN LATERAL unnest(w.blockers) AS b(pid)
        )
        SELECT w.pid AS waiter, NULLIF(w.blocker, 0) AS blocker, CASE WHEN w.blocker = 0 THEN 'prepared' ELSE 'session' END AS kind,
               (SELECT min(p.gid) FROM locks h
                JOIN locks x ON x.virtualtransaction = h.virtualtransaction AND x.pid IS NULL AND x.locktype = 'transactionid'
                JOIN pg_prepared_xacts p ON p.transaction = x.transactionid
                WHERE w.blocker = 0 AND h.pid IS NULL AND h.tag = w.tag) AS blocker_name,
               (SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE c.oid = COALESCE(w.relation, (SELECT min(t.relation::bigint)::oid FROM locks t WHERE t.pid = w.pid AND t.locktype = 'tuple'))
                  AND w.database IS NOT DISTINCT FROM CASE WHEN w.relation IS NULL THEN w.database ELSE d.oid END) AS object,
               CASE WHEN w.locktype IN ('tuple', 'transactionid') THEN 'row' WHEN w.locktype = 'relation' THEN 'table'
                    ELSE w.locktype END AS lock,
               EXTRACT(EPOCH FROM (clock_timestamp() - w.since))::float8 AS wait_seconds,
               (EXISTS (SELECT 1 FROM locks q WHERE q.pid = w.blocker AND q.tag = w.tag AND NOT q.granted)
                AND NOT EXISTS (SELECT 1 FROM locks q WHERE q.pid = w.blocker AND q.tag = w.tag AND q.granted))::int AS queued
        FROM waits w JOIN pg_database d ON d.datname = current_database()
        ORDER BY queued
        LIMIT 10000
        """
    }
}
