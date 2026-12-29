import BerryDriverKit

/// Proves that SQL text is a read, for the assistant's statements that run
/// without an approval card.
///
/// Only text proven read-only from its first token to its last qualifies.
/// Anything else needs approval, including every form the classifier cannot
/// read with certainty: a read sent to the card by mistake costs one click,
/// a write that slips through runs unreviewed. A leading `SELECT` proves
/// little on its own: a PostgreSQL data-modifying CTE
/// (https://www.postgresql.org/docs/current/queries-with.html#QUERIES-WITH-MODIFYING),
/// `EXPLAIN ANALYZE`, which runs the statement it explains
/// (https://www.postgresql.org/docs/current/sql-explain.html), `SELECT ...
/// INTO`, a locking read, and a second statement all begin like a read.
///
/// The check is lexical. Calls to known side-effecting built-ins
/// (`nextval`, `pg_terminate_backend`, `dblink_exec`) are denied by name, but
/// a user-defined function that writes, or a built-in missing from the list,
/// still passes. Only a database-enforced read-only connection closes that
/// gap; the deny list is defense in depth until one exists.
///
/// Some reads go to the card by design, each noted at the rule that sends
/// it there: a column named after a listed keyword, a quoted name followed
/// by `(`, a PostgreSQL named argument written with `:=`, the few functions
/// in a listed family that only read, and a field of a composite value that
/// has the name of a listed function, as in `(job).schedule`.
package enum SQLReadProof {
    /// Text that begins with one of these, contains no listed keyword and is a
    /// single statement is read-only. SQL Server has no EXPLAIN or SHOW
    /// statement, and runs an unknown word that opens a batch as a stored
    /// procedure call
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/execute-transact-sql).
    private static func readLeads(for driver: DriverID?) -> Set<String> {
        driver == .sqlserver ? ["SELECT", "WITH"] : ["SELECT", "WITH", "EXPLAIN", "SHOW"]
    }

    /// Keywords that disqualify a statement wherever they appear outside a
    /// literal or comment. Some do their damage inside a read: a modifying
    /// CTE, `EXPLAIN ANALYZE`, `SELECT ... INTO`, the locks of `FOR UPDATE`,
    /// `LOCK IN SHARE MODE` and SQL Server's `UPDLOCK`, `XLOCK` and `TABLOCKX`.
    /// The rest begin a statement of their own. SQL Server runs a batch whose
    /// statements need no separator
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/transact-sql-syntax-conventions-transact-sql),
    /// so its statement keywords that write or change session state are all
    /// listed. Statements of the other dialects need a `;` between them,
    /// which already fails the single-statement rule; their keywords are
    /// listed as a second line of defense. A read that names a column after
    /// one of them (`comment`, `load`) goes to the approval card. `WAITFOR`
    /// holds the shared connection like the sleep functions below. Not listed:
    /// keywords that only shape a read (`DECLARE`, `FETCH`, `OPEN`, `CLOSE`),
    /// because `OFFSET ... FETCH` paging and `open` and `close` price columns
    /// are common in reads that should keep running. SQL Server reserves
    /// them, and `transactSQLStatementKeywords` covers them there.
    private static let disqualifyingKeywords: Set<String> = [
        // Writes, DDL and privileges.
        "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "REPLACE", "CREATE", "ALTER", "DROP",
        "TRUNCATE", "GRANT", "REVOKE", "DENY", "INTO", "WRITETEXT", "UPDATETEXT", "BULK", "COPY",
        // Statements a read runs or wraps.
        "ANALYZE", "ANALYSE", "CALL", "EXEC", "EXECUTE", "DO", "PREPARE", "DEALLOCATE",
        // Locks.
        "LOCK", "UPDLOCK", "XLOCK", "TABLOCKX",
        // Session and transaction state, which persists on the shared connection.
        "SET", "RESET", "DISCARD", "USE", "BEGIN", "COMMIT", "ROLLBACK", "SAVE", "SETUSER", "REVERT",
        // Maintenance, server control, queues and notifications.
        "VACUUM", "REINDEX", "CLUSTER", "REFRESH", "COMMENT", "PRAGMA", "ATTACH", "DETACH", "LOAD",
        "LISTEN", "NOTIFY", "UNLISTEN", "CHECKPOINT", "DBCC", "BACKUP", "RESTORE", "KILL", "SHUTDOWN",
        "RECONFIGURE", "TRIGGER", "SEND", "RECEIVE", "CONVERSATION", "SIGNATURE", "WAITFOR",
    ]

    /// Built-in functions that act outside the rows a read returns: they run
    /// text on another server or connection, signal or reconfigure sessions,
    /// advance sequences, touch large objects or server files, take locks that
    /// outlive the statement, sleep, or load native code. Calling one sends
    /// the statement to the approval card. This is a deny list of known
    /// built-ins, not a guarantee: a database-enforced read-only connection is
    /// the real control. `currval`/`lastval` only read, and `txid_current`
    /// only assigns the transaction its id, so they are not listed.
    /// PostgreSQL: https://www.postgresql.org/docs/current/functions-admin.html,
    /// https://www.postgresql.org/docs/current/functions-sequence.html,
    /// https://www.postgresql.org/docs/current/lo-funcs.html,
    /// https://www.postgresql.org/docs/current/dblink.html,
    /// https://www.postgresql.org/docs/current/postgres-fdw.html#POSTGRES-FDW-FUNCTIONS,
    /// https://www.postgresql.org/docs/current/functions-datetime.html#FUNCTIONS-DATETIME-DELAY,
    /// https://www.postgresql.org/docs/current/functions-xml.html#FUNCTIONS-XML-MAPPING,
    /// https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-STATS-FUNCTIONS,
    /// https://www.postgresql.org/docs/16/adminpack.html; the index
    /// maintenance functions write the index:
    /// https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-INDEX;
    /// servers up to 9.6 name the WAL functions `xlog`:
    /// https://www.postgresql.org/docs/9.6/functions-admin.html.
    /// MySQL: https://dev.mysql.com/doc/refman/8.4/en/locking-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/miscellaneous-functions.html#function_sleep,
    /// https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_benchmark,
    /// https://dev.mysql.com/doc/refman/8.4/en/string-functions.html#function_load-file,
    /// https://dev.mysql.com/doc/refman/8.4/en/gtid-functions.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/replication-functions-synchronization.html;
    /// MariaDB sequences: https://mariadb.com/kb/en/sequence-functions/, and
    /// its blocking GTID wait: https://mariadb.com/kb/en/master_gtid_wait/.
    /// SQL Server: https://learn.microsoft.com/en-us/sql/t-sql/functions/openquery-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/openrowset-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/opendatasource-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/t-sql/functions/next-value-for-transact-sql,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/xp-cmdshell-transact-sql;
    /// `sp_` and `xp_` name stored procedures, never a read's function.
    /// SQLite: https://www.sqlite.org/lang_corefunc.html#load_extension,
    /// https://www.sqlite.org/cli.html#file_i_o_functions.
    private static let sideEffectFunctions: Set<String> = remoteCalls.union([
        // Process and session control.
        "PG_TERMINATE_BACKEND", "PG_CANCEL_BACKEND", "PG_RELOAD_CONF", "PG_ROTATE_LOGFILE",
        "PG_LOG_BACKEND_MEMORY_CONTEXTS", "PG_PROMOTE", "PG_SWITCH_WAL", "PG_START_BACKUP",
        "PG_STOP_BACKUP", "PG_DROP_REPLICATION_SLOT", "PG_REPLICATION_SLOT_ADVANCE",
        "PG_IMPORT_SYSTEM_COLLATIONS", "PG_SYNC_REPLICATION_SLOTS", "PG_NOTIFY", "SET_CONFIG",
        "PG_STAT_STATEMENTS_RESET", "PG_SWITCH_XLOG",
        // Index maintenance.
        "GIN_CLEAN_PENDING_LIST", "BRIN_SUMMARIZE_NEW_VALUES", "BRIN_SUMMARIZE_RANGE",
        "BRIN_DESUMMARIZE_RANGE",
        // Large objects and server files.
        "LOWRITE", "PG_STAT_FILE", "PG_LOGDIR_LS", "LOAD_FILE",
        // Locks and sleeps.
        "GET_LOCK", "RELEASE_LOCK", "RELEASE_ALL_LOCKS", "SLEEP", "BENCHMARK",
        "SOURCE_POS_WAIT", "MASTER_POS_WAIT", "MASTER_GTID_WAIT", "WAIT_FOR_EXECUTED_GTID_SET",
        "WAIT_UNTIL_SQL_THREAD_AFTER_GTIDS",
        // Native code and files outside the database.
        "LOAD_EXTENSION", "WRITEFILE", "READFILE",
        // Shell commands, https://github.com/mysqludf/lib_mysqludf_sys.
        "SYS_EXEC", "SYS_EVAL", "SYS_SET",
    ])

    /// These hand a text to another data source
    /// (https://learn.microsoft.com/en-us/sql/t-sql/functions/openquery-transact-sql).
    /// A write can name them as its target.
    static let remoteCalls: Set<String> = ["OPENQUERY", "OPENROWSET", "OPENDATASOURCE"]

    /// Functions of common extensions and engine plugins that delete rows,
    /// change schema or cluster topology, schedule work, take locks, or call
    /// services outside the database, all from a plain SELECT. Procedures
    /// such as TimescaleDB's `run_job` and `refresh_continuous_aggregate`
    /// are left out: they need `CALL`, which is denied as a keyword.
    private static let extensionSideEffectFunctions: Set<String> = [
        // TimescaleDB hypertables, chunks, columnstore, continuous aggregates
        // and jobs; policies are matched by pattern in `isSideEffectFunction`:
        // https://www.tigerdata.com/docs/api/latest/hypertable,
        // https://www.tigerdata.com/docs/api/latest/hypercore,
        // https://www.tigerdata.com/docs/api/latest/continuous-aggregates,
        // https://www.tigerdata.com/docs/api/latest/data-retention,
        // https://www.tigerdata.com/docs/api/latest/jobs-automation,
        // https://github.com/timescale/docs/tree/latest/api/compression.
        "CREATE_HYPERTABLE", "CREATE_CHUNK", "DROP_CHUNK", "DROP_CHUNKS", "MOVE_CHUNK",
        "REORDER_CHUNK", "MERGE_CHUNKS", "MERGE_CHUNKS_CONCURRENTLY", "SPLIT_CHUNK", "ATTACH_CHUNK",
        "DETACH_CHUNK", "CHUNK_REWRITE_CLEANUP", "SET_CHUNK_TIME_INTERVAL", "SET_INTEGER_NOW_FUNC",
        "ADD_DIMENSION", "ATTACH_TABLESPACE", "DETACH_TABLESPACE", "DETACH_TABLESPACES",
        "ENABLE_CHUNK_SKIPPING", "DISABLE_CHUNK_SKIPPING", "COMPRESS_CHUNK", "DECOMPRESS_CHUNK",
        "RECOMPRESS_CHUNK", "CONVERT_TO_COLUMNSTORE", "CONVERT_TO_ROWSTORE", "CAGG_MIGRATE",
        "ADD_JOB", "ALTER_JOB", "DELETE_JOB",
        // PostGIS table, raster and topology management:
        // https://postgis.net/docs/reference.html#Management_Functions,
        // https://postgis.net/docs/RT_reference.html#Raster_Management_Functions,
        // https://postgis.net/docs/Topology.html.
        "ADDGEOMETRYCOLUMN", "DROPGEOMETRYCOLUMN", "DROPGEOMETRYTABLE", "UPDATEGEOMETRYSRID",
        "POPULATE_GEOMETRY_COLUMNS", "ADDRASTERCONSTRAINTS", "DROPRASTERCONSTRAINTS",
        "ADDOVERVIEWCONSTRAINTS", "DROPOVERVIEWCONSTRAINTS", "UPDATERASTERSRID", "ST_CREATEOVERVIEW",
        "CREATETOPOLOGY", "COPYTOPOLOGY", "DROPTOPOLOGY", "RENAMETOPOLOGY", "UPGRADETOPOLOGY",
        "ADDTOPOGEOMETRYCOLUMN", "DROPTOPOGEOMETRYCOLUMN", "RENAMETOPOGEOMETRYCOLUMN",
        "FIXCORRUPTTOPOGEOMETRYCOLUMN", "POPULATE_TOPOLOGY_LAYER", "MAKETOPOLOGYPRECISE",
        "ST_INITTOPOGEO", "ST_CREATETOPOGEO", "ST_ADDISONODE", "ST_ADDISOEDGE", "ST_ADDEDGENEWFACES",
        "ST_ADDEDGEMODFACE", "ST_REMEDGENEWFACE", "ST_REMEDGEMODFACE", "ST_CHANGEEDGEGEOM",
        "ST_MODEDGESPLIT", "ST_MODEDGEHEAL", "ST_NEWEDGEHEAL", "ST_MOVEISONODE", "ST_NEWEDGESSPLIT",
        "ST_REMOVEISONODE", "ST_REMOVEISOEDGE", "CREATETOPOGEOM", "TOTOPOGEOM", "CLEARTOPOGEOM",
        "TOPOGEO_ADDPOINT", "TOPOGEO_ADDLINESTRING", "TOPOGEO_ADDPOLYGON", "TOPOGEO_LOADGEOMETRY",
        "TOPOGEOM_ADDELEMENT", "TOPOGEOM_REMELEMENT", "TOPOGEOM_ADDTOPOGEOM",
        // pg_cron: https://github.com/citusdata/pg_cron.
        "SCHEDULE", "SCHEDULE_IN_DATABASE", "UNSCHEDULE",
        // Amazon RDS and Aurora PostgreSQL import from and export to S3, and
        // Lambda calls. The `aws_commons` helpers only build argument values.
        // https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PostgreSQL.S3Import.html,
        // https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/postgresql-s3-export.html,
        // https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/PostgreSQL-Lambda.html.
        "TABLE_IMPORT_FROM_S3", "QUERY_EXPORT_TO_S3", "INVOKE",
        // Citus table distribution; node and shard management is matched by
        // the `CITUS_` and `MASTER_` prefixes:
        // https://docs.citusdata.com/en/stable/develop/api_udf.html.
        "CREATE_DISTRIBUTED_TABLE", "CREATE_REFERENCE_TABLE", "CREATE_DISTRIBUTED_FUNCTION",
        "UNDISTRIBUTE_TABLE", "ALTER_DISTRIBUTED_TABLE", "ALTER_TABLE_SET_ACCESS_METHOD",
        "TRUNCATE_LOCAL_DATA_AFTER_DISTRIBUTING_TABLE", "REMOVE_LOCAL_TABLES_FROM_METADATA",
        "UPDATE_DISTRIBUTED_TABLE_COLOCATION", "ALTER_COLUMNAR_TABLE_SET", "CREATE_TIME_PARTITIONS",
        "DROP_OLD_TIME_PARTITIONS", "ALTER_OLD_PARTITIONS_SET_ACCESS_METHOD", "REBALANCE_TABLE_SHARDS",
        "ISOLATE_TENANT_TO_NEW_SHARD",
        // HTTP requests from the server, pgsql-http and Supabase pg_net:
        // https://github.com/pramsey/pgsql-http, https://github.com/supabase/pg_net.
        "HTTP", "HTTP_GET", "HTTP_POST", "HTTP_PUT", "HTTP_PATCH", "HTTP_DELETE", "HTTP_HEAD",
        "HTTP_SET_CURLOPT", "HTTP_RESET_CURLOPT",
        // pg_surgery rewrites heap tuples:
        // https://www.postgresql.org/docs/current/pgsurgery.html.
        "HEAP_FORCE_KILL", "HEAP_FORCE_FREEZE",
        // MySQL locking service and version tokens, which hold locks past
        // the statement like `GET_LOCK`:
        // https://dev.mysql.com/doc/refman/8.4/en/locking-service.html,
        // https://dev.mysql.com/doc/refman/8.4/en/version-tokens-reference.html.
        "SERVICE_GET_READ_LOCKS", "SERVICE_GET_WRITE_LOCKS", "SERVICE_RELEASE_LOCKS",
        "VERSION_TOKENS_SET", "VERSION_TOKENS_EDIT", "VERSION_TOKENS_DELETE",
        "VERSION_TOKENS_LOCK_SHARED", "VERSION_TOKENS_LOCK_EXCLUSIVE", "VERSION_TOKENS_UNLOCK",
    ]

    /// Functions that run a text argument as a query. The lexer never reads
    /// inside a literal, so any call in that text, a denied one included, would
    /// run unchecked. Some run the text read-only, but a function it calls still
    /// does its work. The three-argument `ts_rewrite` and the `crosstab`
    /// forms that take a category query are listed with the rest, since
    /// telling the forms apart by arity is not worth the risk.
    /// PostgreSQL text search: https://www.postgresql.org/docs/current/functions-textsearch.html,
    /// https://www.postgresql.org/docs/current/textsearch-features.html;
    /// tablefunc: https://www.postgresql.org/docs/current/tablefunc.html;
    /// Citus: https://docs.citusdata.com/en/stable/develop/reference_propagation.html;
    /// pg_background: https://github.com/vibhorkum/pg_background;
    /// pglogical: https://github.com/2ndQuadrant/pglogical;
    /// pg_graphql, whose mutations write: https://supabase.github.io/pg_graphql/api/;
    /// SQLite's eval extension: https://sqlite.org/src/file/ext/misc/eval.c.
    private static let queryTextFunctions: Set<String> = [
        "TS_STAT", "TS_REWRITE", "CONNECTBY", "REPLICATE_DDL_COMMAND", "RESOLVE", "EVAL",
    ]

    /// Families of query-text functions, matched by name prefix: `crosstab`
    /// and its `crosstabN` forms, Citus `run_command_on_…`, pg_background,
    /// `dblink` and `query_to_xml`.
    private static let queryTextFunctionPrefixes: [String] = [
        "CROSSTAB", "RUN_COMMAND_ON_", "PG_BACKGROUND_", "DBLINK", "QUERY_TO_XML",
    ]

    /// Whether the function with this name, in capitals, runs a text that it is
    /// given.
    static func takesQueryText(_ name: String) -> Bool {
        queryTextFunctions.contains(name) || queryTextFunctionPrefixes.contains { name.hasPrefix($0) }
    }

    /// Sequence advances, denied wherever the word appears: MariaDB also
    /// accepts `seq.NEXTVAL` without parentheses.
    private static let sequenceAdvanceFunctions: Set<String> = ["NEXTVAL", "SETVAL"]

    /// Families of the same kinds, matched by name prefix.
    private static let sideEffectFunctionPrefixes: [String] = [
        "POSTGRES_FDW_DISCONNECT",
        "PG_CREATE_", "PG_COPY_", "PG_LOGICAL_", "PG_REPLICATION_ORIGIN_", "PG_BACKUP_",
        "PG_WAL_REPLAY_", "PG_XLOG_REPLAY_", "PG_STAT_RESET", "PG_RESTORE_", "PG_CLEAR_",
        "LO_", "PG_READ_", "PG_LS_", "PG_FILE_",
        "PG_ADVISORY_", "PG_TRY_ADVISORY_", "PG_SLEEP",
        "XP_", "SP_",
        // Citus node, shard and metadata management, and its legacy
        // `master_` names. The few `citus_` functions that only report sizes
        // or statistics go to the approval card too:
        // https://docs.citusdata.com/en/stable/develop/api_udf.html.
        "CITUS_", "MASTER_",
        // pg_partman partition creation, maintenance and removal, under
        // both the current names and those before version 5:
        // https://github.com/pgpartman/pg_partman/blob/master/doc/pg_partman.md,
        // https://github.com/pgpartman/pg_partman/blob/v4.7.4/doc/pg_partman.md.
        "CREATE_PARENT", "CREATE_SUB_PARENT", "CREATE_PARTITION", "CREATE_SUB_PARTITION",
        "CREATE_FUNCTION_", "PARTITION_DATA_", "PARTITION_GAP_FILL", "RUN_MAINTENANCE",
        "APPLY_CONSTRAINTS", "APPLY_FOREIGN_KEYS", "DROP_CONSTRAINTS", "REAPPLY_", "STOP_SUB_PARTITION",
        "UNDO_PARTITION", "CONFIG_CLEANUP", "DROP_PARTITION_",
        // MySQL group replication changes the group's primary, mode and
        // member actions; only `group_replication_get_…` reads, and
        // `isSideEffectFunction` exempts it. Asynchronous connection
        // failover edits a replica's list of sources:
        // https://dev.mysql.com/doc/refman/8.4/en/group-replication-functions.html,
        // https://dev.mysql.com/doc/refman/8.4/en/replication-functions-async-failover.html.
        "GROUP_REPLICATION_", "ASYNCHRONOUS_CONNECTION_FAILOVER_",
    ]

    /// TimescaleDB names its policy functions `add_…_policy` and
    /// `remove_…_policy`, and those that manage several at once
    /// `add_policies`, `alter_policies` and `remove_…policies`
    /// (https://www.tigerdata.com/docs/api/latest/data-retention,
    /// https://www.tigerdata.com/docs/api/latest/continuous-aggregates).
    private static let policyVerbs: [String] = ["ADD_", "ALTER_", "REMOVE_"]
    private static let policyNouns: [String] = ["_POLICY", "_POLICIES"]

    static func isSideEffectFunction(_ name: String) -> Bool {
        if sideEffectFunctions.contains(name) || extensionSideEffectFunctions.contains(name) { return true }
        if takesQueryText(name) { return true }
        if name.hasPrefix("GROUP_REPLICATION_GET_") { return false }
        if policyVerbs.contains(where: { name.hasPrefix($0) }), policyNouns.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        return sideEffectFunctionPrefixes.contains { name.hasPrefix($0) }
    }

    /// The `(` at `open` calls the word before it, or the last word of a
    /// bracketed name before it. A quoted name could be any function, so it
    /// fails closed, which also sends a read to the card when the quoted
    /// name is followed by a column-alias list rather than called:
    /// `WITH "recent"(id) AS (...)` or `FROM generate_series(1, 3) AS "g"(n)`.
    private static func callsSideEffectFunction(_ tokens: [ProofToken], open: Int) -> Bool {
        guard open > 0 else { return false }
        var nameIndex = open - 1
        if tokens[nameIndex] == .punctuation("]"), nameIndex > 0 { nameIndex -= 1 }
        switch tokens[nameIndex] {
        case .quoted: return true
        case .word(let name): return isSideEffectFunction(name)
        case .punctuation, .number: return false
        }
    }

    private static let sharedLockWords: Set<String> = ["SHARE", "KEY"]

    /// SQL Server statements that can follow a read in the same batch with
    /// no separator and that `disqualifyingKeywords` does not already
    /// cover: control of flow, which can hold the shared connection in a
    /// loop, cursors and keys, which stay open on it, messages, and `ADD
    /// SENSITIVITY CLASSIFICATION`, which writes metadata. All are reserved
    /// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/reserved-keywords-transact-sql),
    /// so outside a bracketed or quoted name none of them names a column.
    /// Not listed: `ELSE` and `END`, which also close a `CASE` expression
    /// and start nothing without an `IF` or a `BEGIN` before them, and
    /// `BREAK` and `CONTINUE`, which occur only inside a `WHILE`.
    private static let transactSQLStatementKeywords: Set<String> = [
        "IF", "WHILE", "GOTO", "RETURN", "PRINT", "RAISERROR", "DECLARE", "OPEN", "CLOSE", "FETCH",
        "READTEXT", "ADD",
    ]

    /// True when a SQL Server batch goes on past its read into another
    /// statement. Words between `[` and `]` are a name there, never a
    /// keyword, and `FETCH` after `ROW` or `ROWS` is a read's paging clause.
    private static func startsAnotherTransactSQLStatement(_ tokens: [ProofToken]) -> Bool {
        var insideBrackets = false
        for (index, token) in tokens.enumerated() {
            guard case .word(let word) = token else {
                if token == .punctuation("[") { insideBrackets = true }
                if token == .punctuation("]") { insideBrackets = false }
                continue
            }
            guard !insideBrackets, transactSQLStatementKeywords.contains(word) else { continue }
            let previous = index > 0 ? tokens[index - 1] : nil
            if word == "FETCH", previous == .word("ROWS") || previous == .word("ROW") { continue }
            return true
        }
        return false
    }

    /// True when `sql` is one read on every engine. Decides which of the
    /// assistant's reads skip the approval card. The text is lexed with no
    /// engine, so it is accepted only when PostgreSQL, MySQL, SQLite, SQL
    /// Server and DynamoDB PartiQL split it into statements alike: any
    /// `PortabilityHazard` rejects it. Words between brackets stay words, so
    /// a bracketed keyword still counts.
    package static func isPortablyReadOnly(_ sql: String, driver: DriverID?) -> Bool {
        let lexed = SQLLexer.lex(sql, driver: nil)
        return lexed.hazards.isEmpty && isRead(lexed, driver: driver)
    }

    /// The same for text of a known engine, given every way that engine may
    /// read it.
    static func isReadOnly(_ readings: [SQLLexResult], driver: DriverID) -> Bool {
        readings.allSatisfy { isRead($0, driver: driver) }
    }

    private static func isRead(_ reading: SQLLexResult, driver: DriverID?) -> Bool {
        guard let tokens = tokens(of: reading), isRead(tokens, driver: driver) else { return false }
        // Names are read from the text here, so that a quoted field with a
        // harmless name stays a read.
        return reading.statements.allSatisfy { statement in
            let tokens = statement.tokens
            func text(_ index: Int) -> String { tokens[index].text(in: reading.text) }
            return !SQLCallNotation.hasEscapedName(tokens, driver: driver, text: text)
                && SQLCallNotation.listedFields(tokens, driver: driver, text: text).isEmpty
        }
    }

    /// Whether a call of the function named `name`, uppercased, does more
    /// than compute a value, a step of a sequence included.
    static func actsWhenCalled(_ name: String) -> Bool {
        sequenceAdvanceFunctions.contains(name) || isSideEffectFunction(name)
    }

    private static func isRead(_ tokens: [ProofToken], driver: DriverID?) -> Bool {
        guard case .word(let lead)? = tokens.first, readLeads(for: driver).contains(lead) else { return false }
        if let separator = tokens.firstIndex(of: .punctuation(";")), separator != tokens.count - 1 {
            return false
        }
        if driver == .sqlserver, startsAnotherTransactSQLStatement(tokens) { return false }
        for (index, token) in tokens.enumerated() {
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            if token == .punctuation("("), callsSideEffectFunction(tokens, open: index) { return false }
            // `:=` assigns a MySQL user variable, which stays set on the
            // shared connection like `SET`
            // (https://dev.mysql.com/doc/refman/8.4/en/assignment-operators.html#operator_assign-value).
            // PostgreSQL also accepts it before a named argument
            // (https://www.postgresql.org/docs/current/sql-syntax-calling-funcs.html#SQL-SYNTAX-CALLING-FUNCS-NAMED);
            // such a read goes to the approval card, and one written with `=>` does not.
            if token == .punctuation(":"), next == .punctuation("=") { return false }
            guard case .word(let word) = token else { continue }
            // With an argument, `LAST_INSERT_ID` sets the value the session's
            // later calls return; only the call without one just reads
            // (https://dev.mysql.com/doc/refman/8.4/en/information-functions.html#function_last-insert-id).
            if word == "LAST_INSERT_ID", next == .punctuation("("),
               index + 2 >= tokens.count || tokens[index + 2] != .punctuation(")") {
                return false
            }
            // `replace(...)` is the string function every dialect has; the
            // REPLACE statement never takes a parenthesis right after it.
            if word == "REPLACE", next == .punctuation("(") { continue }
            if disqualifyingKeywords.contains(word) { return false }
            if sequenceAdvanceFunctions.contains(word) { return false }
            // NEXT VALUE FOR advances a SQL Server or MariaDB sequence.
            if word == "NEXT", index + 2 < tokens.count, tokens[index + 1] == .word("VALUE"),
               tokens[index + 2] == .word("FOR") {
                return false
            }
            // FOR SHARE / FOR KEY SHARE; FOR [NO KEY] UPDATE is caught by UPDATE.
            if word == "FOR", case .word(let following)? = next, sharedLockWords.contains(following) { return false }
        }
        return true
    }

    /// Whether `reading`, text as its own engine reads it, calls a function
    /// that acts outside the statement. Unlike in a proof, a quoted name counts
    /// by what it says. `besidesNextValue` leaves out taking the next value of
    /// a sequence, which only skips a number.
    static func mayActOutside(_ reading: SQLLexResult, driver: DriverID?, besidesNextValue: Bool = false) -> Bool {
        reading.statements.contains { statement in
            let tokens = statement.tokens
            func text(_ index: Int) -> String { tokens[index].text(in: reading.text) }
            if SQLCallNotation.hasEscapedName(tokens, driver: driver, text: text) { return true }
            let fields = SQLCallNotation.listedFields(tokens, driver: driver, text: text)
            func name(_ index: Int) -> String? {
                guard tokens.indices.contains(index) else { return nil }
                switch tokens[index].kind {
                case .word: return tokens[index].text(in: reading.text).uppercased()
                case .quotedIdentifier, .string:
                    return SQLStatementClassifier.unquoted(tokens[index].text(in: reading.text)).uppercased()
                default: return nil
                }
            }
            return tokens.indices.contains { index in
                let isCalled = fields.contains(index) || SQLCallNotation.isCalled(tokens, at: index, driver: driver)
                guard isCalled || tokens[index].kind == .word, let called = name(index) else { return false }
                if sequenceAdvanceFunctions.contains(called) { return !(besidesNextValue && called == "NEXTVAL") }
                guard isCalled else { return false }
                if remoteCalls.contains(called) { return true }
                return isSideEffectFunction(called)
                    && !listsColumns(open: index + 1, name: name, isDot: { tokens[$0].kind == .punctuation(".") })
            }
        }
    }

    /// The `(` at `open` follows the table that INTO names, as in
    /// `INTO "app"."orders" (`, and lists its columns. The functions that
    /// SQL Server takes there
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/insert-transact-sql)
    /// are the `remoteCalls`.
    private static func listsColumns(open: Int, name: (Int) -> String?, isDot: (Int) -> Bool) -> Bool {
        var first = open - 1
        while first >= 2, isDot(first - 1), name(first - 2) != nil { first -= 2 }
        return name(first - 1) == "INTO"
    }

    /// Scalar reads made while proving `sql`. Classification runs on the
    /// main actor before any query timeout applies, so tests hold this
    /// linear in the length of the text.
    package static func lexingSteps(_ sql: String) -> Int {
        SQLLexer.scalarReads(sql, driver: nil)
    }

    enum ProofToken: Equatable {
        case word(String)
        case punctuation(Unicode.Scalar)
        case quoted
        case number
    }

    /// Tokens outside literals and comments, or nil when the text has a form
    /// that hides code from a proof.
    private static func tokens(of lexed: SQLLexResult) -> [ProofToken]? {
        var tokens: [ProofToken] = []
        for statement in lexed.statements {
            for token in statement.tokens {
                switch token.kind {
                case .word: tokens.append(.word(token.text(in: lexed.text).uppercased()))
                case .quotedIdentifier, .string: tokens.append(.quoted)
                case .number: tokens.append(.number)
                case .punctuation(let scalar): tokens.append(.punctuation(scalar))
                case .dollarBody, .executableComment: return nil
                }
            }
        }
        return tokens
    }
}
