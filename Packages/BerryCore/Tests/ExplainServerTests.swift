import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// One EXPLAIN and what it is expected to do.
private struct ExplainCase {
    enum Outcome {
        /// The server plans and changes nothing, and production is not asked.
        case plans
        /// The server runs the statement or part of it, and production is
        /// asked.
        case runs
        /// The server refuses the text. Production is asked, because the
        /// classifier does not know the server's answer.
        case refused
        /// Nothing changes here, but on another server of the family, or
        /// with a partitioned table, it does, so production is asked.
        case runsElsewhere
    }

    let sql: String
    let outcome: Outcome

    static func plans(_ sql: String) -> Self { Self(sql: sql, outcome: .plans) }
    static func runs(_ sql: String) -> Self { Self(sql: sql, outcome: .runs) }
    static func refused(_ sql: String) -> Self { Self(sql: sql, outcome: .refused) }
    static func runsElsewhere(_ sql: String) -> Self { Self(sql: sql, outcome: .runsElsewhere) }
}

/// A production session with objects of its own on a test server.
private struct ExplainFixture: Sendable {
    let session: Session
    let name: String

    @discardableResult
    func rows(_ sql: String) async throws -> [String] {
        var rows: [String] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event {
                rows += batch.map { row in row.map { $0.displayString ?? "NULL" }.joined(separator: ":") }
            }
        }
        return rows
    }

    /// Runs every case past the write gate, with the prompt declined, and
    /// then on the server, comparing what `state` reads before and after.
    /// `reset` undoes what a case left behind.
    func check(
        _ cases: [ExplainCase], state: () async throws -> [String], reset: () async throws -> Void
    ) async throws {
        for item in cases {
            let asks = await QueryService.authorize(
                [item.sql], on: session, presenter: RecordingPrompter(.decline)
            ) == nil
            let before = try await state()
            var refusal: (any Error)?
            do {
                try await rows(item.sql)
            } catch {
                refusal = error
            }
            let changed = try await state() != before
            try await reset()

            #expect(asks == (item.outcome != .plans), "asks: \(item.sql)")
            #expect(changed == (item.outcome == .runs), "changes: \(item.sql)")
            #expect((refusal != nil) == (item.outcome == .refused), "\(item.sql): \(String(describing: refusal))")
        }
    }

    static func with(
        _ server: TestServer, driver: any DatabaseDriver.Type, _ body: (ExplainFixture) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ), isProduction: true)
        let fixture = ExplainFixture(session: session, name: "berry_plan_\(UUID().uuidString.prefix(8).lowercased())")
        var failure: (any Error)?
        do {
            try await fixture.rows("CREATE TABLE \(fixture.name) (id INT PRIMARY KEY, hits INT NOT NULL)")
            try await fixture.rows("INSERT INTO \(fixture.name) VALUES (1, 0)")
            try await body(fixture)
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("DROP TABLE IF EXISTS \(fixture.name)")
        await manager.close(session.id)
        if let failure { throw failure }
    }
}

