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
    /// list at once, while its locks stay until the end. MariaDB 11.8 keeps
    /// it on the list with the state "Rollback", which counts as well.
    ///
    /// A read of `INNODB_TRX` that closely follows another gets the same
    /// answer again. Observed on MySQL 8.4.13 and MariaDB 11.8.10: read 23 ms
    /// and 28 ms after a KILL the transaction was still RUNNING, 0.15 s
    /// later ROLLING BACK; read every 25 ms, a transaction that was being
    /// undone kept its state and its count of rows for 0.8 s, while read
    /// every 0.15 s one of as many rows was gone after 0.3 s. Right after a KILL
    /// MySQL therefore has the session in neither half, and a caller that
    /// follows a session leaves more than 0.15 s between two reads.
    ///
    /// `end_needs` is left empty for a login with a role, whose privileges
    /// `USER_PRIVILEGES` does not have; the server then decides.
    public func processListSQL() -> String? {
        """
        SELECT p.ID AS pid, p.USER AS user, p.DB AS db, COALESCE(NULLIF(p.STATE, ''), p.COMMAND) AS state,
               CASE WHEN t.undoing = 1 OR p.STATE = 'Rollback' THEN 'rolling back' WHEN p.COMMAND = 'Killed' THEN 'killed'
                    WHEN p.USER IN ('system user', 'event_scheduler') OR p.COMMAND IN ('Daemon', 'Connect')
                         OR p.COMMAND LIKE 'Binlog Dump%' THEN 'background'
                    WHEN t.waiting = 1 OR p.STATE LIKE 'Waiting for % lock' THEN 'waiting'
                    WHEN p.COMMAND = 'Sleep' THEN 'idle' ELSE 'active' END AS phase,
               \(Self.start(of: "p.INFO")) AS query, p.TIME AS seconds, p.HOST AS client,
               UNIX_TIMESTAMP() - p.TIME AS statement_start,
               TIMESTAMPDIFF(SECOND, t.started, \(Self.systemNow)) AS transaction_seconds,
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
               TIMESTAMPDIFF(SECOND, t.started, \(Self.systemNow)), NULL, 0, NULL
        FROM (\(Self.transactionsBySession)) t
        WHERE t.undoing = 1 AND t.id NOT IN (SELECT ID FROM information_schema.PROCESSLIST)
        ORDER BY seconds DESC
        """
    }

    /// The list is read every few seconds, and an import has statements of
    /// many megabytes.
    private static func start(of statement: String) -> String {
        "CASE WHEN CHAR_LENGTH(\(statement)) > 4000 THEN CONCAT(LEFT(\(statement), 4000), '…') ELSE \(statement) END"
    }

    /// The clock `INNODB_TRX` writes its times by, which is that of the
    /// server's system (`field_store_time_t` in
    /// https://github.com/mysql/mysql-server/blob/8.4/storage/innobase/handler/i_s.cc).
    /// `NOW()` follows the `time_zone` of the session, which a server can
    /// set apart from its system's, and an age counted from it would be off
    /// by the hours between the two. Where the zone cannot be converted,
    /// `CONVERT_TZ` answers NULL and `NOW()` is all there is.
    private static let systemNow = "COALESCE(CONVERT_TZ(NOW(), @@session.time_zone, 'SYSTEM'), NOW())"

    /// A statement can have a second transaction for its own work, so they
    /// are gathered by session. A transaction without a session has the id 0.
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
            access: "SELECT CURRENT_USER() AS login, NULL AS view_needs",
            limited: .init(
                sql: """
                    SELECT ID AS pid, USER AS user, DB AS db, COALESCE(NULLIF(STATE, ''), COMMAND) AS state,
                           CASE WHEN STATE = 'Rollback' THEN 'rolling back' WHEN COMMAND = 'Killed' THEN 'killed'
                                WHEN STATE LIKE 'Waiting for % lock' THEN 'waiting'
                                WHEN COMMAND = 'Sleep' THEN 'idle' WHEN COMMAND = 'Daemon' THEN 'background' ELSE 'active' END AS phase,
                           \(Self.start(of: "INFO")) AS query, TIME AS seconds, HOST AS client, UNIX_TIMESTAMP() - TIME AS statement_start,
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
            lockWaits: [
                .init([Self.rowWaits, Self.rowWaitsOfMariaDB], privilege: Self.selectOnLockTables, refusals: [1142]),
                .init(
                    [Self.tableWaits], privilege: Self.selectOnLockTables, refusals: [1142],
                    unrecorded: "SELECT 1 AS off FROM DUAL WHERE @@performance_schema = 0"
                ),
            ],
            cancel: { Self.isValidSessionID($0) ? "KILL QUERY \($0)" : nil },
            // https://dev.mysql.com/doc/refman/8.4/en/explain-for-connection.html
            // and https://mariadb.com/kb/en/explain/, from MariaDB 10.9 on.
            plan: .inUse(.init(format: .mysqlJSON, privilege: "PROCESS", refusals: [1045, 1227]) {
                Self.isValidSessionID($0) ? "EXPLAIN FORMAT=JSON FOR CONNECTION \($0)" : nil
            }),
            grant: { privilege, login in
                let parts = login.split(separator: "@", omittingEmptySubsequences: false)
                guard let host = parts.last, parts.count > 1 else { return nil }
                let account = MySQLDialect().quotedUserAt(parts.dropLast().joined(separator: "@"), String(host))
                return "GRANT \(privilege)\(privilege == Self.selectOnLockTables ? "" : " ON *.*") TO \(account);"
            }
        )
    }

    private static let selectOnLockTables = "SELECT ON performance_schema.*"

    /// A transaction that blocks and has the thread id 0 belongs to no
    /// session (`fill_trx_row` in
    /// https://github.com/mysql/mysql-server/blob/8.4/storage/innobase/trx/trx0i_s.cc):
    /// a prepared XA transaction whose session ended, or one the server
    /// rolls back by itself, which its state tells and is shown by. A
    /// prepared one gets no name: InnoDB's number of it is not the name
    /// `XA ROLLBACK` takes; `XA RECOVER` lists that
    /// (https://dev.mysql.com/doc/refman/8.4/en/xa-statements.html).
    private static let blockerWithoutSession = """
        CASE WHEN b.trx_mysql_thread_id <> 0 THEN 'session' WHEN b.trx_state = 'ROLLING BACK' THEN 'other' ELSE 'prepared' END AS kind,
               CASE WHEN b.trx_mysql_thread_id = 0 AND b.trx_state = 'ROLLING BACK' THEN b.trx_state END AS blocker_name
        """

    /// A session waiting for a row, with each transaction that holds it or
    /// waits further ahead
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-data-lock-waits-table.html).
    /// The answer is cut at 10,000 pairs, those with a holder first.
    private static let rowWaits = """
        SELECT r.trx_mysql_thread_id AS waiter, NULLIF(b.trx_mysql_thread_id, 0) AS blocker, \(blockerWithoutSession),
               CONCAT(l.OBJECT_SCHEMA, '.', l.OBJECT_NAME) AS object, IF(l.LOCK_TYPE = 'RECORD', 'row', 'table') AS `lock`,
               TIMESTAMPDIFF(SECOND, r.trx_wait_started, \(systemNow)) AS wait_seconds, h.LOCK_STATUS = 'WAITING' AS queued
        FROM performance_schema.data_lock_waits w
        JOIN information_schema.INNODB_TRX r ON r.trx_id = w.REQUESTING_ENGINE_TRANSACTION_ID
        JOIN information_schema.INNODB_TRX b ON b.trx_id = w.BLOCKING_ENGINE_TRANSACTION_ID
        LEFT JOIN performance_schema.data_locks l ON l.ENGINE_LOCK_ID = w.REQUESTING_ENGINE_LOCK_ID AND l.ENGINE = w.ENGINE
        LEFT JOIN performance_schema.data_locks h ON h.ENGINE_LOCK_ID = w.BLOCKING_ENGINE_LOCK_ID AND h.ENGINE = w.ENGINE
        ORDER BY queued
        LIMIT 10000
        """

    /// The same on MariaDB, and on MySQL before 8.0
    /// (https://mariadb.com/kb/en/information-schema-innodb_lock_waits-table/).
    private static let rowWaitsOfMariaDB = """
        SELECT r.trx_mysql_thread_id AS waiter, NULLIF(b.trx_mysql_thread_id, 0) AS blocker, \(blockerWithoutSession),
               REPLACE(l.lock_table, '`', '') AS object, IF(l.lock_type = 'RECORD', 'row', 'table') AS `lock`,
               TIMESTAMPDIFF(SECOND, r.trx_wait_started, \(systemNow)) AS wait_seconds,
               COALESCE(w.blocking_lock_id = b.trx_requested_lock_id, 0) AS queued
        FROM information_schema.INNODB_LOCK_WAITS w
        JOIN information_schema.INNODB_TRX r ON r.trx_id = w.requesting_trx_id
        JOIN information_schema.INNODB_TRX b ON b.trx_id = w.blocking_trx_id
        LEFT JOIN information_schema.INNODB_LOCKS l ON l.lock_id = w.requested_lock_id
        ORDER BY queued
        LIMIT 10000
        """

    /// A session waiting for the definition of a table, or for a table to be
    /// free for a change of it. The server lists the locks and not who waits
    /// for whom, so those are paired that exclude each other by the server's
    /// own rules
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-metadata-locks-table.html,
    /// `MDL_lock::MDL_object_lock` in sql/mdl.cc).
    ///
    /// A request that waits itself is in the way of another only where the
    /// server serves it first, which it does an exclusive one before every
    /// kind but SHARED_HIGH_PRIO (the matrix of waiting requests in the same
    /// file). Two that wait are so never each in the other's way, which
    /// would read as a deadlock while a third session holds the table.
    ///
    /// The last row says that the server does not record these locks, which
    /// is how MariaDB comes: its performance schema and this instrument in
    /// it are both off
    /// (https://mariadb.com/kb/en/performance-schema-overview/). Where the
    /// table is refused to the login, `@@performance_schema` says whether a
    /// privilege would get it an answer.
    private static let tableWaits = """
        SELECT wt.PROCESSLIST_ID AS waiter, ht.PROCESSLIST_ID AS blocker, CASE WHEN ht.THREAD_ID IS NULL THEN 'prepared' WHEN ht.PROCESSLIST_ID IS NULL THEN 'other' ELSE 'session' END AS kind,
               NULL AS blocker_name, CONCAT_WS('.', w.OBJECT_SCHEMA, w.OBJECT_NAME) AS object, LOWER(w.OBJECT_TYPE) AS `lock`,
               NULL AS wait_seconds, h.LOCK_STATUS = 'PENDING' AS queued
        FROM performance_schema.metadata_locks w
        JOIN performance_schema.threads wt ON wt.THREAD_ID = w.OWNER_THREAD_ID
        JOIN performance_schema.metadata_locks h
          ON h.OBJECT_TYPE = w.OBJECT_TYPE AND h.OBJECT_SCHEMA <=> w.OBJECT_SCHEMA AND h.OBJECT_NAME <=> w.OBJECT_NAME
         AND h.OWNER_THREAD_ID <> w.OWNER_THREAD_ID
         AND (h.LOCK_STATUS = 'GRANTED'
              OR (h.LOCK_STATUS = 'PENDING' AND h.LOCK_TYPE = 'EXCLUSIVE' AND w.LOCK_TYPE NOT IN ('EXCLUSIVE', 'SHARED_HIGH_PRIO')))
        LEFT JOIN performance_schema.threads ht ON ht.THREAD_ID = h.OWNER_THREAD_ID
        WHERE w.LOCK_STATUS = 'PENDING'
          AND ('EXCLUSIVE' IN (w.LOCK_TYPE, h.LOCK_TYPE)
               OR (w.LOCK_TYPE = 'INTENTION_EXCLUSIVE') <> (h.LOCK_TYPE = 'INTENTION_EXCLUSIVE')
               OR (w.LOCK_TYPE = 'SHARED_NO_READ_WRITE' AND h.LOCK_TYPE NOT IN ('SHARED', 'SHARED_HIGH_PRIO'))
               OR (h.LOCK_TYPE = 'SHARED_NO_READ_WRITE' AND w.LOCK_TYPE NOT IN ('SHARED', 'SHARED_HIGH_PRIO'))
               OR (w.LOCK_TYPE IN ('SHARED_NO_WRITE', 'SHARED_READ_ONLY') AND h.LOCK_TYPE IN ('SHARED_WRITE', 'SHARED_WRITE_LOW_PRIO'))
               OR (h.LOCK_TYPE IN ('SHARED_NO_WRITE', 'SHARED_READ_ONLY') AND w.LOCK_TYPE IN ('SHARED_WRITE', 'SHARED_WRITE_LOW_PRIO'))
               OR (w.LOCK_TYPE IN ('SHARED_NO_WRITE', 'SHARED_UPGRADABLE') AND h.LOCK_TYPE IN ('SHARED_NO_WRITE', 'SHARED_UPGRADABLE')))
        UNION ALL
        SELECT NULL, NULL, 'uncovered', NULL, NULL, NULL, NULL, 0 FROM DUAL
        WHERE NOT EXISTS (SELECT 1 FROM performance_schema.setup_instruments
                          WHERE NAME = 'wait/lock/metadata/sql/mdl' AND ENABLED = 'YES')
        ORDER BY queued
        LIMIT 10000
        """
}
