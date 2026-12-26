import BerryDriverKit

extension SQLServerDialect {
    /// `@@SPID` leaves out only the connection that reads the list; the
    /// app's other sessions are listed and marked by the reader. Sessions
    /// come first and requests second, because a session that opened a
    /// transaction and went idle has no request and can still hold locks. A
    /// session can run several requests at once
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-requests-transact-sql);
    /// the one that is blocked, or else the oldest, stands for it.
    ///
    /// `login_time` is printed in style 126, ISO 8601 with milliseconds, so
    /// the session's start compares exactly between two reads
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/cast-and-convert-transact-sql#date-and-time-styles).
    /// `statement_start` counts seconds since 1970 in UTC from days and the
    /// milliseconds of the day, because `DATEDIFF` returns an `int`, which
    /// seconds since 1970 overflow in 2038, and `DATEDIFF_BIG` needs SQL
    /// Server 2016
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/datediff-big-transact-sql).
    /// The alias `user` is delimited: `USER` is a reserved keyword, which
    /// Transact-SQL takes as an identifier only between delimiters
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql).
    /// The text of a request is its whole batch, which can be a script of
    /// many megabytes, and the list is read again every few seconds. A longer
    /// one ends in an ellipsis.
    public func processListSQL() -> String? {
        """
        SELECT s.session_id AS pid, s.login_name AS [user], DB_NAME(COALESCE(r.database_id, s.database_id)) AS db,
               COALESCE(r.status, s.status) AS state,
               CASE WHEN r.status = 'rollback' OR r.command LIKE 'KILLED%' THEN 'rolling back'
                    WHEN s.is_user_process = 0 THEN 'background'
                    WHEN r.wait_type LIKE 'LCK%' THEN 'waiting'
                    WHEN r.session_id IS NULL THEN 'idle' ELSE 'active' END AS phase,
               CASE WHEN DATALENGTH(t.text) > 8000 THEN LEFT(t.text, 4000) + N'…' ELSE t.text END AS query,
               DATEDIFF(SECOND, b.start_time, GETDATE()) AS seconds,
               s.program_name AS application, s.host_name AS client,
               CONVERT(varchar(33), s.login_time, 126) AS session_start,
               CAST(DATEDIFF(DAY, '19700101', b.start_time) AS float) * 86400
                   + CAST(DATEDIFF(MILLISECOND, CAST(b.start_time AS date), b.start_time) AS float) / 1000
                   + DATEDIFF(SECOND, GETDATE(), GETUTCDATE()) AS statement_start,
               DATEDIFF(SECOND, x.began, GETDATE()) AS transaction_seconds,
               r.wait_type AS wait, CASE WHEN r.wait_type LIKE 'LCK%' THEN 1 ELSE 0 END AS lock_wait,
               r.percent_complete AS progress,
               CASE WHEN HAS_PERMS_BY_NAME(NULL, NULL, 'ALTER ANY CONNECTION') = 1 THEN NULL
                    ELSE 'ALTER ANY CONNECTION' END AS end_needs
        FROM sys.dm_exec_sessions s
        LEFT JOIN (SELECT *, ROW_NUMBER() OVER (PARTITION BY session_id ORDER BY blocking_session_id DESC, start_time) AS place
                   FROM sys.dm_exec_requests) r ON r.session_id = s.session_id AND r.place = 1
        LEFT JOIN (SELECT session_id, MAX(most_recent_sql_handle) AS sql_handle
                   FROM sys.dm_exec_connections GROUP BY session_id) c ON c.session_id = s.session_id
        LEFT JOIN (SELECT st.session_id, MIN(a.transaction_begin_time) AS began
                   FROM sys.dm_tran_session_transactions st
                   JOIN sys.dm_tran_active_transactions a ON a.transaction_id = st.transaction_id
                   GROUP BY st.session_id) x ON x.session_id = s.session_id
        CROSS APPLY (SELECT COALESCE(r.start_time, s.last_request_start_time) AS start_time) b
        OUTER APPLY sys.dm_exec_sql_text(COALESCE(r.sql_handle, c.sql_handle)) t
        WHERE s.session_id <> @@SPID
        ORDER BY b.start_time DESC
        """
    }

    /// Without VIEW SERVER STATE the views of transactions are refused with
    /// error 300 or 297, and the list of sessions holds only the login's
    /// own. SQL Server 2022 asks for VIEW SERVER PERFORMANCE STATE, which
    /// VIEW SERVER STATE includes
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-sessions-transact-sql#permissions).
    /// There is no statement that stops a request of another session and
    /// keeps the session, so no way to cancel is given.
    public var activity: ActivitySQL? {
        ActivitySQL(
            access: """
                SELECT SUSER_SNAME() AS login,
                       CASE WHEN 1 IN (HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE'),
                                       HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER PERFORMANCE STATE'))
                            THEN NULL ELSE 'VIEW SERVER STATE' END AS view_needs
                """,
            limited: .init(
                sql: """
                    SELECT session_id AS pid, login_name AS [user], DB_NAME(database_id) AS db, status AS state,
                           program_name AS application, host_name AS client,
                           CONVERT(varchar(33), login_time, 126) AS session_start
                    FROM sys.dm_exec_sessions WHERE session_id <> @@SPID
                    """,
                privilege: "VIEW SERVER STATE", refusals: [297, 300]
            ),
            lockWaits: [.init([Self.lockWaits], privilege: "VIEW SERVER STATE", refusals: [297, 300])],
            // The list joins several management views and reads the text of
            // each session's statement, which costs more than on the others.
            refreshFloor: .seconds(10),
            // The offsets pick the statement that runs out of its batch
            // (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-exec-text-query-plan-transact-sql).
            plan: .inUse(.init(format: .sqlServerShowplanXML, privilege: "VIEW SERVER STATE", refusals: [297, 300]) {
                Self.isValidSessionID($0) ? """
                    SELECT TOP 1 p.query_plan
                    FROM sys.dm_exec_requests r
                    CROSS APPLY sys.dm_exec_text_query_plan(r.plan_handle, r.statement_start_offset, r.statement_end_offset) p
                    WHERE r.session_id = \($0) AND p.query_plan IS NOT NULL
                    ORDER BY r.blocking_session_id DESC, r.start_time
                    """ : nil
            }),
            grant: { "GRANT \($0) TO \(SQLServerDialect().quoteIdentifier($1));" }
        )
    }

    /// One row for each pair, where `sys.dm_exec_requests` names one blocker
    /// only. Numbers below zero stand for blockers that are no session: -2
    /// is a distributed transaction nobody owns any more
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-os-waiting-tasks-transact-sql).
    ///
    /// The locked object is part of a text. Its name is read from the
    /// catalog without locks, since `OBJECT_NAME` waits for the statement
    /// that changes the table, and only for the connected database.
    ///
    /// The answer is cut at 10,000 pairs, those with a holder first.
    private static let lockWaits = """
        SELECT TOP 10000 w.session_id AS waiter, CASE WHEN w.blocking_session_id > 0 THEN w.blocking_session_id END AS blocker,
               CASE WHEN w.blocking_session_id > 0 THEN 'session' WHEN w.blocking_session_id = -2 THEN 'prepared' ELSE 'other' END AS kind,
               CASE w.blocking_session_id WHEN -3 THEN 'deferred recovery' WHEN -4 THEN 'latch' WHEN -5 THEN 'latch' END AS blocker_name,
               COALESCE(owner.name + '.', '') + o.name AS object,
               CASE WHEN d.kind = 'objectlock' THEN 'table' WHEN d.kind IN ('keylock', 'ridlock') THEN 'row'
                    ELSE REPLACE(d.kind, 'lock', '') END AS lock,
               w.wait_duration_ms / 1000.0 AS wait_seconds,
               CASE WHEN EXISTS (SELECT 1 FROM sys.dm_os_waiting_tasks q
                                 WHERE q.session_id = w.blocking_session_id AND q.resource_address = w.resource_address)
                    THEN 1 ELSE 0 END AS queued
        FROM sys.dm_os_waiting_tasks w
        CROSS APPLY (SELECT LEFT(w.resource_description, CHARINDEX(' ', w.resource_description + ' ') - 1) AS kind,
                            CHARINDEX(' dbid=', w.resource_description) AS db_at,
                            CHARINDEX(' objid=', w.resource_description) AS object_at,
                            CHARINDEX(' associatedObjectId=', w.resource_description) AS part_at) d
        CROSS APPLY (SELECT CASE WHEN d.db_at > 0 THEN SUBSTRING(w.resource_description, d.db_at + 6, 20) END + ' ' AS db,
                            CASE WHEN d.object_at > 0 THEN SUBSTRING(w.resource_description, d.object_at + 7, 20) END + ' ' AS object,
                            CASE WHEN d.part_at > 0 THEN SUBSTRING(w.resource_description, d.part_at + 20, 25) END + ' ' AS part) n
        LEFT JOIN sys.partitions p WITH (NOLOCK)
               ON d.kind <> 'objectlock' AND p.hobt_id = TRY_CAST(LEFT(n.part, CHARINDEX(' ', n.part)) AS bigint)
              AND TRY_CAST(LEFT(n.db, CHARINDEX(' ', n.db)) AS int) = DB_ID()
        LEFT JOIN sys.objects o WITH (NOLOCK)
               ON o.object_id = CASE WHEN d.kind = 'objectlock' THEN TRY_CAST(LEFT(n.object, CHARINDEX(' ', n.object)) AS int) ELSE p.object_id END
              AND TRY_CAST(LEFT(n.db, CHARINDEX(' ', n.db)) AS int) = DB_ID()
        LEFT JOIN sys.schemas owner WITH (NOLOCK) ON owner.schema_id = o.schema_id
        WHERE w.wait_type LIKE 'LCK%' AND w.blocking_session_id IS NOT NULL AND w.blocking_session_id <> w.session_id
        ORDER BY queued
        """
}