/// Which options of EXPLAIN make PostgreSQL run the statement
/// (https://www.postgresql.org/docs/current/sql-explain.html).
@Suite("Explain side effects on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresExplainServerTests {
    @Test(arguments: TestServer.postgresFamily)
    func productionIsAskedExactlyWhenTheServerRunsAWrite(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: PostgresDriver.self) { fixture in
            let table = fixture.name
            let update = "UPDATE \(table) SET hits = hits + 1 WHERE id = 1"
            try await fixture.rows("CREATE TEMP SEQUENCE berry_calls")
            try await fixture.rows("PREPARE berry_write AS \(update)")
            try await fixture.rows("PREPARE berry_read(bigint) AS SELECT $1")

            try await fixture.check([
                .plans("EXPLAIN \(update)"),
                .plans("EXPLAIN VERBOSE \(update)"),
                .plans("EXPLAIN (COSTS off, FORMAT JSON) \(update)"),
                .plans("EXPLAIN (ANALYZE false) \(update)"),
                .plans("EXPLAIN (ANALYZE 0) \(update)"),
                .plans("EXPLAIN (ANALYZE 'off') \(update)"),
                .plans(#"EXPLAIN ("analyze" "off") "# + update),
                .plans("EXPLAIN (ANALYZE, ANALYZE false) \(update)"),
                .plans("EXPLAIN /* ANALYZE */ \(update)"),
                .runs("EXPLAIN ANALYZE \(update)"),
                .runs("EXPLAIN ANALYSE /* a */ VERBOSE -- b\n \(update)"),
                .runs("EXPLAIN (ANALYZE) \(update)"),
                .runs(#"EXPLAIN ("analyze") "# + update),
                .runs(#"EXPLAIN (COSTS off, "analyze" "on") "# + update),
                .runs("EXPLAIN (ANALYZE 1) \(update)"),
                .runs("EXPLAIN (ANALYZE false, ANALYZE) \(update)"),
                .runs(#"EXPLAIN (U&"\0061nalyze") "# + update),
                .refused("EXPLAIN (ANALYZE maybe, ANALYZE off) \(update)"),
                .refused(#"EXPLAIN ("ANALYZE") "# + update),
                .refused("EXPLAIN (berry_option) \(update)"),
                .plans("EXPLAIN EXECUTE berry_write"),
                .runs("EXPLAIN ANALYZE EXECUTE berry_write"),
                .plans("EXPLAIN EXECUTE berry_read(1)"),
                .runs("EXPLAIN EXECUTE berry_read(nextval('berry_calls'))"),
                .runs("EXPLAIN (ANALYZE off) EXECUTE berry_read(nextval('berry_calls'))"),
                .runs("EXPLAIN CREATE TABLE \(table)_copy AS EXECUTE berry_read(nextval('berry_calls'))"),
                .plans("EXPLAIN SELECT nextval('berry_calls')"),
                .runs("EXPLAIN ANALYZE SELECT nextval('berry_calls')"),
                .plans("EXPLAIN SELECT (SELECT nextval('berry_calls')) FROM \(table)"),
                .plans("EXPLAIN SELECT * FROM (SELECT nextval('berry_calls')) AS d"),
                .plans("EXPLAIN DECLARE berry_cursor CURSOR FOR SELECT nextval('berry_calls')"),
                .runs("EXPLAIN ANALYZE DECLARE berry_cursor CURSOR FOR SELECT nextval('berry_calls')"),
                .plans("EXPLAIN CREATE TABLE \(table)_copy AS SELECT 1 AS a"),
                .runs("EXPLAIN ANALYZE CREATE TABLE \(table)_copy AS SELECT 1 AS a"),
                .plans("EXPLAIN (SELECT id FROM \(table)) UNION (SELECT 2)"),
            ], state: {
                try await fixture.rows("""
                    SELECT (SELECT hits FROM \(table)), (SELECT last_value || ' ' || is_called FROM berry_calls), \
                    to_regclass('\(table)_copy')
                    """)
            }, reset: {
                try await fixture.rows("DROP TABLE IF EXISTS \(table)_copy")
            })
        }
    }

    /// The read-only connection takes a text by its first word, EXPLAIN
    /// included, so there the server is what refuses the write.
    @Test(arguments: TestServer.postgresFamily)
    func theReadOnlyConnectionRefusesBothForms(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: PostgresDriver.self) { fixture in
            let sequence = "\(fixture.name)_seq"
            try await fixture.rows("CREATE SEQUENCE \(sequence)")
            let readOnly = try await PostgresDriverConnection(config: fixture.session.config)
            var failure: (any Error)?
            do {
                for try await _ in readOnly.execute("PREPARE berry_read(bigint) AS SELECT $1") {}
                try await readOnly.prepareReadOnly()
                for sql in [
                    #"EXPLAIN ("analyze") UPDATE \#(fixture.name) SET hits = 5"#,
                    "EXPLAIN EXECUTE berry_read(nextval('\(sequence)'))",
                ] {
                    await #expect(throws: (any Error).self, "\(sql)") {
                        for try await _ in readOnly.executeReadOnly(sql, timeout: .seconds(10)) {}
                    }
                }
                let after = try await fixture.rows("SELECT hits, (SELECT is_called FROM \(sequence)) FROM \(fixture.name)")
                #expect(after == ["0:false"])
            } catch {
                failure = error
            }
            await readOnly.close()
            _ = try? await fixture.rows("DROP SEQUENCE IF EXISTS \(sequence)")
            if let failure { throw failure }
        }
    }
}

/// Which forms of EXPLAIN and ANALYZE make MySQL and MariaDB run the
/// statement (https://dev.mysql.com/doc/refman/8.4/en/explain.html,
/// https://mariadb.com/kb/en/analyze-statement/). A lock taken by
/// `GET_LOCK` shows that a SELECT ran.
@Suite("Explain side effects on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLExplainServerTests {
    @Test(arguments: TestServer.mysqlFamily)
    func productionIsAskedWheneverTheServerRunsAWrite(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: MySQLDriver.self) { fixture in
            let table = fixture.name
            let update = "UPDATE \(table) SET hits = hits + 1 WHERE id = 1"
            let lock = "SELECT GET_LOCK('\(table)', 0) FROM \(table)"
            let isMariaDB = try await fixture.rows("SELECT VERSION()").first?.contains("MariaDB") == true
            let database = try #require(server.database)

            var cases: [ExplainCase] = [
                .plans("EXPLAIN \(update)"), .plans("DESCRIBE \(update)"), .plans("DESC FORMAT=JSON \(update)"),
                .plans("EXPLAIN FORMAT='json' \(update)"), .plans("EXPLAIN \(lock)"), .plans("DESC \(table)"),
                .plans("DESCRIBE \(table) 'h%'"),
                // As the editor asks for a plan.
                .plans("EXPLAIN FORMAT=JSON \(update)"), .plans("EXPLAIN FORMAT=TRADITIONAL \(update)"),
                .plans("EXPLAIN FORMAT=TRADITIONAL DELETE FROM \(table)"), .plans("EXPLAIN FORMAT=JSON \(lock)"),
                .runs("EXPLAIN FORMAT=JSON SELECT * FROM (SELECT GET_LOCK('\(table)', 0)) AS d"),
                // A plain EXPLAIN calls what the plan depends on.
                .runsElsewhere("EXPLAIN INSERT INTO \(table) VALUES (GET_LOCK('\(table)', 0) + 1, 0)"),
                .plans("EXPLAIN UPDATE \(table) SET hits = GET_LOCK('\(table)', 0) WHERE id = 1"),
                .runs("EXPLAIN SELECT * FROM (SELECT GET_LOCK('\(table)', 0)) AS d"),
                .runs("EXPLAIN SELECT * FROM \(table) JOIN (SELECT GET_LOCK('\(table)', 0) AS n) AS d ON d.n = id"),
                .plans("EXPLAIN SELECT 1 UNION SELECT GET_LOCK('\(table)', 0)"),
                .plans("EXPLAIN SELECT 1 ORDER BY GET_LOCK('\(table)', 0)"),
                .plans("EXPLAIN SELECT MAX(GET_LOCK('\(table)', 0)), id FROM \(table) WHERE id = 1 GROUP BY id"),
                .plans("EXPLAIN SELECT /*!40001 SQL_NO_CACHE */ hits FROM \(table)"),
                // A server older than the version runs what follows.
                .runs("/*!999999 EXPLAIN */ \(update)"), .runs("/*!999999 DESC */ \(update)"),
                .runs("/*!999999 EXPLAIN */ \(lock)"),
            ]
            // Only MySQL calls the function for these.
            let calledByMySQL = [
                "EXPLAIN UPDATE \(table) SET hits = 1 WHERE id = GET_LOCK('\(table)', 0)",
                "EXPLAIN UPDATE \(table) JOIN \(table)_p AS u ON u.id = GET_LOCK('\(table)', 0) SET hits = 1",
                "EXPLAIN SELECT 1 HAVING GET_LOCK('\(table)', 0)",
                "EXPLAIN INSERT INTO \(table)_p VALUES (GET_LOCK('\(table)', 0) + 1)",
            ]
            if isMariaDB {
                cases += calledByMySQL.map { .runsElsewhere($0) }
                cases += [
                    .plans("EXPLAIN INSERT INTO \(table) VALUES (NEXTVAL(\(table)_seq), 0)"),
                    .plans("EXPLAIN INSERT INTO \(table)_p VALUES (NEXTVAL(\(table)_seq))"),
                    .plans("EXPLAIN UPDATE \(table) SET hits = NEXTVAL(\(table)_seq) WHERE id = 1"),
                    .runs("EXPLAIN SELECT * FROM (SELECT NEXTVAL(\(table)_seq)) AS d"),
                    .plans("EXPLAIN EXTENDED \(update)"), .plans("EXPLAIN PARTITIONS \(update)"),
                    .runs("ANALYZE \(update)"), .runs("ANALYZE FORMAT=JSON \(update)"),
                    .runs("ANALYZE FORMAT='JSON' \(lock)"), .runs("ANALYZE FORMAT=TRADITIONAL \(lock)"),
                    .runs("ANALYZE \(lock)"),
                    .plans("EXPLAIN VALUES (GET_LOCK('\(table)', 0))"),
                    .runs("/*!80000 EXPLAIN */ \(lock)"),
                ]
            } else {
                cases += calledByMySQL.map { .runs($0) }
                cases += [
                    .plans("EXPLAIN FORMAT=TREE \(update)"),
                    .plans("EXPLAIN FOR SCHEMA \(database) \(update)"),
                    .plans("EXPLAIN FORMAT=JSON INTO @berry_plan \(update)"),
                    .plans("DESC FORMAT=JSON INTO @berry_plan FOR DATABASE \(database) \(update)"),
                    .runs("EXPLAIN ANALYZE \(lock)"), .runs("DESCRIBE ANALYZE \(lock)"),
                    .runs("DESC ANALYZE FORMAT=TREE \(lock)"), .runs("EXPLAIN /*!80018 ANALYZE */ \(lock)"),
                    .runs("EXPLAIN /*!999999 SELECT 1 */ ANALYZE \(lock)"),
                    .runs("EXPLAIN /*!999999 FOR SCHEMA */ ANALYZE \(lock)"),
                    .runs("EXPLAIN /*!999999 FORMAT= */ ANALYZE \(lock)"),
                    .plans("EXPLAIN VALUES ROW(GET_LOCK('\(table)', 0))"),
                ]
            }
            // Not cached, so that every advance shows in the sequence's row.
            let next = isMariaDB ? "(SELECT next_not_cached_value FROM \(table)_seq)" : "0"
            if isMariaDB { try await fixture.rows("CREATE SEQUENCE \(table)_seq NOCACHE") }
            try await fixture.rows("CREATE TABLE \(table)_p (id INT PRIMARY KEY) PARTITION BY HASH (id) PARTITIONS 4")
            var failure: (any Error)?
            do {
                try await fixture.check(cases, state: {
                    try await fixture.rows("SELECT hits, IS_USED_LOCK('\(table)') IS NOT NULL, \(next) FROM \(table)")
                }, reset: {
                    try await fixture.rows("SELECT RELEASE_ALL_LOCKS()")
                })
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)_p")
            if isMariaDB { _ = try? await fixture.rows("DROP SEQUENCE IF EXISTS \(table)_seq") }
            if let failure { throw failure }
        }
    }
}

/// What MySQL and MariaDB do with an executable comment they skip
/// (https://dev.mysql.com/doc/refman/8.4/en/comments.html,
/// https://mariadb.com/kb/en/comment-syntax/): the statement behind it runs,
/// so production has to be asked about it.
@Suite("Skipped comments on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLSkippedCommentServerTests {
    @Test(arguments: TestServer.mysqlFamily)
    func productionIsAskedAboutTheStatementTheServerRuns(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: MySQLDriver.self) { fixture in
            let table = fixture.name
            let update = "UPDATE \(table) SET hits = hits + 1 WHERE id = 1"
            let isMariaDB = try await fixture.rows("SELECT VERSION()").first?.contains("MariaDB") == true
            // The server that reads `SHOW UPDATE …` refuses it.
            func runsOnMariaDB(_ sql: String) -> ExplainCase { isMariaDB ? .runs(sql) : .refused(sql) }
            func runsOnMySQL(_ sql: String) -> ExplainCase { isMariaDB ? .refused(sql) : .runs(sql) }

            let cases: [ExplainCase] = [
                .runs("/*!999999 SHOW */ \(update)"),
                .runs("/*!999999 SELECT hits FROM */ \(update)"),
                .runs("/*!999999 WITH c AS (SELECT 1) SELECT * FROM */ \(update)"),
                .runs("/*!999999 (SELECT 1) UNION */ \(update)"),
                .runs("/*!999999 SHOW */ DROP TABLE \(table)_copy"),
                .runs("/*!999999 SELECT ' */ \(update) -- ' */"),
                .runs("/*!999999 SHOW /* a */ TABLES */ \(update)"),
                // The `/*` in the string nests for the server.
                .runs("/*!999999 SHOW '/*' */ SELECT ' */ \(update) -- '"),
                .runs("/*!999999 SELECT 1 FROM */ /*!50100 \(update) */"),
                .runs("\(update) /*!999999 AND hits = -1 */"),
                runsOnMariaDB("/*!80000 SHOW */ \(update)"),
                runsOnMariaDB("/*!80000 SHOW */ DROP TABLE \(table)_copy"),
                runsOnMySQL("/*M!100100 SHOW */ \(update)"),
                .refused("UPD/*!999999 a */ATE \(table) SET hits = 5"),
                .plans("SELECT /*!999999 id, */ hits FROM \(table)"),
                .plans("SELECT /*!80000 id, */ hits FROM \(table) /*M!100100 WHERE id = 1 */"),
                .plans("/*!40101 SHOW */ TABLES"),
                .plans("SHOW /*!999999 a */ TABLES"),
            ]
            var failure: (any Error)?
            do {
                try await fixture.check(cases, state: {
                    try await fixture.rows("""
                        SELECT hits, (SELECT COUNT(*) FROM information_schema.TABLES \
                        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '\(table)_copy') FROM \(table)
                        """)
                }, reset: {
                    try await fixture.rows("CREATE TABLE IF NOT EXISTS \(table)_copy (id INT)")
                })
            } catch {
                failure = error
            }
            _ = try? await fixture.rows("DROP TABLE IF EXISTS \(table)_copy")
            if let failure { throw failure }
        }
    }
}

