import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

/// How an EXPLAIN is classified: as a read when the server is known to plan
/// the statement behind it and no more, otherwise as that statement. What
/// the servers do with these texts is checked by `ExplainServerTests`.
@Suite("Explain classification")
struct ExplainClassificationTests {
    private static let update = "UPDATE t SET a = 1 WHERE id = 1"

    private func effects(_ sql: String, _ driver: DriverID?) -> [WriteEffect] {
        DangerGuard.classify(sql, driver: driver).map(\.effect)
    }

    private func level(_ sql: String, _ driver: DriverID?) -> DangerLevel {
        DangerGuard.classify(
            sql, isProduction: true, driver: driver,
            target: WriteTarget(sessionID: UUID(), connectionName: "Orders", databaseName: "appdb", driver: driver)
        )
    }

    // MARK: PostgreSQL

    /// Each prefix makes PostgreSQL run the UPDATE behind it, or is not
    /// known to keep it from running: a value the server refuses, or a name
    /// written with escapes.
    @Test(arguments: [
        "ANALYZE", "ANALYSE", "ANALYZE VERBOSE", "analyze /* a */ verbose -- b\n",
        "(ANALYZE)", "(ANALYSE)", #"("analyze")"#, #"( /* a */ "analyze" /* b */ )"#, #"(COSTS off, "analyze")"#,
        "(ANALYZE true)", "(ANALYZE on)", "(ANALYZE 1)", "(ANALYZE 'on')", #"("analyze" "true")"#,
        "(ANALYZE false, ANALYZE)", "(ANALYZE off, ANALYZE on)", #"(ANALYZE 0, "analyze" 1)"#,
        "(ANALYZE maybe)", "(ANALYZE maybe, ANALYZE off)", "(ANALYZE -0)", "(ANALYZE off off)", "(ANALYZE $$off$$)",
        #"(U&"\0061nalyze")"#, #"(U&"\0061nalyze" off)"#, #"(U&"!0061nalyze" UESCAPE '!')"#,
        "(measure)", "(COSTS off, measure)", "((ANALYZE))", "()", "(,)",
    ])
    func postgresOptionsThatMayRunTheStatement(options: String) {
        let sql = "EXPLAIN \(options) \(Self.update)"
        #expect(effects(sql, .postgres) == [.dataWrite(.update, hasTopLevelWhere: true)])
        #expect(level(sql, .postgres) == .confirm(.writeOnProduction))
    }

    @Test(arguments: [
        "", "VERBOSE", "/* ANALYZE */", "-- ANALYZE\n", "(VERBOSE)", "(COSTS off, FORMAT JSON)", #"("costs" off)"#,
        "(ANALYZE false)", "(ANALYZE off)", "(ANALYZE 0)", "(ANALYZE 'off')", "(ANALYZE 'False')",
        #"("analyze" "off")"#, "(ANALYSE OFF)", "(ANALYZE, ANALYZE false)", #"(ANALYZE on, BUFFERS, "analyze" 0)"#,
        "(GENERIC_PLAN)", "(SETTINGS, BUFFERS, WAL off, TIMING off, SUMMARY, MEMORY, SERIALIZE none, IO off)",
        "(DEBUG, RANGE_TABLE, PLAN_ADVICE)", "(FORMAT 'analyze')",
    ])
    func postgresOptionsThatOnlyPlan(options: String) {
        for statement in [
            Self.update, "DELETE FROM t", "INSERT INTO t VALUES (nextval('s'))", "SELECT nextval('s')",
            "MERGE INTO t USING u ON t.id = u.id WHEN MATCHED THEN DELETE",
            "WITH gone AS (DELETE FROM t RETURNING id) SELECT * FROM gone", "SELECT * FROM t FOR UPDATE",
            "CREATE TABLE copy AS SELECT * FROM t", "CREATE MATERIALIZED VIEW v AS SELECT 1",
            "REFRESH MATERIALIZED VIEW v", "DECLARE c CURSOR FOR SELECT nextval('s')",
            "EXECUTE saved", "EXECUTE saved(1, 'a', NULL, -2.5)", "TABLE t", "VALUES (nextval('s'))",
            "(SELECT 1) UNION (SELECT 2)", "((SELECT 1))", "(VALUES (1))", "(TABLE t)", "(WITH a AS (SELECT 1) TABLE a)",
        ] {
            let sql = "EXPLAIN \(options) \(statement)"
            #expect(effects(sql, .postgres) == [.read], "\(sql)")
            #expect(level(sql, .postgres) == .safe, "\(sql)")
        }
    }

