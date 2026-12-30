import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("MySQL settings for one statement")
struct MySQLStatementSettingsTests {
    @Test func theFormFollowsTheServerAndItsVersion() {
        #expect(MySQLVersion("8.4.11").perStatementForm == .optimizerHints)
        #expect(MySQLVersion("8.0.3").perStatementForm == .optimizerHints)
        #expect(MySQLVersion("8.0.36-0ubuntu0.22.04.1").perStatementForm == .optimizerHints)
        #expect(MySQLVersion("8.0.2-dmr").perStatementForm == .none)
        #expect(MySQLVersion("5.7.44-log").perStatementForm == .none)
        #expect(MySQLVersion("11.8.9-MariaDB-ubu2404").perStatementForm == .setStatement)
        #expect(MySQLVersion("11.8.9-mariadb").perStatementForm == .setStatement)
        #expect(MySQLVersion("10.1.2-MariaDB").perStatementForm == .setStatement)
        #expect(MySQLVersion("10.1.1-MariaDB").perStatementForm == .none)
        #expect(MySQLVersion("unknown").perStatementForm == .none)
        #expect(MySQLVersion(nil).perStatementForm == .none)
    }

    @Test(arguments: [
        ("8.0.46", "8.0"), ("8.4.11-log", "8.4"), ("8.0.mysql_aurora.3.05.2", "8.0"), ("11.8.2-MariaDB-ubu2404", "11.8"),
        ("5.5.5-10.11.6-MariaDB-1:10.11.6+maria~ubu2204", "10.11"), ("5.5.5-log", "5.5"),
        ("8.0.11-TiDB-v7.5.1", nil), ("8.0.30-Vitess", nil), ("unknown", nil), (nil, nil),
    ] as [(String?, String?)])
    func aReleaseIsTheFirstTwoNumbers(version: String?, release: String?) {
        #expect(MySQLVersion.release(version) == release)
    }

    @Test(arguments: [
        ("8.4.11-log", "8.4.11"), ("8.0.mysql_aurora.3.05.2", "8.0"), ("5.5.5-10.11.6-MariaDB-log", "10.11.6"), ("8.0.11-TiDB-v7.5.1", nil), (nil, nil),
    ] as [(String?, String?)])
    func aNumberIsThatOfTheServerItself(version: String?, number: String?) {
        #expect(MySQLVersion.number(version) == number)
    }

    @Test func aRequestForAPlanIsKnownByItsFirstWord() {
        for sql in [
            "EXPLAIN SELECT ?", " explain analyze select ?", "-- plan\nEXPLAIN SELECT ?", "/* a */ # b\n DESC SELECT ?",
            "SET STATEMENT max_statement_time=5 FOR EXPLAIN SELECT ?", "/*!80000 EXPLAIN */ SELECT ?",
        ] {
            #expect(MySQLDriverConnection.isPlanRequest(sql), "\(sql)")
        }
        for sql in ["SELECT ? AS `EXPLAIN`", "-- EXPLAIN\nSELECT ?", "SET @a = ?", "SET STATEMENT max_statement_time=5 FOR SELECT ?", "-- EXPLAIN"] {
            #expect(!MySQLDriverConnection.isPlanRequest(sql), "\(sql)")
        }
    }

