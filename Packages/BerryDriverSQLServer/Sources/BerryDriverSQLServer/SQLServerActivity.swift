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
                SELECT SUSER_SNAME() AS login, SUSER_SNAME() AS [user],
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
            grant: { "GRANT \($0) TO \(SQLServerDialect().quoteIdentifier($1));" }
        )
    }
}