    /// The danger is that of the statement that runs, not a flat warning.
    @Test func postgresStatementsBehindAnAnalyze() {
        for prefix in ["ANALYZE", #"("analyze")"#] {
            func behind(_ statement: String) -> [WriteEffect] { effects("EXPLAIN \(prefix) \(statement)", .postgres) }
            #expect(behind("SELECT * FROM t") == [.read])
            #expect(behind("(SELECT 1) UNION (SELECT 2)") == [.read])
            #expect(behind("SELECT nextval('s')") == [.serverSideEffect])
            #expect(behind("DELETE FROM t") == [.dataWrite(.delete, hasTopLevelWhere: false)])
            #expect(behind("CREATE TABLE copy AS SELECT 1") == [.schemaChange])
            #expect(behind("DECLARE c CURSOR FOR SELECT nextval('s')").contains(.serverSideEffect))
            #expect(behind("EXECUTE saved") == [.procedural])
            #expect(behind("REFRESH MATERIALIZED VIEW v") == [.serverSideEffect])
            #expect(level("EXPLAIN \(prefix) DELETE FROM t", .postgres) == .confirm(.deleteWithoutWhere))
        }
    }

    /// PostgreSQL computes the parameters of a prepared statement to plan
    /// it, without ANALYZE too, so a function called there runs.
    @Test(arguments: [
        "nextval('s')", #""archive_orders"(2)"#, "1, archive_orders(2)", "'1'::wrapped", "1 + 1", "(SELECT nextval('s'))",
        "CAST('1' AS wrapped)",
    ])
    func executeParametersThatCanRunAFunction(parameters: String) {
        for prefix in ["", "VERBOSE", "(COSTS off)", "(ANALYZE off)", "ANALYZE"] {
            #expect(effects("EXPLAIN \(prefix) EXECUTE saved(\(parameters))", .postgres) == [.procedural], "\(prefix)")
        }
        #expect(level("EXPLAIN CREATE TABLE copy AS EXECUTE saved(\(parameters))", .postgres) != .safe)
    }

    @Test func aPrefixWithNoStatementBehindIt() {
        #expect(effects("EXPLAIN", .postgres) == [.read])
        #expect(effects("EXPLAIN ANALYZE", .postgres) == [.unknown])
        #expect(effects("EXPLAIN (ANALYZE", .postgres).contains(.unknown))
        #expect(effects("EXPLAIN LISTEN c", .postgres) == [.sessionState])
        #expect(effects("EXPLAIN archive_orders", .postgres) == [.unknown])
    }

    // MARK: MySQL and MariaDB

    /// DESCRIBE and DESC are EXPLAIN there
    /// (https://dev.mysql.com/doc/refman/8.4/en/explain.html).
    @Test(arguments: ["EXPLAIN", "DESCRIBE", "DESC"])
    func mysqlFormsThatOnlyPlan(verb: String) {
        for options in [
            "", "FORMAT=JSON", "FORMAT = 'json'", "FORMAT=`TREE`", "FORMAT=TRADITIONAL", "EXTENDED", "EXTENDED ALL",
            "PARTITIONS", "FOR SCHEMA shop", "FOR DATABASE `shop`", "FORMAT=JSON FOR SCHEMA shop", "/* ANALYZE */",
            "/*!50100 PARTITIONS */",
        ] {
            for statement in [
                Self.update, "DELETE FROM t", "INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = 1",
                "REPLACE INTO t VALUES (1)", "SELECT * FROM t FOR UPDATE", "SELECT t.analyze FROM t",
                "UPDATE t JOIN u ON t.id = u.id SET t.a = 1",
            ] {
                let sql = "\(verb) \(options) \(statement)"
                #expect(effects(sql, .mysql) == [.read], "\(sql)")
            }
        }
        // The plan goes to a user variable of the session, as with SET.
        for variable in ["@plan", "@`plan`", "@'plan'"] {
            let sql = "\(verb) FORMAT=JSON INTO \(variable) FOR SCHEMA shop \(Self.update)"
            #expect(effects(sql, .mysql) == [.sessionState], "\(sql)")
            #expect(level(sql, .mysql) == .safe, "\(sql)")
        }
    }