    @Test func mysqlGetsEveryHintInOneCommentAfterSelect() {
        #expect(MySQLDriverConnection.statement(
            "SELECT a FROM t", form: .optimizerHints, timeout: .seconds(15), groupConcatMaxLength: nil
        ) == "SELECT /*+ MAX_EXECUTION_TIME(15000) */ a FROM t")
        #expect(MySQLDriverConnection.statement(
            "\n  select a FROM t", form: .optimizerHints, timeout: .milliseconds(250), groupConcatMaxLength: 1_048_576
        ) == "SELECT /*+ MAX_EXECUTION_TIME(250) SET_VAR(group_concat_max_len = 1048576) */ a FROM t")
        // The hints of the statement stay in force.
        #expect(MySQLDriverConnection.statement(
            "select /*+NO_INDEX(t) */ a FROM t", form: .optimizerHints, timeout: .seconds(15), groupConcatMaxLength: nil
        ) == "SELECT /*+ MAX_EXECUTION_TIME(15000) NO_INDEX(t) */ a FROM t")
        #expect(MySQLDriverConnection.statement(
            "EXPLAIN FORMAT=JSON select a FROM t", form: .optimizerHints, timeout: .seconds(60), groupConcatMaxLength: nil
        ) == "EXPLAIN FORMAT=JSON SELECT /*+ MAX_EXECUTION_TIME(60000) */ a FROM t")
        #expect(MySQLDriverConnection.statement(
            "EXPLAIN ANALYZE SELECT 1", form: .optimizerHints, timeout: .seconds(60), groupConcatMaxLength: nil
        ) == "EXPLAIN ANALYZE SELECT /*+ MAX_EXECUTION_TIME(60000) */ 1")
        #expect(MySQLDriverConnection.statement(
            "EXPLAIN FORMAT=JSON DELETE FROM t", form: .optimizerHints, timeout: .seconds(60), groupConcatMaxLength: nil
        ) == "EXPLAIN FORMAT=JSON DELETE FROM t")
        // A hint applies to SELECT alone.
        #expect(MySQLDriverConnection.statement(
            "SHOW DATABASES", form: .optimizerHints, timeout: .seconds(15), groupConcatMaxLength: nil
        ) == "SHOW DATABASES")
        #expect(MySQLDriverConnection.statement(
            "SELECTED", form: .optimizerHints, timeout: .seconds(15), groupConcatMaxLength: nil
        ) == "SELECTED")
    }

    /// The server takes the first limit of a comment and ignores the others.
    @Test(arguments: [
        ("MAX_EXECUTION_TIME(1000)", "MAX_EXECUTION_TIME(1000)"),
        ("NO_INDEX(t) max_execution_time ( 1000 ) ", "NO_INDEX(t) max_execution_time ( 1000 ) "),
        (" MAX_EXECUTION_TIME(90000) ", " MAX_EXECUTION_TIME(15000)  MAX_EXECUTION_TIME(90000) "),
        // Zero is no limit.
        (" MAX_EXECUTION_TIME(0) ", " MAX_EXECUTION_TIME(15000)  MAX_EXECUTION_TIME(0) "),
    ])
    func theShorterOfTwoLimitsIsInForce(own: String, sent: String) {
        #expect(MySQLDriverConnection.statement(
            "SELECT /*+\(own)*/ a FROM t /* MAX_EXECUTION_TIME(1) */", form: .optimizerHints, timeout: .seconds(15),
            groupConcatMaxLength: nil
        ) == "SELECT /*+\(sent)*/ a FROM t /* MAX_EXECUTION_TIME(1) */")
    }

    @Test func mariaDBGetsOneSetStatementBeforeAReadOrAPlan() {
        #expect(MySQLDriverConnection.statement(
            "SELECT a FROM t", form: .setStatement, timeout: .seconds(15), groupConcatMaxLength: 1_048_576
        ) == "SET STATEMENT max_statement_time=15, group_concat_max_len=1048576 FOR SELECT a FROM t")
        #expect(MySQLDriverConnection.statement(
            "SHOW DATABASES", form: .setStatement, timeout: .milliseconds(250), groupConcatMaxLength: nil
        ) == "SET STATEMENT max_statement_time=0.25 FOR SHOW DATABASES")
        #expect(MySQLDriverConnection.statement(
            "EXPLAIN FORMAT=JSON SELECT 1", form: .setStatement, timeout: .seconds(60), groupConcatMaxLength: nil
        ) == "SET STATEMENT max_statement_time=60 FOR EXPLAIN FORMAT=JSON SELECT 1")
        #expect(MySQLDriverConnection.statement(
            "SET SESSION sql_mode = ''", form: .setStatement, timeout: .seconds(15), groupConcatMaxLength: nil
        ) == "SET SESSION sql_mode = ''")
    }

    /// In no mode, so that none hides a part of the definition.
    @Test func aDefinitionIsReadInNoModeWhereTheServerCanSetOne() {
        func sent(_ form: MySQLDriverConnection.PerStatementForm, _ timeout: Duration?) -> String {
            MySQLDriverConnection.statement(
                "SHOW CREATE TABLE `a`", form: form, timeout: timeout, groupConcatMaxLength: nil, withoutMode: true
            )
        }
        #expect(sent(.setStatement, nil) == "SET STATEMENT sql_mode=0 FOR SHOW CREATE TABLE `a`")
        #expect(sent(.setStatement, .seconds(15)) == "SET STATEMENT max_statement_time=15, sql_mode=0 FOR SHOW CREATE TABLE `a`")
        #expect(sent(.optimizerHints, .seconds(15)) == "SHOW CREATE TABLE `a`")
        #expect(sent(.none, .seconds(15)) == "SHOW CREATE TABLE `a`")
    }

    @Test func anOlderServerGetsTheStatementAsItIs() {
        #expect(MySQLDriverConnection.statement(
            "SELECT 1", form: .none, timeout: .seconds(15), groupConcatMaxLength: 1_048_576
        ) == "SELECT 1")
    }

    /// The server ends the statement itself. There the caller limits the
    /// session instead, so that limit is the app's all the same.
    @Test func aStopOnAnOlderServerIsTheAppsOnlyWhereTheAppLimits() async throws {
        let stub = try await MySQLStatementStubServer(version: "5.7.44")
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "older", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        let sql = MySQLStatementStubServer.longRow(payload: 100, interrupted: true)
        @Sendable func stop(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> DriverError? {
            try await within {
                do { for try await _ in stream {} } catch { return error as? DriverError }
                return nil
            }
        }
        let bySomebody = try await stop(connection.execute(sql))
        let readOnly = try await stop(connection.executeReadOnly(sql, timeout: .seconds(60)))
        let isBounded = await connection.boundEachStatement(by: .seconds(15))
        let byTheLimit = try await stop(connection.execute(sql))
        await connection.close()
        try await stub.stop()

        #expect(bySomebody?.isStopByServer == true)
        #expect(readOnly?.isStopByServer == true)
        #expect(!isBounded)
        guard case .cancelled? = byTheLimit else {
            Issue.record("\(String(describing: byTheLimit))")
            return
        }
    }
}