/// Which forms of a call PostgreSQL takes
/// (https://www.postgresql.org/docs/current/sql-expressions.html#SQL-EXPRESSIONS-FUNCTION-CALLS).
@Suite("Function calls on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresFunctionCallServerTests {
    @Test(arguments: TestServer.postgresFamily)
    func aFunctionBehindAValueIsCalledAndOneBehindATableIsNot(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: PostgresDriver.self) { fixture in
            for sql in [
                "SELECT ('Abc'::text).upper", "SELECT ('Abc'::text).\"upper\"", "SELECT ('Abc'::text) . /* c */ upper",
                "SELECT (ARRAY['Abc'::text])[1].upper", "SELECT ('abc'::text).reverse.reverse.upper",
            ] {
                #expect(try await fixture.rows(sql) == ["ABC"], "\(sql)")
            }
            let table = fixture.name
            for sql in [
                "SELECT \(table).pg_sleep FROM \(table)", "SELECT (\(table)).pg_sleep FROM \(table)",
                "SELECT \(table).id.pg_sleep FROM \(table)",
            ] {
                await #expect(throws: (any Error).self, "\(sql)") { try await fixture.rows(sql) }
            }

            // The row of a function in FROM that returns one value is that
            // value. No server process has the number 0.
            for sql in ["SELECT s.upper FROM lower('Abc') AS s", "SELECT s.\"upper\" FROM lower('Abc') AS s",
                        "SELECT lower.upper FROM lower('Abc')"] {
                #expect(try await fixture.rows(sql) == ["ABC"], "\(sql)")
            }
            for sql in ["SELECT s.pg_sleep FROM abs(0) AS s", "SELECT s.pg_terminate_backend FROM abs(0) AS s"] {
                #expect(try await fixture.rows(sql).count == 1, "\(sql)")
            }

            let lock = Int.random(in: 1_000_000...2_000_000_000)
            try await fixture.check([
                .runs("SELECT s.pg_advisory_lock FROM abs(\(lock)) AS s"), .runs("SELECT abs.pg_advisory_lock FROM abs(\(lock))"),
                .runs("SELECT s.\"pg_advisory_lock\" FROM abs(\(lock)) AS s"), .plans("SELECT s.upper FROM lower('a') AS s"),
                .runs("SELECT (\(lock)).pg_advisory_lock"), .runs("SELECT (\(lock)).\"pg_advisory_lock\""),
                .runs("SELECT (ARRAY[\(lock)])[1].pg_advisory_lock"),
                .plans("SELECT ('a'::text).upper"), .plans("SELECT \(table).hits FROM \(table)"),
            ], state: {
                try await fixture.rows("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()")
            }, reset: {
                try await fixture.rows("SELECT pg_advisory_unlock_all()")
            })
        }
    }
}