    /// MySQL and MariaDB call some functions to plan a statement, wherever
    /// the value they return decides the plan.
    @Test func mysqlFunctionsCalledToPlan() {
        for statement in [
            "SELECT * FROM (SELECT get_lock('a', 1)) AS d", "SELECT * FROM t WHERE id = get_lock('a', 1)",
            "SELECT (SELECT get_lock('a', 1))", "WITH c AS (SELECT nextval(s)) SELECT * FROM c",
            "UPDATE t SET a = 1 WHERE id = (SELECT nextval(s))", "DELETE FROM t WHERE id = sleep(9)",
            "INSERT INTO t SELECT * FROM (SELECT get_lock('a', 1)) AS d", "SELECT * FROM (SELECT `get_lock`('a', 1)) AS d",
            "UPDATE t JOIN u ON u.id = get_lock('a', 1) SET t.a = 1", "SELECT 1 HAVING get_lock('a', 1)",
            // A partitioned table is pruned by the values.
            "INSERT INTO t VALUES (get_lock('a', 1))", "INSERT INTO t SET id = get_lock('a', 1)",
            "REPLACE INTO t VALUE (get_lock('a', 1))", "INSERT INTO t VALUES (`get_lock`('a', 1))",
        ] {
            #expect(effects("EXPLAIN \(statement)", .mysql) == [.serverSideEffect], "\(statement)")
        }
        for statement in [
            "SELECT get_lock('a', 1), id FROM t WHERE id = 1", "INSERT INTO t VALUES (nextval(s), 1)",
            "UPDATE t SET a = nextval(s) WHERE id = 1", "WITH c AS (SELECT 1) UPDATE t, c SET t.a = 1",
            "SELECT * FROM t WHERE a = replace(b, 'x', 'y') FOR UPDATE", "INSERT INTO t SELECT * FROM u",
            "DELETE FROM t WHERE id IN (SELECT id FROM u)",
        ] {
            #expect(effects("EXPLAIN \(statement)", .mysql) == [.read], "\(statement)")
        }
    }

    @Test(arguments: ["EXPLAIN", "DESCRIBE", "DESC"])
    func mysqlDescriptionsAreReads(verb: String) {
        for rest in [
            "t", "`t`", "shop.t", "`shop`.`t` id", "t 'i%'", "t `id`", "format", "extended", "partitions", "verbose",
            "FOR CONNECTION 5", "FORMAT=JSON FOR CONNECTION 5",
        ] {
            #expect(effects("\(verb) \(rest)", .mysql) == [.read], "\(verb) \(rest)")
        }
    }

    @Test(arguments: [
        "EXPLAIN ANALYZE", "DESCRIBE ANALYZE", "DESC ANALYZE", "EXPLAIN ANALYZE FORMAT=TREE", "EXPLAIN ANALYZE FORMAT='json'",
        "EXPLAIN ANALYZE FOR SCHEMA shop", "EXPLAIN /*!80018 ANALYZE */", "EXPLAIN /* a */ ANALYZE # b\n",
        "ANALYZE", "ANALYZE FORMAT=JSON", "ANALYZE FORMAT='JSON'", "ANALYZE FORMAT=TRADITIONAL", "ANALYZE FORMAT=`json`",
    ])
    func mysqlFormsThatRunTheStatement(prefix: String) {
        #expect(level("\(prefix) UPDATE t, u SET t.a = 1", .mysql) == .confirm(.updateWithoutWhere))
        #expect(level("\(prefix) DELETE FROM t", .mysql) == .confirm(.deleteWithoutWhere))
        #expect(effects("\(prefix) SELECT get_lock('a', 1)", .mysql) == [.serverSideEffect])
        #expect(effects("\(prefix) (SELECT get_lock('a', 1))", .mysql) == [.serverSideEffect])
        #expect(effects("\(prefix) SELECT * FROM t FOR UPDATE", .mysql) == [.lockingRead])
        #expect(effects("\(prefix) SELECT * FROM t", .mysql) == [.read])
    }