/// Runs against a real server from `BERRYDB_TEST_MYSQL`, MySQL or MariaDB;
/// skipped when the variable is unset.
@Suite("MySQL statements bounded one by one", .serialized, .enabled(if: TestServer.mysql != nil))
struct MySQLBoundedStatementTests {
    private func openConnection() async throws -> MySQLDriverConnection {
        let server = TestServer.mysql!
        return try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "bounded", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
    }

    private func value(_ sql: String, on connection: MySQLDriverConnection) async throws -> String? {
        switch try await connection.queryAll(sql).first?.first {
        case .text(let text)?: text
        case .int(let number)?: String(number)
        case .double(let number)?: String(number)
        default: nil
        }
    }

    private func isMariaDB(_ connection: MySQLDriverConnection) async throws -> Bool {
        try await value("SELECT VERSION()", on: connection)?.contains("MariaDB") == true
    }

    /// An interrupted `SLEEP` returns 1 on MySQL 8.4 and fails with error 1969
    /// on MariaDB 11.8 (both observed), so the test times the statement.
    @Test func aBoundedStatementLongerThanItsBoundIsInterrupted() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        #expect(await connection.boundEachStatement(by: .milliseconds(200)))

        var started = ContinuousClock.now
        _ = try? await connection.queryAll("SELECT SLEEP(3)")
        #expect(ContinuousClock.now - started < .seconds(2))
        started = ContinuousClock.now
        do { for try await _ in connection.execute("SELECT SLEEP(3)") {} } catch {}
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(try await value("SELECT 1", on: connection) == "1")
    }

    /// A hint of the statement and the limit in one comment. MariaDB reads
    /// the comment as one.
    @Test func theHintsOfABoundedStatementAreInForce() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        guard try await !isMariaDB(connection) else { return }
        #expect(await connection.boundEachStatement(by: .seconds(15)))
        #expect(try await value("SELECT @@sort_buffer_size", on: connection) != "65536")
        #expect(try await value("SELECT /*+SET_VAR(sort_buffer_size = 65536)*/ @@sort_buffer_size", on: connection) == "65536")

        // 1 when it was interrupted.
        let own = "SELECT /*+ MAX_EXECUTION_TIME(200) */ SLEEP(10)"
        let started = ContinuousClock.now
        #expect(try await value(own, on: connection) == "1")
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await connection.boundEachStatement(by: .milliseconds(200)))
        #expect(try await value(own.replacingOccurrences(of: "200", with: "60000"), on: connection) == "1")
    }

    /// The bound is the statement's own; the server session's setting stays
    /// unset, so nothing follows the session if a pooler hands it on.
    /// MariaDB's SET STATEMENT sets the variable while its statement runs, so
    /// the probe starts with WITH, which the bound leaves as it is.
    @Test func boundingLeavesTheSessionSettingUnset() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        #expect(await connection.boundEachStatement(by: .seconds(15)))
        let variable = try await isMariaDB(connection) ? "max_statement_time" : "max_execution_time"

        let session = try await value("WITH probe AS (SELECT 1) SELECT @@SESSION.\(variable) FROM probe", on: connection)

        #expect(session.flatMap(Double.init) == 0)
    }

    /// The fingerprint query raises `group_concat_max_len` for itself alone,
    /// so the user's session keeps its own limit.
    @Test func listingObjectsLeavesTheSessionGroupConcatLimitAlone() async throws {
        let connection = try await openConnection()
        defer { Task { await connection.close() } }
        let before = try await value("SELECT @@SESSION.group_concat_max_len", on: connection)

        _ = try await connection.introspector.objectSummaries(scope: .allUserSchemas)

        #expect(try await value("SELECT @@SESSION.group_concat_max_len", on: connection) == before)
    }
}
