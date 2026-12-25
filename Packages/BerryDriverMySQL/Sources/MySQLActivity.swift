import BerryDriverKit

extension MySQLDialect {
    /// A sleeping connection has an empty `State`, so its `Command`
    /// ("Sleep") is shown instead. `Time` counts whole seconds in the
    /// current state, which makes `statement_start` exact to a second. The
    /// columns are those of
    /// https://dev.mysql.com/doc/refman/8.4/en/information-schema-processlist-table.html,
    /// https://mariadb.com/kb/en/information-schema-processlist-table/ and
    /// https://dev.mysql.com/doc/refman/8.4/en/information-schema-innodb-trx-table.html.
    ///
    /// A session that waits for a row reads "updating", so the transaction
    /// says that it waits. The second half adds a killed session whose
    /// transaction is still being undone: MySQL 8.4 takes it off the process
    /// list at once, while its locks stay until the end.
    ///
    /// `end_needs` is left empty for a login with a role, whose privileges
    /// `USER_PRIVILEGES` does not have; the server then decides.
    public func processListSQL() -> String? {
        """
        SELECT p.ID AS pid, p.USER AS user, p.DB AS db, COALESCE(NULLIF(p.STATE, ''), p.COMMAND) AS state,
               CASE WHEN t.undoing = 1 THEN 'rolling back' WHEN p.COMMAND = 'Killed' THEN 'killed'
                    WHEN p.USER IN ('system user', 'event_scheduler') OR p.COMMAND IN ('Daemon', 'Connect')
                         OR p.COMMAND LIKE 'Binlog Dump%' THEN 'background'
                    WHEN t.waiting = 1 OR p.STATE LIKE 'Waiting for % lock' THEN 'waiting'
                    WHEN p.COMMAND = 'Sleep' THEN 'idle' ELSE 'active' END AS phase,
               p.INFO AS query, p.TIME AS seconds, p.HOST AS client,
               UNIX_TIMESTAMP() - p.TIME AS statement_start,
               TIMESTAMPDIFF(SECOND, t.started, NOW()) AS transaction_seconds,
               CASE WHEN t.waiting = 1 THEN 'InnoDB: LOCK WAIT' WHEN p.STATE LIKE 'Waiting%' THEN p.STATE END AS wait,
               CASE WHEN t.waiting = 1 OR p.STATE LIKE 'Waiting for % lock' THEN 1 ELSE 0 END AS lock_wait,
               CASE WHEN p.USER = SUBSTRING_INDEX(USER(), '@', 1) OR COALESCE(CURRENT_ROLE(), 'NONE') <> 'NONE'
                         OR EXISTS (SELECT 1 FROM information_schema.USER_PRIVILEGES
                                    WHERE GRANTEE = \(Self.currentGrantee)
                                      AND PRIVILEGE_TYPE IN ('SUPER', 'CONNECTION_ADMIN', 'CONNECTION ADMIN')) THEN NULL
                    WHEN VERSION() LIKE '%MariaDB%' THEN 'CONNECTION ADMIN' ELSE 'CONNECTION_ADMIN' END AS end_needs
        FROM information_schema.PROCESSLIST p
        LEFT JOIN (\(Self.transactionsBySession)) t ON t.id = p.ID
        WHERE p.ID <> CONNECTION_ID()
        UNION ALL
        SELECT t.id, '', NULL, 'ROLLING BACK', 'rolling back', NULL, NULL, NULL, NULL,
               TIMESTAMPDIFF(SECOND, t.started, NOW()), NULL, 0, NULL
        FROM (\(Self.transactionsBySession)) t
        WHERE t.undoing = 1 AND t.id NOT IN (SELECT ID FROM information_schema.PROCESSLIST)
        ORDER BY seconds DESC
        """
    }

    /// A statement can have a second transaction for its own work, so they
    /// are gathered by session. A prepared XA transaction has the id 0.
    private static let transactionsBySession = """
        SELECT trx_mysql_thread_id AS id, MIN(trx_started) AS started, MAX(trx_state = 'LOCK WAIT') AS waiting,
               MAX(trx_state = 'ROLLING BACK') AS undoing
        FROM information_schema.INNODB_TRX WHERE trx_mysql_thread_id <> 0 GROUP BY trx_mysql_thread_id
        """

    /// The signed-in account as `USER_PRIVILEGES.GRANTEE` spells it. A user
    /// name can hold an `@`, a host cannot.
    private static let currentGrantee = """
        CONCAT('''', SUBSTRING(CURRENT_USER(), 1, CHAR_LENGTH(CURRENT_USER()) - CHAR_LENGTH(SUBSTRING_INDEX(CURRENT_USER(), '@', -1)) - 1), \
        '''@''', SUBSTRING_INDEX(CURRENT_USER(), '@', -1), '''')
        """

    /// Without PROCESS the server refuses `INNODB_TRX` with error 1227 and
    /// lists only the sessions of the same user.
    ///
    /// MariaDB reports the progress of long statements in the process list
    /// (https://mariadb.com/kb/en/progress-reporting/), MySQL as stage
    /// events, which a server records only when its administrator turned
    /// them on
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-stage-tables.html).
    public var activity: ActivitySQL? {
        ActivitySQL(
            access: "SELECT CURRENT_USER() AS login, SUBSTRING_INDEX(USER(), '@', 1) AS user, NULL AS view_needs",
            limited: .init(
                sql: """
                    SELECT ID AS pid, USER AS user, DB AS db, COALESCE(NULLIF(STATE, ''), COMMAND) AS state,
                           CASE WHEN COMMAND = 'Killed' THEN 'killed' WHEN STATE LIKE 'Waiting for % lock' THEN 'waiting'
                                WHEN COMMAND = 'Sleep' THEN 'idle' WHEN COMMAND = 'Daemon' THEN 'background' ELSE 'active' END AS phase,
                           INFO AS query, TIME AS seconds, HOST AS client, UNIX_TIMESTAMP() - TIME AS statement_start,
                           CASE WHEN STATE LIKE 'Waiting%' THEN STATE END AS wait,
                           CASE WHEN STATE LIKE 'Waiting for % lock' THEN 1 ELSE 0 END AS lock_wait
                    FROM information_schema.PROCESSLIST
                    WHERE ID <> CONNECTION_ID()
                    ORDER BY TIME DESC
                    """,
                privilege: "PROCESS", refusals: [1227]
            ),
            progress: [
                """
                SELECT ID AS pid, 100 * (STAGE - 1 + PROGRESS / 100) / MAX_STAGE AS progress, STATE AS step
                FROM information_schema.PROCESSLIST WHERE MAX_STAGE > 0
                """,
                """
                SELECT t.PROCESSLIST_ID AS pid, 100 * e.WORK_COMPLETED / NULLIF(e.WORK_ESTIMATED, 0) AS progress, e.EVENT_NAME AS step
                FROM performance_schema.events_stages_current e
                JOIN performance_schema.threads t ON t.THREAD_ID = e.THREAD_ID
                WHERE e.WORK_ESTIMATED > 0
                """,
            ],
            cancel: { Self.isValidSessionID($0) ? "KILL QUERY \($0)" : nil },
            grant: { privilege, login in
                let parts = login.split(separator: "@", omittingEmptySubsequences: false)
                guard let host = parts.last, parts.count > 1 else { return nil }
                let account = MySQLDialect().quotedUserAt(parts.dropLast().joined(separator: "@"), String(host))
                return "GRANT \(privilege) ON *.* TO \(account);"
            }
        )
    }
}
