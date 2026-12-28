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
    /// transaction is still being undone: MySQL 8.4 takes it off this process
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
    public func processListSQL() -> String? { Self.sessionList(.informationSchema) }

    /// Where a server lists its sessions. MySQL has two such tables, and
    /// both statements below read either.
    private struct SessionTable {
        let name: String
        /// What the statements read: the table, or a query that makes its
        /// columns say the same as those of the other one.
        let rows: String

        static let informationSchema = SessionTable(name: "information_schema.PROCESSLIST", rows: "information_schema.PROCESSLIST")

        /// The replacement MySQL names for that table, read without the
        /// global mutex
        /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-processlist-table.html).
        /// It differs in three ways:
        ///
        /// - `INFO` is not read as it is, see `statementText`. For some
        ///   statements this takes locks of the server, for a short time.
        /// - `STATE` is the last stage the thread entered, while the other table
        ///   has none for a session that sleeps (`thread_state_info` in
        ///   https://github.com/mysql/mysql-server/blob/8.4/sql/sql_show.cc).
        /// - `COMMAND` never says "Killed": the session keeps its row, with
        ///   the command it had, until its thread is gone.
        static let performanceSchema = SessionTable(name: "performance_schema.processlist", rows: """
            (SELECT ID, USER, HOST, DB, COMMAND, TIME, CASE WHEN COMMAND = 'Sleep' THEN '' ELSE STATE END AS STATE,
                    CASE WHEN INFO IS NOT NULL THEN \(statementText) END AS INFO
             FROM performance_schema.processlist s)
            """)

        /// `INFO` has the first 1,024 bytes of the statement, read as UTF-8,
        /// and ends without a mark there or at the first byte that is none,
        /// such as "é" in latin1. `SQL_TEXT` is converted from the character
        /// set of the client and ends in three dots where it reached the limit
        /// (`set_field_blob` and `format_sqltext` in
        /// https://github.com/mysql/mysql-server/blob/8.4/storage/perfschema/table_helper.cc).
        /// It too ends without a mark at a byte its character set does not
        /// have, such as one of a `_binary` literal, and no column says so.
        ///
        /// The innermost statement with a text is the one `INFO` has; steps of
        /// a procedure such as IF have none. Before 9.7 `SQL_TEXT` is NULL for
        /// a statement prepared through the protocol. For one prepared in SQL
        /// it is the EXECUTE, and from 9.7 on the prepared text, read in the
        /// character set of the client although PREPARE converted it to that
        /// of the connection (`psi_execute_instrumentation` in
        /// https://github.com/mysql/mysql-server/blob/9.7/sql/sql_prepare.cc).
        /// `INFO` has the text of all these
        /// (https://bugs.mysql.com/bug.php?id=104121). It can be whole where
        /// the client and the connection use UTF-8. A character that was cut
        /// is left out, so a cut text has 1,021 bytes or more; a whole one of
        /// that size gets the mark too.
        ///
        /// For the character sets the server collects all variables of the
        /// session under locks (`do_materialize_session` in
        /// https://github.com/mysql/mysql-server/blob/8.4/storage/perfschema/pfs_variable.cc),
        /// so they are asked for last. `STRAIGHT_JOIN` has the thread looked
        /// up first, whatever sizes the server assumes for these tables.
        private static let statementText = """
            COALESCE(
                       (SELECT CASE WHEN e.SQL_TEXT NOT LIKE 'EXECUTE%' AND e.EVENT_NAME <> 'statement/sql/execute_sql' THEN e.SQL_TEXT END
                        FROM performance_schema.threads c
                        STRAIGHT_JOIN performance_schema.events_statements_current e ON e.THREAD_ID = c.THREAD_ID
                        WHERE c.PROCESSLIST_ID = s.ID AND e.END_EVENT_ID IS NULL AND e.SQL_TEXT IS NOT NULL
                        ORDER BY e.EVENT_ID DESC LIMIT 1),
                       CASE WHEN LENGTH(INFO) < 1021
                                 AND (SELECT COUNT(*) FROM performance_schema.threads c
                                      STRAIGHT_JOIN performance_schema.variables_by_thread v ON v.THREAD_ID = c.THREAD_ID
                                      WHERE c.PROCESSLIST_ID = s.ID AND v.VARIABLE_VALUE LIKE 'utf8%'
                                            AND v.VARIABLE_NAME IN ('character_set_client', 'character_set_connection')) = 2
                            THEN INFO ELSE CONCAT(INFO, '…') END)
            """
    }

    /// `performance_schema.processlist` came with MySQL 8.0.22
    /// (https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-22.html) and
    /// leaves out every thread without a user name, such as those of a
    /// replica after a restart (https://bugs.mysql.com/bug.php?id=113202). It
    /// also lists others of them under the name of whoever started the
    /// replica, so that they look like a session one can end. The changes
    /// that list both as "system user"
    /// (https://github.com/mysql/mysql-server/commit/fa11f592c7185de8b25396cec1121227c907d8c5,
    /// https://github.com/mysql/mysql-server/commit/174795e959cd1ec765254dacd1d925853e4afde2)
    /// are in the source of 8.4.13 and of 9.2.0, and not in that of 8.0.46,
    /// 8.4.11 and 9.1.2. MariaDB does not have the table.
    static func listsEverySession(version: String) -> Bool {
        guard !version.contains("MariaDB") else { return false }
        let numbers = version.split(separator: ".").prefix(3).compactMap { part in Int(part.prefix { $0.isNumber }) }
        guard numbers.count == 3 else { return false }
        if (numbers[0], numbers[1]) == (8, 4) { return numbers[2] >= 13 }
        return (numbers[0], numbers[1]) >= (9, 2)
    }

    /// Whether `performance_schema.processlist` has all sessions as the server
    /// is set up. Where it has not, it answers without an error and with
    /// fewer rows, or without the states that tell a wait for a table. The
    /// conditions are those of
    /// https://dev.mysql.com/doc/refman/8.4/en/performance-schema-processlist-table.html,
    /// with the defaults of
    /// https://dev.mysql.com/doc/refman/8.4/en/performance-schema-system-variables.html,
    /// where -1 stands for a size that grows as needed. An anonymous account
    /// gets no rows at all.
    private static let isInstrumented = """
        CASE WHEN @@performance_schema = 1 AND @@performance_schema_max_thread_classes >= 100 AND @@performance_schema_max_stage_classes >= 175
                  AND (@@performance_schema_max_thread_instances = -1 OR @@performance_schema_max_thread_instances >= @@max_connections)
                  AND CURRENT_USER() NOT LIKE '@%' THEN 1 ELSE 0 END
        """

    private static func sessionList(_ table: SessionTable) -> String {
        """
        SELECT p.ID AS pid, p.USER AS user, p.DB AS db, COALESCE(NULLIF(p.STATE, ''), p.COMMAND) AS state,
               CASE WHEN t.undoing = 1 OR p.STATE = 'Rollback' THEN 'rolling back' WHEN p.COMMAND = 'Killed' THEN 'killed'
                    WHEN p.USER IN ('system user', 'event_scheduler', 'unauthenticated user') OR p.COMMAND IN ('Daemon', 'Connect')
                         OR p.COMMAND LIKE 'Binlog Dump%' THEN 'background'
                    WHEN t.waiting = 1 OR p.STATE LIKE 'Waiting for % lock' THEN 'waiting'
                    WHEN p.COMMAND = 'Sleep' THEN 'idle' ELSE 'active' END AS phase,
               \(start(of: "p.INFO")) AS query, p.TIME AS seconds, p.HOST AS client,
               UNIX_TIMESTAMP() - p.TIME AS statement_start,
               TIMESTAMPDIFF(SECOND, t.started, \(systemNow)) AS transaction_seconds,
               CASE WHEN t.waiting = 1 THEN 'InnoDB: LOCK WAIT' WHEN p.STATE LIKE 'Waiting%' THEN p.STATE END AS wait,
               CASE WHEN t.waiting = 1 OR p.STATE LIKE 'Waiting for % lock' THEN 1 ELSE 0 END AS lock_wait,
               CASE WHEN p.USER = SUBSTRING_INDEX(USER(), '@', 1) OR COALESCE(CURRENT_ROLE(), 'NONE') <> 'NONE'
                         OR EXISTS (SELECT 1 FROM information_schema.USER_PRIVILEGES
                                    WHERE GRANTEE = \(currentGrantee)
                                      AND PRIVILEGE_TYPE IN ('SUPER', 'CONNECTION_ADMIN', 'CONNECTION ADMIN')) THEN NULL
                    WHEN VERSION() LIKE '%MariaDB%' THEN 'CONNECTION ADMIN' ELSE 'CONNECTION_ADMIN' END AS end_needs
        FROM \(table.rows) p
        LEFT JOIN (\(transactionsBySession)) t ON t.id = p.ID
        WHERE p.ID <> CONNECTION_ID()
        UNION ALL
        SELECT t.id, '', NULL, 'ROLLING BACK', 'rolling back', NULL, NULL, NULL, NULL,
               TIMESTAMPDIFF(SECOND, t.started, \(systemNow)), NULL, 0, NULL
        FROM (\(transactionsBySession)) t
        WHERE t.undoing = 1 AND t.id NOT IN (SELECT ID FROM \(table.name))
        ORDER BY seconds DESC
        """
    }

    /// Without PROCESS the server refuses `INNODB_TRX` with error 1227 and
    /// lists only the sessions of the same user, in either table.
    private static func limitedList(_ table: SessionTable) -> ActivitySQL.LimitedList {
        .init(
            sql: """
                SELECT p.ID AS pid, p.USER AS user, p.DB AS db, COALESCE(NULLIF(p.STATE, ''), p.COMMAND) AS state,
                       CASE WHEN p.STATE = 'Rollback' THEN 'rolling back' WHEN p.COMMAND = 'Killed' THEN 'killed'
                            WHEN p.STATE LIKE 'Waiting for % lock' THEN 'waiting'
                            WHEN p.COMMAND = 'Sleep' THEN 'idle' WHEN p.COMMAND = 'Daemon' THEN 'background' ELSE 'active' END AS phase,
                       \(start(of: "p.INFO")) AS query, p.TIME AS seconds, p.HOST AS client, UNIX_TIMESTAMP() - p.TIME AS statement_start,
                       CASE WHEN p.STATE LIKE 'Waiting%' THEN p.STATE END AS wait,
                       CASE WHEN p.STATE LIKE 'Waiting for % lock' THEN 1 ELSE 0 END AS lock_wait
                FROM \(table.rows) p
                WHERE p.ID <> CONNECTION_ID()
                ORDER BY p.TIME DESC
                """,
            privilege: "PROCESS", refusals: [1227]
        )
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
    static let currentGrantee = """
        CONCAT('''', SUBSTRING(CURRENT_USER(), 1, CHAR_LENGTH(CURRENT_USER()) - CHAR_LENGTH(SUBSTRING_INDEX(CURRENT_USER(), '@', -1)) - 1), \
        '''@''', SUBSTRING_INDEX(CURRENT_USER(), '@', -1), '''')
        """

    /// MariaDB reports the progress of long statements in the process list
    /// (https://mariadb.com/kb/en/progress-reporting/), MySQL as stage
    /// events, which a server records only when its administrator turned
    /// them on
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-stage-tables.html).
    public var activity: ActivitySQL? {
        ActivitySQL(
            access: """
                SELECT CURRENT_USER() AS login, NULL AS view_needs, VERSION() AS version,
                       \(Self.isInstrumented) AS has_current
                """,
            login: "SELECT CURRENT_USER() AS login",
            // Everybody may read the table itself. The text of a statement needs
            // SELECT on the performance schema
            // (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-table-characteristics.html);
            // a login without it is refused and gets the older list.
            current: .init(
                name: SessionTable.performanceSchema.name, sql: Self.sessionList(.performanceSchema),
                limited: Self.limitedList(.performanceSchema), serves: { Self.listsEverySession(version: $0) }
            ),
            listName: SessionTable.informationSchema.name,
            limited: Self.limitedList(.informationSchema),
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
                    unrecorded: "SELECT 'performance_schema' AS blocker_name FROM DUAL WHERE @@performance_schema = 0"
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
    /// (https://mariadb.com/kb/en/performance-schema-overview/). It names which
    /// of the two is off, as `TableLockSwitch` spells it. Where the table is
    /// refused to the login, `@@performance_schema` says whether a privilege
    /// would get it an answer.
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
        SELECT NULL, NULL, 'uncovered', CASE WHEN @@performance_schema = 0 THEN 'performance_schema' ELSE 'instrument' END,
               NULL, NULL, NULL, 0 FROM DUAL
        WHERE NOT EXISTS (SELECT 1 FROM performance_schema.setup_instruments
                          WHERE NAME = 'wait/lock/metadata/sql/mdl' AND ENABLED = 'YES')
        ORDER BY queued
        LIMIT 10000
        """
}