    @Test func mysqlAnalyzeIntoAVariable() {
        let sql = "EXPLAIN ANALYZE FORMAT=JSON INTO @plan SELECT get_lock('a', 1)"
        #expect(effects(sql, .mysql) == [.serverSideEffect, .sessionState])
    }

    /// A server older than the version in an executable comment does not see
    /// its text (https://dev.mysql.com/doc/refman/8.4/en/comments.html), so
    /// an ANALYZE after the statement the comment names can be the option.
    @Test func mysqlStatementOnlySomeServersSee() {
        #expect(effects("EXPLAIN /*!99999 SELECT 1 */ ANALYZE SELECT sleep(10)", .mysql).contains(.unknown))
        #expect(level("EXPLAIN /*!99999 SELECT 1 */ ANALYZE DELETE FROM t", .mysql) != .safe)
    }

    /// A server that skips the comment runs the statement behind it, or
    /// reads an option where the others read the value of one before it.
    /// MySQL skips a comment for a newer version and every `/*M!`; MariaDB
    /// also skips `/*!50700` to `/*!99999`
    /// (https://mariadb.com/kb/en/comment-syntax/).
    @Test(arguments: [
        "/*!999999 EXPLAIN */", "/*!80000 EXPLAIN */", "/*M!100100 EXPLAIN */", "/*!999999 DESC */", "/*!50700 DESCRIBE */",
        "/*!999999 EXPLAIN FORMAT=JSON */", "EXPLAIN /*!999999 FOR SCHEMA */ ANALYZE", "EXPLAIN /*!999999 FORMAT= */ ANALYZE",
        "DESC /*!999999 FOR DATABASE */ ANALYZE",
    ])
    func mysqlExplainOnlySomeServersSee(prefix: String) {
        #expect(effects("\(prefix) DELETE FROM t", .mysql).contains(.dataWrite(.delete, hasTopLevelWhere: false)))
        #expect(effects("\(prefix) SELECT get_lock('a', 1)", .mysql).contains(.serverSideEffect))
    }

    @Test func mysqlStatementOnlySomeServersSeeWhole() {
        #expect(effects("EXPLAIN SELECT (/*!999999 1 + */ SELECT get_lock('a', 1))", .mysql) == [.serverSideEffect])
        #expect(effects("EXPLAIN SELECT /*!999999 a, */ b FROM t", .mysql) == [.read])
        // Nothing after the comment need belong to the statement in it.
        #expect(level("/*!999999 EXPLAIN SELECT */ FLUSH TABLES", .mysql) != .safe)
        #expect(level("/*!999999 (EXPLAIN SELECT */ FLUSH TABLES /*!999999 ) */", .mysql) != .safe)
        // Every server reads these.
        #expect(effects("/*!40101 EXPLAIN */ \(Self.update)", .mysql) == [.read])
        #expect(effects("EXPLAIN SELECT /*! STRAIGHT_JOIN */ * FROM t FOR UPDATE", .mysql) == [.read])
    }

    @Test func gatheringStatisticsIsNotAWrappedStatement() {
        for (sql, driver) in [
            ("ANALYZE TABLE t", DriverID.mysql), ("ANALYZE LOCAL TABLE t", .mysql),
            ("ANALYZE t", .postgres), ("ANALYZE values (a)", .postgres), ("ANALYZE (VERBOSE) t (a)", .postgres), ("ANALYZE", .sqlite), ("ANALYZE t", .sqlite),
        ] {
            #expect(effects(sql, driver) == [.statistics], "\(sql)")
        }
    }