/// Which statements of MySQL and MariaDB call a function or run another
/// statement although they begin like a harmless one
/// (https://mariadb.com/kb/en/extended-show/, https://mariadb.com/kb/en/set-statement/).
@Suite("Function calls on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLFunctionCallServerTests {
    @Test(arguments: TestServer.mysqlFamily)
    func productionIsAskedWhenAShowOrASettingActs(server: TestServer) async throws {
        try await ExplainFixture.with(server, driver: MySQLDriver.self) { fixture in
            let table = fixture.name
            let isMariaDB = try await fixture.rows("SELECT VERSION()").first?.contains("MariaDB") == true
            var cases: [ExplainCase] = [
                .runs("SHOW VARIABLES WHERE GET_LOCK('\(table)', 0)"), .runs("SHOW TABLES WHERE GET_LOCK('\(table)', 0)"),
                .plans("SHOW VARIABLES WHERE Variable_name = 'port'"), .plans("SHOW TABLES LIKE '\(table)'"),
                .plans("SHOW CREATE TABLE \(table)"),
            ]
            if isMariaDB {
                cases += [
                    .runs("SET STATEMENT max_statement_time = 5 FOR UPDATE \(table) SET hits = hits + 1"),
                    .runs("SET STATEMENT max_statement_time = 5 FOR SELECT GET_LOCK('\(table)', 0)"),
                    .plans("SET STATEMENT max_statement_time = 5 FOR SELECT hits FROM \(table)"),
                ]
            }
            try await fixture.check(cases, state: {
                try await fixture.rows("SELECT hits, IS_USED_LOCK('\(table)') IS NOT NULL FROM \(table)")
            }, reset: {
                try await fixture.rows("SELECT RELEASE_ALL_LOCKS()")
            })
        }
    }
}
