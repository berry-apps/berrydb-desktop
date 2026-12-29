import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore

@Suite("DangerGuard")
struct DangerGuardTests {
    private static let target = WriteTarget(
        sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: nil
    )

    private func classify(
        _ sql: String, isProduction: Bool, driver: DriverID? = nil, target: WriteTarget = Self.target
    ) -> DangerLevel {
        DangerGuard.classify(sql, isProduction: isProduction, driver: driver, target: target)
    }

    private func effects(_ sql: String, driver: DriverID?) -> [WriteEffect] {
        DangerGuard.classify(sql, driver: driver).map(\.effect)
    }

    @Test func updateWithoutWhereNeedsConfirm() {
        #expect(classify("UPDATE users SET a = 1", isProduction: false)
            == .confirm(.updateWithoutWhere))
        #expect(classify("update users set a = 1 where id = 2", isProduction: false)
            == .safe)
    }

    @Test func whereInsideStringDoesNotCount() {
        // The only WHERE lives inside a string literal — still no real WHERE.
        let sql = "UPDATE users SET note = 'no where here'"
        #expect(classify(sql, isProduction: false) == .confirm(.updateWithoutWhere))
    }

    @Test func deleteWithoutWhereNeedsConfirm() {
        #expect(classify("DELETE FROM logs", isProduction: false)
            == .confirm(.deleteWithoutWhere))
 // A targeted DELETE still warns — it removes data, just with
        // the softer, batchable confirm.
        #expect(classify("DELETE FROM logs WHERE id < 5", isProduction: false)
            == .confirm(.deleteData))
    }

    @Test func leadingCommentsAreSkipped() {
        let sql = "-- cleanup\n/* all rows */ DELETE FROM logs"
        #expect(classify(sql, isProduction: false) == .confirm(.deleteWithoutWhere))
    }

    @Test func selectAndTransactionControlAreSafe() {
        #expect(classify("SELECT * FROM users", isProduction: true) == .safe)
        #expect(classify("BEGIN", isProduction: true) == .safe)
        #expect(classify("COMMIT", isProduction: true) == .safe)
        #expect(classify("EXPLAIN SELECT 1", isProduction: true) == .safe)
    }

    @Test func writesOnProductionNeedConfirm() {
        #expect(classify("INSERT INTO t VALUES (1)", isProduction: true)
            == .confirm(.writeOnProduction))
        #expect(classify("UPDATE t SET a = 1 WHERE id = 2", isProduction: true)
            == .confirm(.writeOnProduction))
        // No-WHERE stays the sharper warning even on production.
        #expect(classify("UPDATE t SET a = 1", isProduction: true)
            == .confirm(.updateWithoutWhere))
    }

    @Test func dropAndTruncateOnProductionNeedTypedConfirm() {
        #expect(classify("DROP TABLE IF EXISTS public.users CASCADE", isProduction: true)
            == .typedConfirm(objectName: "users", reason: .dropOnProduction))
        #expect(classify(#"DROP VIEW "Số Liệu""#, isProduction: true)
            == .typedConfirm(objectName: "Số Liệu", reason: .dropOnProduction))
        #expect(classify("TRUNCATE TABLE orders", isProduction: true)
            == .typedConfirm(objectName: "orders", reason: .truncateOnProduction))
        // Off production, destructive DDL gets the soft (batchable) confirm
 // instead of the typed gate.
        #expect(classify("DROP TABLE tmp", isProduction: false) == .confirm(.dropObject))
        #expect(classify("TRUNCATE t", isProduction: false) == .confirm(.truncateTable))
    }

    // MARK: A write wrapped in WITH or EXPLAIN ANALYZE

    @Test func dataModifyingCTEIsClassifiedByItsWrite() {
        let targeted = "WITH d AS (DELETE FROM t WHERE id < 100 RETURNING *) SELECT count(*) FROM d"
        #expect(classify(targeted, isProduction: false) == .confirm(.deleteData))
        #expect(classify(targeted, isProduction: true) == .confirm(.writeOnProduction))
        #expect(classify("WITH d AS (DELETE FROM t RETURNING *) SELECT count(*) FROM d", isProduction: false)
            == .confirm(.deleteWithoutWhere))
        // The write can also be the statement the WITH clause leads into.
        #expect(classify("WITH ids AS (SELECT id FROM t) UPDATE t SET a = 1", isProduction: false)
            == .confirm(.updateWithoutWhere))
        #expect(classify("WITH x AS (SELECT 1) INSERT INTO t SELECT * FROM x", isProduction: true)
            == .confirm(.writeOnProduction))
    }

    @Test func explainAnalyzeIsClassifiedByTheStatementItRuns() {
        #expect(classify("EXPLAIN ANALYZE UPDATE t SET a = 1", isProduction: false)
            == .confirm(.updateWithoutWhere))
        #expect(classify("EXPLAIN (ANALYZE, BUFFERS) DELETE FROM t WHERE id = 1", isProduction: false)
            == .confirm(.deleteData))
        #expect(classify("EXPLAIN ANALYSE INSERT INTO t VALUES (1)", isProduction: true)
            == .confirm(.writeOnProduction))
        #expect(classify("EXPLAIN ANALYZE WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d", isProduction: false)
            == .confirm(.deleteWithoutWhere))
    }

    /// Guards for the two tests above: a read that only mentions a write
    /// keyword, or an EXPLAIN that only plans a write, stays safe.
    @Test func readsWrappedInWithOrExplainStaySafe() {
        let reads = [
            "WITH x AS (SELECT replace(name, 'a', 'b') AS n FROM t WHERE id = 1) SELECT * FROM x",
            "WITH x AS (SELECT 'delete' AS note, \"update\" FROM t) SELECT * FROM x",
            "EXPLAIN UPDATE t SET a = 1",
            "EXPLAIN ANALYZE SELECT * FROM t",
        ]
        for sql in reads {
            #expect(classify(sql, isProduction: true) == .safe, "\(sql)")
        }
        // A locking read changes no data, so it stays safe off production;
        // on production it holds row locks other sessions wait on.
        for sql in [
            "WITH x AS (SELECT * FROM t FOR UPDATE) SELECT * FROM x",
            "WITH x AS (SELECT * FROM t FOR NO KEY UPDATE) SELECT * FROM x",
        ] {
            #expect(classify(sql, isProduction: false) == .safe, "\(sql)")
            #expect(DangerGuard.classify(sql, driver: .postgres).map(\.effect) == [.lockingRead], "\(sql)")
        }
    }


    // MARK: Statements a check of the first keyword alone let through

    @Test func classifiesDoBlockWithDeleteAsDeleteData() {
        let targeted = "DO $$ BEGIN DELETE FROM audit WHERE created < now() - interval '1 year'; END $$"
        #expect(classify(targeted, isProduction: false, driver: .postgres) == .confirm(.deleteData))
        #expect(classify(targeted, isProduction: true, driver: .postgres) == .confirm(.writeOnProduction))
        let everyRow = "DO LANGUAGE plpgsql $body$ BEGIN DELETE FROM audit; END $body$"
        #expect(classify(everyRow, isProduction: false, driver: .postgres) == .confirm(.deleteWithoutWhere))
        let drop = "DO $$ BEGIN IF true THEN DROP TABLE audit; END IF; END $$"
        #expect(classify(drop, isProduction: false, driver: .postgres) == .confirm(.dropObject))
        #expect(effects("DO $$ BEGIN PERFORM 1; END $$", driver: .postgres) == [.procedural])
    }

    @Test func classifiesCallAndExecAsConfirmOnProduction() {
        let calls: [(String, DriverID)] = [
            ("CALL archive_orders()", .postgres),
            ("CALL archive_orders(30)", .mysql),
            ("EXEC dbo.archive_orders", .sqlserver),
            ("EXECUTE dbo.archive_orders @days = 30", .sqlserver),
        ]
        for (sql, driver) in calls {
            #expect(effects(sql, driver: driver) == [.procedural], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: driver) == .confirm(.writeOnProduction), "\(sql)")
            #expect(classify(sql, isProduction: false, driver: driver) == .safe, "\(sql)")
        }
        // SQL Server runs a bare name that opens a batch as a procedure call.
        #expect(classify("archive_orders", isProduction: true, driver: .sqlserver)
            == .confirm(.unrecognizedOnProduction))
    }

    @Test func classifiesKillAndTerminateBackendAsTypedConfirmOnProduction() {
        #expect(classify("KILL 42", isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "42", reason: .terminateSession))
        #expect(classify("KILL QUERY 42", isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "42", reason: .terminateSession))
        #expect(classify("KILL 53", isProduction: true, driver: .sqlserver)
            == .typedConfirm(objectName: "53", reason: .terminateSession))
        #expect(classify("SELECT pg_terminate_backend(4242)", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "4242", reason: .terminateSession))
        // No single session named: the database name is typed instead.
        #expect(classify(
            "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE usename = 'etl'",
            isProduction: true, driver: .postgres
        ) == .typedConfirm(objectName: "appdb", reason: .terminateSession))
        #expect(classify("KILL 42", isProduction: false, driver: .mysql) == .confirm(.terminateSession))
        #expect(classify("SELECT pg_terminate_backend(4242)", isProduction: false, driver: .postgres)
            == .confirm(.terminateSession))
    }

    @Test func classifiesCopyToProgramAsConfirmOnProduction() {
        let statements: [(String, DriverID)] = [
            ("COPY t TO PROGRAM 'gzip > /tmp/t.gz'", .postgres),
            ("COPY t FROM '/tmp/t.csv' WITH (FORMAT csv)", .postgres),
            ("LOAD DATA INFILE '/tmp/t.csv' INTO TABLE t", .mysql),
        ]
        for (sql, driver) in statements {
            #expect(effects(sql, driver: driver) == [.serverSideEffect], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: driver) == .confirm(.writeOnProduction), "\(sql)")
        }
    }

    // MARK: ANALYZE runs a write on MariaDB and only gathers statistics elsewhere

    @Test func classifiesMariaDBAnalyzeUpdateAsWrite() {
        #expect(classify("ANALYZE UPDATE t SET a = 1 WHERE id = 1", isProduction: true, driver: .mysql)
            == .confirm(.writeOnProduction))
        #expect(classify("ANALYZE UPDATE t SET a = 1", isProduction: false, driver: .mysql)
            == .confirm(.updateWithoutWhere))
        #expect(classify("ANALYZE SELECT * FROM t", isProduction: true, driver: .mysql) == .safe)
    }

    @Test func mariadbAnalyzeDeleteIsClassifiedAsDelete() {
        #expect(classify("ANALYZE DELETE FROM t", isProduction: true, driver: .mysql)
            == .confirm(.deleteWithoutWhere))
        #expect(classify("ANALYZE DELETE FROM t", isProduction: false, driver: .mysql)
            == .confirm(.deleteWithoutWhere))
        #expect(classify("ANALYZE DELETE FROM t WHERE id = 1", isProduction: false, driver: .mysql)
            == .confirm(.deleteData))
    }

    @Test func mariadbAnalyzeFormatJSONUpdateOnProductionConfirms() {
        #expect(classify("ANALYZE FORMAT=JSON UPDATE t SET a = 1 WHERE id = 2", isProduction: true, driver: .mysql)
            == .confirm(.writeOnProduction))
        #expect(classify("ANALYZE FORMAT = JSON DELETE FROM t", isProduction: true, driver: .mysql)
            == .confirm(.deleteWithoutWhere))
    }

    @Test func mysqlAnalyzeTableStaysSafe() {
        for sql in ["ANALYZE TABLE t", "ANALYZE NO_WRITE_TO_BINLOG TABLE t", "ANALYZE LOCAL TABLE t1, t2"] {
            #expect(effects(sql, driver: .mysql) == [.statistics], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: .mysql) == .safe, "\(sql)")
        }
    }

    @Test func postgresAnalyzeTableStaysSafe() {
        for sql in ["ANALYZE", "ANALYZE t", "ANALYZE VERBOSE t", "ANALYZE t (a, b)", "ANALYZE (VERBOSE) t"] {
            #expect(classify(sql, isProduction: true, driver: .postgres) == .safe, "\(sql)")
        }
    }

    // MARK: WHERE, statement boundaries and ambiguous text

    @Test func whereInsideSubqueryDoesNotCountAsTopLevelWhere() {
        let update = "UPDATE t SET a = (SELECT max(x) FROM u WHERE u.k = 1)"
        #expect(classify(update, isProduction: false, driver: .postgres) == .confirm(.updateWithoutWhere))
        #expect(classify(update, isProduction: true, driver: .postgres) == .confirm(.updateWithoutWhere))
        #expect(classify("DELETE FROM t WHERE id IN (SELECT id FROM u WHERE u.k = 1)", isProduction: false, driver: .postgres)
            == .confirm(.deleteData))
    }

    @Test func transactSQLSecondStatementWithoutSemicolonIsClassified() {
        let batch = "SELECT 1\nDELETE FROM t"
        #expect(classify(batch, isProduction: false, driver: .sqlserver) == .confirm(.deleteWithoutWhere))
        #expect(classify(batch, isProduction: true, driver: .sqlserver) == .confirm(.deleteWithoutWhere))
        #expect(effects(batch, driver: .sqlserver)
            == [.read, .dataWrite(.delete, hasTopLevelWhere: false)])
    }

    @Test func transactSQLBeginEndBlockIsProcedural() {
        #expect(effects("BEGIN\n    PRINT 'x'\nEND", driver: .sqlserver).first == .procedural)
        #expect(classify("BEGIN\n    PRINT 'x'\nEND", isProduction: true, driver: .sqlserver)
            == .confirm(.writeOnProduction))
        #expect(effects("BEGIN TRY\n    SELECT 1\nEND TRY", driver: .sqlserver).first == .procedural)
        for sql in ["BEGIN TRAN", "BEGIN TRANSACTION", "BEGIN DISTRIBUTED TRANSACTION"] {
            #expect(effects(sql, driver: .sqlserver) == [.transactionControl], "\(sql)")
        }
    }

    @Test func ambiguousTextConfirmsOnProduction() {
        // With no engine known, a backslash in a literal reads two ways.
        #expect(classify(#"SELECT 'a\' FROM t"#, isProduction: true) == .confirm(.unrecognizedOnProduction))
        // MySQL with NO_BACKSLASH_ESCAPES ends this literal at the escaped
        // quote, and the rest of the text becomes statements of its own.
        let escapedQuote = #"SELECT * FROM t WHERE a = 'x\' OR 1 = 1; DROP TABLE t; -- '"#
        #expect(effects(escapedQuote, driver: .mysql).contains(.unknown))
        #expect(classify(escapedQuote, isProduction: true, driver: .mysql) == .confirm(.unrecognizedOnProduction))
        #expect(classify("SELECT 'unterminated", isProduction: true, driver: .postgres)
            == .confirm(.unrecognizedOnProduction))
        // Off production an unrecognised statement runs as before.
        #expect(classify(#"SELECT 'a\' FROM t"#, isProduction: false) == .safe)
    }

    /// SQL Server, SQLite and libSQL never read a backslash as an escape in
    /// a literal, so a path ending in one reads only one way there.
    @Test(arguments: [DriverID.sqlserver, .sqlite, .libsql])
    func backslashBeforeQuoteIsPlainTextWhereNoEngineEscapes(driver: DriverID) {
        #expect(classify(#"SELECT * FROM files WHERE path = 'C:\'"#, isProduction: true, driver: driver) == .safe)
    }

    /// An analyzed statement has its own danger, whatever its kind; with
    /// none there to read, nothing is proven.
    @Test func explainAnalyzeOfUnlistedStatementIsNotARead() {
        #expect(classify("EXPLAIN ANALYZE REFRESH MATERIALIZED VIEW v", isProduction: true, driver: .postgres)
            == .confirm(.writeOnProduction))
        #expect(classify("EXPLAIN ANALYZE", isProduction: true, driver: .mysql) == .confirm(.unrecognizedOnProduction))
    }

    /// MySQL's DESCRIBE and DESC are synonyms of EXPLAIN, ANALYZE form
    /// included, which runs the statement
    /// (https://dev.mysql.com/doc/refman/8.4/en/explain.html).
    @Test func mysqlDescribeAnalyzeIsClassifiedByTheStatementItRuns() {
        #expect(classify("DESC ANALYZE DELETE t1 FROM t1 JOIN t2 ON t1.id = t2.id", isProduction: true, driver: .mysql)
            == .confirm(.deleteWithoutWhere))
        #expect(classify("DESCRIBE ANALYZE SELECT sleep(10)", isProduction: true, driver: .mysql)
            == .confirm(.writeOnProduction))
        for sql in ["DESC t", "DESCRIBE t col", "DESCRIBE SELECT * FROM t", "DESC FORMAT=JSON SELECT 1"] {
            #expect(classify(sql, isProduction: true, driver: .mysql) == .safe, "\(sql)")
        }
    }

    // MARK: Calls behind quoting or a cursor

    @Test func quotedSideEffectFunctionNameIsStillACall() {
        #expect(classify(#"SELECT "pg_terminate_backend"(4242)"#, isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "4242", reason: .terminateSession))
        #expect(classify(#"SELECT pg_catalog."pg_cancel_backend"(7)"#, isProduction: false, driver: .postgres)
            == .confirm(.terminateSession))
        let calls: [(String, DriverID)] = [
            (#"SELECT "setval"('s', 1)"#, .postgres),
            (#"SELECT "lo_unlink"(42)"#, .postgres),
            ("SELECT `sleep`(10)", .mysql),
            ("SELECT * FROM [OPENQUERY](remote, 'DELETE FROM t')", .sqlserver),
            (#"SELECT "load_extension"('x')"#, .sqlite),
            ("SELECT [load_extension]('x')", .sqlite),
            ("SELECT `load_extension`('x')", .libsql),
            (#"SELECT * FROM "OPENQUERY"(remote, 'SELECT 1')"#, .sqlserver),
        ]
        for (sql, driver) in calls {
            #expect(effects(sql, driver: driver) == [.serverSideEffect], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: driver) == .confirm(.writeOnProduction), "\(sql)")
        }
        // A Unicode escape can spell any name, so the call is not proven
        // harmless.
        #expect(classify(#"SELECT U&"\0070g_sleep"(1)"#, isProduction: true, driver: .postgres)
            == .confirm(.unrecognizedOnProduction))
        // A quoted name that is a column-alias list, or calls nothing listed,
        // stays a read.
        for sql in [
            #"WITH "recent"(id) AS (SELECT 1) SELECT * FROM "recent""#,
            #"SELECT * FROM generate_series(1, 3) AS "g"(n)"#,
            #"SELECT "lower"(name) FROM t"#,
        ] {
            #expect(classify(sql, isProduction: true, driver: .postgres) == .safe, "\(sql)")
        }
    }

    /// A cursor runs its query when it is fetched, and FETCH names only the
    /// cursor, so the query is classified where the cursor is declared.
    @Test func cursorQueryIsClassifiedWhereItIsDeclared() {
        #expect(classify(
            "DECLARE c CURSOR FOR SELECT pg_terminate_backend(pid) FROM pg_stat_activity",
            isProduction: true, driver: .postgres
        ) == .typedConfirm(objectName: "appdb", reason: .terminateSession))
        #expect(classify(
            "DECLARE c CURSOR FOR SELECT * FROM OPENQUERY(remote, 'SELECT 1')", isProduction: true, driver: .sqlserver
        ) == .confirm(.writeOnProduction))
        #expect(classify("DECLARE c CURSOR FOR SELECT * FROM t", isProduction: true, driver: .postgres) == .safe)
        #expect(classify("DECLARE @n int = 1", isProduction: true, driver: .sqlserver) == .safe)
    }

    // MARK: SET STATEMENT

    /// MariaDB runs the statement behind FOR, so it asks what that statement
    /// asks alone.
    @Test(arguments: [
        "DELETE FROM t", "DELETE FROM t WHERE id = 1", "UPDATE t SET a = 1", "UPDATE t SET a = 1 WHERE id = 1",
        "INSERT INTO t VALUES (1)", "REPLACE INTO t VALUES (1)", "DROP TABLE t", "TRUNCATE TABLE t",
        "ALTER TABLE t DROP COLUMN a", "SELECT * FROM t", "SELECT * FROM t FOR UPDATE", "EXPLAIN DELETE FROM t",
        "ANALYZE DELETE FROM t", "CALL change_it()", "WITH a AS (SELECT 1) SELECT * FROM a",
    ])
    func setStatementAsksWhatTheStatementBehindForAsks(sql: String) {
        let openings = [
            "SET STATEMENT max_statement_time = 1 FOR ", "set statement a = 1, b = 'x for y' /* FOR */ for ",
            "SET STATEMENT a = (SELECT 1 FROM u FOR UPDATE) FOR ",
        ]
        for opening in openings {
            for isProduction in [true, false] {
                let alone = classify(sql, isProduction: isProduction, driver: .mysql)
                #expect(classify(opening + sql, isProduction: isProduction, driver: .mysql) == alone, "\(opening)\(sql)")
            }
            #expect(effects(opening + sql, driver: .mysql) == effects(sql, driver: .mysql), "\(opening)\(sql)")
        }
    }

    @Test func setStatementWithoutAStatementIsNotRecognized() {
        for sql in [
            "SET STATEMENT a = 1", "SET STATEMENT a = 1 FOR", "SET STATEMENT a = 1 FOR SET STATEMENT b = 1 FOR SELECT 1",
        ] {
            #expect(effects(sql, driver: .mysql) == [.unknown], "\(sql)")
        }
        // A function in a value is called.
        #expect(effects("SET STATEMENT a = sleep(5) FOR SELECT 1", driver: .mysql) == [.serverSideEffect, .read])
        // A variable with that name.
        #expect(effects("SET statement = 1", driver: .mysql) == [.sessionState])
        #expect(effects("SET statement TO 1", driver: .postgres) == [.sessionState])
    }

    /// Each EXPLAIN between them would otherwise be one more call.
    @Test func aLongRunOfSetStatementsIsReadOnce() {
        let sql = String(repeating: "SET STATEMENT a = 1 FOR EXPLAIN ", count: 5_000) + "SELECT 1"
        #expect(effects(sql, driver: .mysql).contains(.unknown))
        #expect(DangerGuard.classificationSteps(sql, driver: .mysql) <= 12 * sql.unicodeScalars.count)
    }

    // MARK: Reads never ask

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql, .sqlserver, .dynamodb])
    func commonReadsDoNotPromptOnProduction(driver: DriverID) {
        var reads = [
            "SELECT comment FROM posts",
            "SELECT load, comment, open, close FROM prices WHERE id = 1",
            "SELECT * FROM t WHERE id = 1",
            "WITH x AS (SELECT 1 AS a) SELECT a FROM x",
            "SELECT replace(name, 'a', 'b') FROM t",
            "SELECT count(*) FROM t; SELECT max(id) FROM t;",
        ]
        switch driver {
        case .postgres:
            reads += [
                "TABLE t", "VALUES (1)", "SHOW search_path", "EXPLAIN SELECT 1",
                "EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM t", "SELECT currval('s'), now()",
                "SELECT * FROM t WHERE a = $1", "SELECT $$quoted$$",
            ]
        case .mysql:
            reads += [
                #"SELECT * FROM t WHERE n LIKE 'a\_b'"#, "DESCRIBE t", "DESC t", "SHOW TABLES",
                "TABLE t", "VALUES ROW(1)", "EXPLAIN SELECT * FROM t", "EXPLAIN FORMAT=JSON SELECT 1",
                "SELECT `order` FROM `t`", "SELECT LAST_INSERT_ID()",
            ]
        case .sqlite, .libsql:
            reads += [
                "PRAGMA table_info(t)", "PRAGMA table_info('t')", "PRAGMA main.index_list(t)",
                "PRAGMA foreign_key_list(t)", "PRAGMA user_version", "EXPLAIN QUERY PLAN SELECT * FROM t",
                "VALUES (1)", "SELECT * FROM [t]",
            ]
        case .sqlserver:
            reads += [
                "SELECT TOP 10 * FROM [dbo].[t]", "SELECT * FROM t WITH (NOLOCK)",
                "SELECT * FROM t ORDER BY id OFFSET 0 ROWS FETCH NEXT 10 ROWS ONLY",
            ]
        default:
            reads += [#"SELECT * FROM "t" WHERE pk = 'a'"#]
        }
        for sql in reads {
            #expect(classify(sql, isProduction: true, driver: driver) == .safe, "\(driver): \(sql)")
        }
    }

    /// The assistant runs a statement without its approval card only when
    /// the strict proof accepts it. Every such statement must also need no
    /// prompt, or an automatic run would raise a native alert behind the
    /// chat.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .libsql, .sqlserver, .dynamodb])
    func strictlyProvenReadsNeverPromptOnProduction(driver: DriverID) {
        let candidates = [
            "SELECT 1", "SELECT * FROM t WHERE a = 'x'", "WITH x AS (SELECT 1) SELECT * FROM x",
            "SHOW TABLES", "SHOW search_path", "EXPLAIN SELECT * FROM t", "EXPLAIN QUERY PLAN SELECT 1",
            "SELECT a, b FROM t JOIN u ON t.id = u.id ORDER BY a LIMIT 10", "SELECT currval('s')",
            "SELECT * FROM t WHERE created > now() - interval '1 day'", "SELECT count(*) FROM t;",
        ]
        for sql in candidates where SQLReadProof.isPortablyReadOnly(sql, driver: driver) {
            #expect(classify(sql, isProduction: true, driver: driver) == .safe, "\(driver): \(sql)")
        }
    }

    // MARK: Data loss off production

    @Test func alterDropColumnConfirmsOffProduction() {
        let losses: [(String, DriverID)] = [
            ("ALTER TABLE t DROP COLUMN c", .postgres),
            ("ALTER TABLE t DROP CONSTRAINT t_fk", .postgres),
            ("ALTER TABLE t DROP c", .mysql),
            ("ALTER TABLE t DROP PRIMARY KEY", .mysql),
            ("ALTER TABLE t DROP FOREIGN KEY fk", .mysql),
            ("ALTER TABLE t DROP PARTITION p0", .mysql),
            ("ALTER TABLE t DROP COLUMN c", .sqlserver),
        ]
        for (sql, driver) in losses {
            #expect(effects(sql, driver: driver) == [.dataLossDDL], "\(sql)")
            #expect(classify(sql, isProduction: false, driver: driver) == .confirm(.dropColumn), "\(sql)")
        }
        #expect(classify("ALTER TABLE public.t DROP COLUMN c", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "t", reason: .dropColumn))
        for (sql, driver) in [
            ("ALTER TABLE t ALTER COLUMN c DROP DEFAULT", DriverID.postgres),
            ("ALTER TABLE t ALTER COLUMN c DROP NOT NULL", .postgres),
            ("ALTER TABLE t DROP INDEX i", .mysql),
            ("ALTER TABLE t ADD COLUMN c int", .postgres),
        ] {
            #expect(classify(sql, isProduction: false, driver: driver) == .safe, "\(sql)")
            #expect(classify(sql, isProduction: true, driver: driver) == .confirm(.writeOnProduction), "\(sql)")
        }
    }

    // MARK: Privileges and server settings

    @Test func mysqlSetPasswordIsPrivilege() {
        let sql = "SET PASSWORD FOR 'bob'@'%' = 'hunter2'"
        let operations = DangerGuard.classify(sql, driver: .mysql)
        #expect(operations.map(\.effect) == [.privilege])
        #expect(classify(sql, isProduction: true, driver: .mysql) == .confirm(.writeOnProduction))
        #expect(operations.allSatisfy { !$0.display.contains("hunter2") })
        let created = DangerGuard.classify("CREATE USER 'bob'@'%' IDENTIFIED BY 'hunter2'", driver: .mysql)
        #expect(created.map(\.effect) == [.privilege])
        #expect(created.allSatisfy { !$0.display.contains("hunter2") })
        let altered = DangerGuard.classify("ALTER ROLE bob WITH PASSWORD 'hunter2'", driver: .postgres)
        #expect(altered.allSatisfy { !$0.display.contains("hunter2") })
    }

    /// Text the engine could read two ways is shown as an extra operation,
    /// and a password in a dollar-quoted literal is still a password.
    @Test func passwordStaysMaskedInAmbiguousOrDollarQuotedText() {
        let statements: [(String, DriverID)] = [
            (#"ALTER USER 'bob'@'%' IDENTIFIED BY 'hun\'ter2'"#, .mysql),
            (#"ALTER ROLE bob WITH PASSWORD 'hun\'ter2'"#, .postgres),
            ("ALTER ROLE bob PASSWORD $$hunter2$$", .postgres),
            ("ALTER ROLE bob PASSWORD $pw$hunter2$pw$", .postgres),
            ("ALTER USER 'bob'@'%' IDENTIFIED BY 'new' REPLACE 'hunter2'", .mysql),
            ("SET PASSWORD FOR 'bob'@'%' = 'new' REPLACE 'hunter2'", .mysql),
        ]
        for (sql, driver) in statements {
            let operations = DangerGuard.classify(sql, driver: driver)
            #expect(!operations.isEmpty, "\(sql)")
            for operation in operations {
                #expect(!operation.display.contains("ter2"), "\(sql) shown as \(operation.display)")
            }
        }
        // The current password after REPLACE is part of the account change,
        // not a REPLACE statement.
        #expect(effects("ALTER USER 'bob'@'%' IDENTIFIED BY 'new' REPLACE 'old'", driver: .mysql) == [.privilege])
    }

    @Test func mysqlSetGlobalConfirmsOnProduction() {
        for sql in [
            "SET GLOBAL max_connections = 500", "SET PERSIST max_connections = 500",
            "SET @@GLOBAL.max_connections = 500", "SET @@persist.max_connections = 500",
            "SET sql_mode = '', GLOBAL max_connections = 500",
        ] {
            #expect(effects(sql, driver: .mysql) == [.serverSideEffect], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: .mysql) == .confirm(.writeOnProduction), "\(sql)")
        }
        for sql in ["SET NAMES utf8mb4", "SET @x = 1", "SET SESSION sql_mode = ''", "USE shop"] {
            #expect(classify(sql, isProduction: true, driver: .mysql) == .safe, "\(sql)")
        }
    }

    @Test func reindexAndRefreshAreServerSideEffects() {
        for sql in [
            "REINDEX TABLE t", "REFRESH MATERIALIZED VIEW v", "VACUUM FULL t", "CLUSTER t",
            "LOCK TABLE t IN ACCESS EXCLUSIVE MODE", "SELECT setval('s', 1)", "SELECT nextval('s')",
            "SELECT * INTO archived FROM t",
        ] {
            #expect(effects(sql, driver: .postgres) == [.serverSideEffect], "\(sql)")
            #expect(classify(sql, isProduction: true, driver: .postgres) == .confirm(.writeOnProduction), "\(sql)")
            #expect(classify(sql, isProduction: false, driver: .postgres) == .safe, "\(sql)")
        }
    }

    // MARK: The name a typed confirmation asks for

    @Test func dropRoleAsksForRoleName() {
        #expect(classify(#"DROP ROLE "bob""#, isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "bob", reason: .dropAccount))
        #expect(classify("DROP ROLE IF EXISTS bob", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "bob", reason: .dropAccount))
        let generated = PostgresDialect().dropUserSQL(username: "report bot", host: nil) ?? ""
        #expect(classify(generated, isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "report bot", reason: .dropAccount))
    }

    @Test func dropMySQLUserAsksForUserAtHost() {
        #expect(classify("DROP USER 'bob'@'%'", isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "bob@%", reason: .dropAccount))
        #expect(classify("DROP USER IF EXISTS 'bob'@localhost", isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "bob@localhost", reason: .dropAccount))
        let generated = MySQLDialect().dropUserSQL(username: "bob", host: "10.0.0.%") ?? ""
        #expect(classify(generated, isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "bob@10.0.0.%", reason: .dropAccount))
    }

    @Test func dropUserTypedConfirmOffProduction() {
        #expect(classify("DROP USER bob", isProduction: false, driver: .postgres)
            == .typedConfirm(objectName: "bob", reason: .dropAccount))
        let generated = SQLServerDialect().dropUserSQL(username: "bob", host: nil) ?? ""
        #expect(classify(generated, isProduction: false, driver: .sqlserver)
            == .typedConfirm(objectName: "bob", reason: .dropAccount))
        // The switch for soft deletion confirms does not turn it off.
        let lenient = ProtectionPolicy(isProduction: false, softDeletionConfirms: false)
        #expect(ProtectionGate.level(
            for: [DangerGuard.classify("DROP USER bob", driver: .postgres)], policy: lenient, target: Self.target
        ) == .typedConfirm(objectName: "bob", reason: .dropAccount))
        #expect(ProtectionGate.level(
            for: [DangerGuard.classify("DROP TABLE t", driver: .postgres)], policy: lenient, target: Self.target
        ) == .safe)
    }

    @Test func quotedNameWithDotIsNotSplit() {
        #expect(classify(#"DROP TABLE "a.b""#, isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "a.b", reason: .dropOnProduction))
        #expect(classify(#"DROP TABLE public."a.b""#, isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "a.b", reason: .dropOnProduction))
        #expect(classify("DROP TABLE [dbo].[a.b]", isProduction: true, driver: .sqlserver)
            == .typedConfirm(objectName: "a.b", reason: .dropOnProduction))
        #expect(classify("TRUNCATE TABLE `a.b`", isProduction: true, driver: .mysql)
            == .typedConfirm(objectName: "a.b", reason: .truncateOnProduction))
    }

    @Test func typedConfirmNeverExpectsEmptyName() {
        for sql in ["DROP TABLE", "TRUNCATE", "DROP", "KILL", "DROP TABLE \"\""] {
            let level = classify(sql, isProduction: true, driver: .postgres)
            guard case .typedConfirm(let name, _) = level else {
                Issue.record("\(sql) should need a typed confirmation, got \(level)")
                continue
            }
            #expect(name == "appdb", "\(sql)")
        }
        let noDatabase = WriteTarget(sessionID: UUID(), connectionName: "Local file", databaseName: nil, driver: .sqlite)
        #expect(classify("DROP TABLE", isProduction: true, driver: .sqlite, target: noDatabase)
            == .typedConfirm(objectName: "Local file", reason: .dropOnProduction))
    }

    @Test func multiObjectDropAsksForDatabaseName() {
        #expect(classify("DROP TABLE a, b", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "appdb", reason: .dropOnProduction))
        #expect(classify("TRUNCATE a, b CASCADE", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "appdb", reason: .truncateOnProduction))
        #expect(classify("DROP TABLE a; DROP TABLE b", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "appdb", reason: .dropOnProduction))
        // DROP OWNED names a role, not an object: every object the role
        // owns goes, so the database name is typed.
        #expect(classify("DROP OWNED BY bob CASCADE", isProduction: true, driver: .postgres)
            == .typedConfirm(objectName: "appdb", reason: .dropOnProduction))
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite, .sqlserver])
    func offProductionPlainUpdateWithWhereStaysSafe(driver: DriverID) {
        for sql in [
            "UPDATE t SET a = 1 WHERE id = 2", "INSERT INTO t (a) VALUES (1)",
            "CREATE TABLE t2 (id int)", "GRANT SELECT ON t TO reporting",
        ] {
            #expect(classify(sql, isProduction: false, driver: driver) == .safe, "\(driver): \(sql)")
        }
    }

    @Test func transactionControlNeverPromptsOnProduction() {
        let byDriver: [DriverID: [String]] = [
            .postgres: [
                "BEGIN", "BEGIN ISOLATION LEVEL SERIALIZABLE", "START TRANSACTION", "COMMIT", "END",
                "ROLLBACK", "ABORT", "SAVEPOINT a", "RELEASE SAVEPOINT a", "ROLLBACK TO SAVEPOINT a",
            ],
            .mysql: ["BEGIN", "BEGIN WORK", "START TRANSACTION", "COMMIT", "ROLLBACK"],
            .sqlite: ["BEGIN", "BEGIN IMMEDIATE", "COMMIT", "END", "ROLLBACK"],
            .sqlserver: ["BEGIN TRAN", "COMMIT TRANSACTION", "ROLLBACK TRAN", "SAVE TRANSACTION a"],
        ]
        for (driver, statements) in byDriver {
            for sql in statements {
                #expect(classify(sql, isProduction: true, driver: driver) == .safe, "\(driver): \(sql)")
            }
        }
    }

    /// The statements a transaction of the app sends are approved with the
    /// writes in it, so none may ask on its own.
    @Test func theAppsTransactionStatementsNeverPromptOnProduction() {
        let dialects: [DriverID: any SQLDialect] = [
            .postgres: PostgresDialect(), .mysql: MySQLDialect(), .sqlite: SQLiteDialect(), .sqlserver: SQLServerDialect(),
        ]
        for (driver, dialect) in dialects {
            let transactions = dialect.transactions
            let statements: [String?] = [
                transactions.begin, transactions.beginWriting, transactions.commit, transactions.rollback,
                transactions.savepoint("s"), transactions.rollbackToSavepoint("s"), transactions.releaseSavepoint("s"),
                transactions.stateQuery,
            ]
            for sql in statements.compactMap({ $0 }) {
                #expect(classify(sql, isProduction: true, driver: driver) == .safe, "\(driver): \(sql)")
            }
        }
    }

    /// Statements the app generates for its own screens run on production
    /// connections without a prompt.
    @Test func appGeneratedReadsNeverPromptOnProduction() throws {
        let dialects: [(DriverID, any SQLDialect)] = [
            (.postgres, PostgresDialect()), (.mysql, MySQLDialect()), (.sqlserver, SQLServerDialect()),
            (.sqlite, SQLiteDialect()),
        ]
        let table = TableRef(name: "orders")
        for (driver, dialect) in dialects {
            var statements = [dialect.select(from: table, whereClause: nil, orderBy: nil, limit: 1000)]
            let plan = try dialect.planSteps(for: PlanRequest(statement: "SELECT * FROM orders", kind: .estimated))
            statements.append(plan.plan)
            if let sql = dialect.processListSQL() { statements.append(sql) }
            if let activity = dialect.activity {
                let current = activity.current
                statements += [activity.access, activity.login, activity.limited?.sql, current?.sql, current?.limited.sql].compactMap { $0 }
                statements += activity.progress
                statements += activity.lockWaits.flatMap(\.statements)
            }
            for sql in statements {
                #expect(classify(sql, isProduction: true, driver: driver) == .safe, "\(driver): \(sql)")
            }
        }
    }

    // MARK: Cost

    /// Every statement is classified before it runs, often on the main
    /// actor and before any query timeout, so classification stays linear
    /// in the length of the text.
    @Test func longStatementsAreClassifiedInLinearSteps() {
        let assignments = (1...3_000).map { "c\($0) = $\($0)" }.joined(separator: ", ")
        let update = "UPDATE t SET \(assignments) WHERE note = 'a -- b' AND \"Mixed\" = $fn$ x $fn$ /* c */"
        let ctes = (1...2_000).map { "c\($0) AS (DELETE FROM t\($0) WHERE id = \($0) RETURNING *)" }
            .joined(separator: ", ")
        let nested = "WITH \(ctes) SELECT 1"
        let dollars = "SELECT $" + String(repeating: "a", count: 1_000) + "$" + String(repeating: "$", count: 2_000)
        for sql in [update, nested, dollars] {
            #expect(DangerGuard.classificationSteps(sql, driver: .postgres) <= 12 * sql.unicodeScalars.count)
        }
        #expect(classify(update, isProduction: false, driver: .postgres) == .safe)
    }
}