    // MARK: SQLite and libSQL

    /// SQLite never runs what it explains
    /// (https://www.sqlite.org/lang_explain.html), apart from the pragmas it
    /// applies while it compiles them
    /// (https://www.sqlite.org/pragma.html).
    @Test(arguments: [DriverID.sqlite, .libsql])
    func sqliteOnlyPlans(driver: DriverID) {
        for prefix in ["EXPLAIN", "EXPLAIN QUERY PLAN", "explain query /* a */ plan"] {
            for statement in [
                Self.update, "DELETE FROM t", "REPLACE INTO t VALUES (1)", "SELECT load_extension('x')", "ANALYZE t",
                "BEGIN", "CREATE TABLE u (a)", "PRAGMA table_info(t)", "PRAGMA foreign_keys", "VACUUM",
            ] {
                #expect(effects("\(prefix) \(statement)", driver) == [.read], "\(prefix) \(statement)")
            }
            for pragma in ["PRAGMA foreign_keys = ON", "PRAGMA main.journal_mode(DELETE)", "PRAGMA wal_checkpoint"] {
                #expect(effects("\(prefix) \(pragma)", driver) == [.serverSideEffect], "\(prefix) \(pragma)")
            }
        }
    }

    // MARK: SQL Server

    /// SQL Server has no EXPLAIN. `SET SHOWPLAN_…` keeps later batches from
    /// running (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql),
    /// which only the session knows, and `SET STATISTICS …` does not, so the
    /// statements after either are what they are without it.
    @Test func sqlServerPlanSwitchesHideNothing() {
        for option in ["SHOWPLAN_XML", "SHOWPLAN_ALL", "SHOWPLAN_TEXT", "STATISTICS XML", "STATISTICS PROFILE", "STATISTICS IO"] {
            #expect(effects("SET \(option) ON", .sqlserver) == [.sessionState])
            for separator in ["\n", ";\n", " "] {
                let sql = "SET \(option) ON\(separator)DELETE FROM t"
                #expect(level(sql, .sqlserver) == .confirm(.deleteWithoutWhere), "\(sql)")
            }
        }
        #expect(effects("EXPLAIN SELECT 1", .sqlserver).contains(.unknown))
        #expect(level("EXPLAIN \(Self.update)", .sqlserver) != .safe)
    }

    // MARK: Callers

    /// The approval dialog shows the whole statement, EXPLAIN included.
    @Test func thePromptShowsTheWholeText() {
        let sql = #"EXPLAIN ("analyze") "# + Self.update
        #expect(DangerGuard.classify(sql, driver: .postgres).map(\.display) == [sql])
    }

    @Test func aScriptIsCountedByWhatItRuns() {
        var estimate = ScriptEstimate()
        estimate.add(DangerGuard.classify(#"EXPLAIN ("analyze") DELETE FROM t"#, driver: .postgres))
        estimate.add(DangerGuard.classify("EXPLAIN DELETE FROM t", driver: .postgres))
        #expect(estimate.count(of: .dataWrite(.delete, hasTopLevelWhere: false)) == 1)
    }

    // MARK: Cost

    /// Words that are options again and again, and options that never end.
    @Test func longPrefixesAreClassifiedInLinearSteps() {
        let repeated = "EXPLAIN " + String(repeating: "ANALYZE ", count: 3_000) + "SELECT 1"
        let options = "EXPLAIN (" + String(repeating: "ANALYZE off, ", count: 3_000) + "ANALYZE off) SELECT 1"
        let parentheses = "EXPLAIN " + String(repeating: "(", count: 3_000)
        let nested = String(repeating: "DESC ", count: 3_000) + "t"
        for driver in [DriverID.postgres, .mysql, .sqlite] {
            for sql in [repeated, options, parentheses, nested] {
                #expect(DangerGuard.classificationSteps(sql, driver: driver) <= 12 * sql.unicodeScalars.count)
            }
        }
    }
}
