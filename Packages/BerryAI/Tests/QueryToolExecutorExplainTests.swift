import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryAI
@testable import BerryCore

/// Approves every card, records it, and can act while the card is showing,
/// as a user who works in the editor meanwhile does.
@MainActor
private final class ExplainGate: AIApprovalGate {
    private(set) var asked: [(sql: String, danger: DangerLevel, planOnly: Bool)] = []
    private let whileShowing: @MainActor () async -> Void

    init(whileShowing: @escaping @MainActor () async -> Void = {}) { self.whileShowing = whileShowing }

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
        await answer(sql, danger, planOnly: false)
    }

    func approvePlanOnly(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> Bool {
        await answer(sql, danger, planOnly: true)
    }

    private func answer(_ sql: String, _ danger: DangerLevel, planOnly: Bool) async -> Bool {
        asked.append((sql, danger, planOnly))
        await whileShowing()
        return true
    }
}

/// What `explain_query` sends to the server. The connection records it, so
/// a statement that EXPLAIN would run is seen without a server.
@MainActor
@Suite("QueryToolExecutor explain")
struct QueryToolExecutorExplainTests {
    private static let postgresAnalyze = "EXPLAIN (ANALYZE, BUFFERS)"

    private func session(
        _ driver: DriverID = .postgres, isProduction: Bool = false, on connection: RecordedConnection
    ) -> Session {
        let dialect: any SQLDialect = switch driver {
        case .mysql: MySQLDialect()
        case .sqlite: SQLiteDialect()
        default: PostgresDialect()
        }
        return Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// Answers every EXPLAIN with a small plan. With no transaction open,
    /// `TransactionScope`'s question to the server is answered so.
    private func connection(
        _ transactions: TransactionDialect = .postgres, inTransaction: Bool = false
    ) -> RecordedConnection {
        let plan = RecordedConnection.Reply.rows(
            "EXPLAIN", columns: ["QUERY PLAN"], rows: [[.text("Sort")], [.text("  ->  Seq Scan on t")]]
        )
        return RecordedConnection(
            matching: .contains, replies: (inTransaction ? [] : [.noTransactionIsOpen(transactions)]) + [plan]
        )
    }

    /// A read-only connection of the session, with the answers of
    /// `connection()` and what became of its lease.
    @MainActor
    private final class ReadOnlyTwin {
        let connection: RecordedConnection
        private(set) var handedBack: [Bool] = []

        init(failingWith error: DriverError? = nil) {
            let plan = RecordedConnection.Reply.rows(
                "EXPLAIN", columns: ["QUERY PLAN"], rows: [[.text("Sort")], [.text("  ->  Seq Scan on t")]]
            )
            let reply = error.map { RecordedConnection.Reply.fails("EXPLAIN", with: $0) } ?? plan
            connection = RecordedConnection(matching: .contains, replies: [reply])
        }

        /// Refuses while the session holds state another connection cannot
        /// see, as `ReadOnlyRouter` does.
        func route(_ session: Session) -> ReadOnlyRoute {
            if SessionStateTracker.shared.state(for: session.id).isHiddenFromOtherConnections {
                return .unavailable(.sessionState)
            }
            return .readOnly(ReadOnlyLease(connection: connection) { failed in await self.handBack(failed) })
        }

        private func handBack(_ failed: Bool) { handedBack.append(failed) }
    }

    private func explain(
        _ statement: String, analyze: Bool, on session: Session, gate: ExplainGate = ExplainGate(),
        readOnly: ReadOnlyTwin? = nil
    ) async -> ToolOutcome {
        var route: (@MainActor (Session) async -> ReadOnlyRoute)?
        if let readOnly { route = { readOnly.route($0) } }
        let executor = QueryToolExecutor(
            session: session, gate: gate, onPropose: { _, _ in }, activeTabStatements: { _ in [statement] },
            readOnlyRoute: route
        )
        return await executor.execute(
            AIToolCall(id: "c", name: "explain_query", args: analyze ? ["analyze": "true"] : [:])
        )
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    private func refusal(_ outcome: ToolOutcome) throws -> String? {
        let json = try #require(outcome.resultJSON)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["plan"] != nil)
        return object["analyze_refused"] as? String
    }

    private func explains(_ connection: RecordedConnection) -> [String] {
        connection.statements.filter { $0.contains("EXPLAIN") }
    }

    // MARK: Waiting for the connection

    /// The statement was never sent, and "try reconnecting" would have the
    /// user end the import it waited for.
    @Test func aTimeoutBehindAnImportNamesTheImport() async throws {
        let held = HeldStatement("INSERT")
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let running = Task {
            _ = try await TransactionScope.run(
                on: session, options: TransactionScope.Options(recordHistory: false, work: .csvImport)
            ) { runner in
                try await runner.run("INSERT INTO t VALUES (1)")
                return (true, .commit)
            }
        }
        try await until { connection.statements.contains("INSERT INTO t VALUES (1)") }

        let executor = QueryToolExecutor(
            session: session, gate: ExplainGate(), onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT 1"] }, queryTimeoutSeconds: 0.1
        )
        let outcomes = [
            await executor.execute(AIToolCall(id: "a", name: "explain_query", args: [:])),
            await executor.execute(AIToolCall(id: "b", name: "run_sql", args: ["sql": "SELECT 2"])),
        ]
        held.release()
        try await running.value

        for outcome in outcomes {
            #expect(outcome.status == "error")
            #expect(outcome.resultJSON?.contains("a CSV import") == true, "\(outcome.resultJSON ?? "")")
            #expect(outcome.resultJSON?.contains("reconnecting") == false)
        }
        #expect(!connection.statements.contains { $0.contains("SELECT 1") || $0.contains("SELECT 2") })
    }

    // MARK: Writes

    @Test(arguments: [DriverID.postgres, .mysql], [
        "UPDATE t SET a = 1 WHERE id = 1",
        "INSERT INTO t (id) VALUES (1)",
        "DELETE FROM t WHERE id = 1",
        "WITH gone AS (DELETE FROM t WHERE id = 1 RETURNING id) SELECT * FROM gone",
        "SELECT nextval('s')",
    ])
    func explainAnalyzeOfWriteReturnsEstimatedPlanWithoutRunning(driver: DriverID, sql: String) async throws {
        let connection = connection(driver == .mysql ? .mysql : .postgres)
        let session = session(driver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: true, on: session)

        #expect(outcome.status == "ok")
        #expect(try refusal(outcome) == "writes are not executed for a plan; estimated plan returned")
        #expect(explains(connection) == ["EXPLAIN \(sql)"])
    }

    /// A read the strict proof does not cover is not called a write.
    @Test(arguments: ["SELECT * FROM t WHERE id = 1 FOR UPDATE", #"SELECT "archive_orders"(1)"#])
    func anUnprovenReadIsNotAnalyzed(sql: String) async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: true, on: session)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("proven to be a read"))
        #expect(explains(connection) == ["EXPLAIN \(sql)"])
    }

    /// The statement runs, so the server has to keep it from writing: a
    /// function the read calls can.
    @Test func aProvenReadIsAnalyzedOnTheReadOnlyConnectionOnly() async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let readOnly = ReadOnlyTwin()

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, readOnly: readOnly)

        #expect(try refusal(outcome) == nil)
        #expect(readOnly.connection.statements == ["\(Self.postgresAnalyze) SELECT * FROM t"])
        #expect(readOnly.connection.log.calls.map(\.entryPoint) == [.executeReadOnly])
        #expect(connection.statements.isEmpty)
        try await until { await readOnly.handedBack == [false] }
    }

    @Test func aMeasuredPlanThatFailsHandsTheConnectionBack() async throws {
        let session = session(on: connection())
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let readOnly = ReadOnlyTwin(failingWith: .queryFailed(message: "permission denied", code: nil))

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, readOnly: readOnly)

        #expect(outcome.status == "error")
        try await until { await readOnly.handedBack == [true] }
    }

    /// The lease was there, and the server then kept no read-only mode, as
    /// behind some connection poolers, or the idle connection was gone.
    @Test(arguments: [DriverError.readOnlyUnavailable("no read-only mode"), .connectionLost("closed")])
    func aReadOnlyConnectionThatFailsLeavesTheEstimatedPlan(error: DriverError) async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let readOnly = ReadOnlyTwin(failingWith: error)

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, readOnly: readOnly)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("none is available"))
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
        try await until { await readOnly.handedBack == [true] }
    }

    @Test func withoutAReadOnlyConnectionTheReadIsNotAnalyzed() async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("none is available"))
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
    }

    /// The read-only connection does not see a temporary table or a setting,
    /// so the plan there could be another one.
    @Test func sessionSettingsLeaveTheEstimatedPlan() async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("SET search_path TO shop", on: session)
        let readOnly = ReadOnlyTwin()
        let gate = ExplainGate()

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, gate: gate, readOnly: readOnly)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("temporary tables and settings"))
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
        #expect(readOnly.connection.statements.isEmpty)
    }

    // MARK: SQL Server

    private func sqlServerSession(on connection: SwitchedPlanConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlserver, name: "recorded"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// The server is sent the write itself, between the switches, and the
    /// card says that nothing runs.
    @Test(arguments: [false, true])
    func sqlServerShowsThePlanOfAWriteWithoutRunningIt(analyze: Bool) async throws {
        let connection = SwitchedPlanConnection()
        let session = sqlServerSession(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate()

        let outcome = await explain("UPDATE t SET a = 1 WHERE id = 1", analyze: analyze, on: session, gate: gate)

        #expect(outcome.status == "ok")
        #expect(outcome.resultJSON?.contains("ShowPlanXML") == true)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(connection.batches == [
            "SET SHOWPLAN_XML ON", "UPDATE t SET a = 1 WHERE id = 1", "SET SHOWPLAN_XML OFF",
        ])
        #expect(session.gate.isFree)
    }

    @Test(arguments: ["SET SHOWPLAN_XML OFF", "SELECT 1 DELETE FROM t", "SELECT * FROM OPENQUERY(far, 'x')"])
    func sqlServerIsNotSentATextThatIsNotOnePlannedStatement(sql: String) async throws {
        let connection = SwitchedPlanConnection()
        let session = sqlServerSession(on: connection)
        let gate = ExplainGate()

        let outcome = await explain(sql, analyze: false, on: session, gate: gate)

        #expect(outcome.status == "error")
        #expect(connection.batches.isEmpty)
        #expect(gate.asked.isEmpty)
    }

    /// The assistant asks while the user's import has the connection. It
    /// gives up, and the import goes on.
    @Test func aPlanBehindAnImportOnSQLServerGivesUpItsWait() async throws {
        let held = HeldStatement("INSERT")
        let connection = SwitchedPlanConnection(hold: held.hold)
        let session = sqlServerSession(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let running = Task {
            _ = try await TransactionScope.run(
                on: session, options: TransactionScope.Options(recordHistory: false, work: .csvImport)
            ) { runner in
                try await runner.run("INSERT INTO t VALUES (1)")
                return (true, .commit)
            }
        }
        try await until { session.gate.running == .csvImport }

        let executor = QueryToolExecutor(
            session: session, gate: ExplainGate(), onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT 1"] }, queryTimeoutSeconds: 0.1
        )
        let outcome = await executor.execute(AIToolCall(id: "a", name: "explain_query", args: [:]))
        held.release()
        try await within { try await running.value }

        #expect(outcome.resultJSON?.contains("a CSV import") == true, "\(outcome.resultJSON ?? "")")
        #expect(!connection.batches.contains { $0.contains("SHOWPLAN") })
        #expect(session.gate.isFree)
    }

    // MARK: The card

    /// The card says that nothing runs exactly when nothing does. It carries
    /// the level of the statement itself, which names what is explained.
    @Test func theCardSaysWhetherTheStatementRuns() async throws {
        let write = "UPDATE t SET a = 1 WHERE id = 1"
        let cases: [(sql: String, analyze: Bool, planOnly: Bool, danger: DangerLevel)] = [
            ("SELECT * FROM t", false, true, .safe),
            ("SELECT * FROM t", true, false, .safe),
            (write, false, true, .confirm(.writeOnProduction)),
            (write, true, true, .confirm(.writeOnProduction)),
        ]
        for expected in cases {
            let session = session(isProduction: true, on: connection())
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let gate = ExplainGate()

            let outcome = await explain(
                expected.sql, analyze: expected.analyze, on: session, gate: gate, readOnly: ReadOnlyTwin()
            )

            #expect(outcome.status == "ok")
            #expect(gate.asked.map(\.sql) == [expected.sql])
            #expect(gate.asked.map(\.planOnly) == [expected.planOnly])
            #expect(gate.asked.map(\.danger) == [expected.danger])
        }
    }

    /// SQLite has one plan request, which never runs the statement.
    @Test func sqliteNeverRunsWhatItExplains() async throws {
        let connection = connection(.sqlite)
        let session = session(.sqlite, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate()

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, gate: gate)

        #expect(try refusal(outcome) == nil)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(explains(connection) == ["EXPLAIN QUERY PLAN SELECT * FROM t"])
    }

    // MARK: Text that would turn a plain EXPLAIN into one that runs

    /// Each of these follows `EXPLAIN` as an option list, so the server would
    /// run the write although no ANALYZE was asked for, or is a second
    /// statement. PostgreSQL computes the parameters of an EXECUTE to plan
    /// it, so a function called there runs, and MySQL can call one in a derived
    /// table to plan the query around it. SQLite applies some pragmas while
    /// it compiles them, even under EXPLAIN QUERY PLAN.
    @Test(arguments: [
        (DriverID.postgres, "ANALYZE UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, "(ANALYZE) UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, "(VERBOSE, ANALYZE true) INSERT INTO t (id) VALUES (1)"),
        (.postgres, #"("analyze") UPDATE t SET a = 1 WHERE id = 1"#),
        (.postgres, "/* note */ VERBOSE UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, "EXPLAIN ANALYZE UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, "SELECT 1; UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, "EXECUTE saved(nextval('s'))"),
        (.postgres, #"EXECUTE saved(1, "archive_orders"(2))"#),
        (.postgres, "EXECUTE saved('1'::wrapped)"),
        (.postgres, "EXECUTE saved(1 + 1)"),
        (.postgres, "CREATE TABLE copy AS EXECUTE saved(nextval('s'))"),
        (.mysql, "/*!80018 ANALYZE */ UPDATE t, u SET t.a = 1 WHERE t.id = u.id"),
        (.mysql, "FORMAT=TREE UPDATE t SET a = 1 WHERE id = 1"),
        (.mysql, "SELECT * FROM (SELECT GET_LOCK('a', 1)) AS d"),
        (.sqlite, "PRAGMA foreign_keys = ON"),
        (.sqlite, "SELECT 1; UPDATE t SET a = 1 WHERE id = 1"),
    ], [false, true])
    func textThatIsNotOnePlannableStatementIsNotSent(text: (DriverID, String), analyze: Bool) async throws {
        let connection = connection()
        let session = session(text.0, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate()

        let outcome = await explain(text.1, analyze: analyze, on: session, gate: gate)

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("can be explained") == true)
        #expect(connection.statements.isEmpty)
        #expect(gate.asked.isEmpty)
    }

    /// Whether the backslash escapes the quote is a setting of the server, so
    /// where the statement ends is not known. The model is told why a SELECT
    /// is refused.
    @Test func aBackslashBeforeAQuoteIsRefusedByName() async throws {
        let connection = connection(.mysql)
        let session = session(.mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(#"SELECT * FROM t WHERE a = 'it\'s'"#, analyze: false, on: session)

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("backslash before a quote") == true)
        #expect(connection.statements.isEmpty)
    }

    @Test(arguments: [
        "SELECT 1;", "-- note\nSELECT 1", "(SELECT 1) UNION (SELECT 2)", "WITH a AS (SELECT 1) SELECT * FROM a",
        "VALUES (1)", "TABLE t", "UPDATE t SET a = 1 WHERE id = 1",
        "INSERT INTO t (id) SELECT id FROM u ON CONFLICT (id) DO UPDATE SET a = 1",
        "MERGE INTO t USING u ON t.id = u.id WHEN MATCHED THEN UPDATE SET a = 1 WHEN NOT MATCHED THEN INSERT (id) VALUES (u.id)",
        "CREATE TABLE copy AS SELECT * FROM t", "REFRESH MATERIALIZED VIEW v",
        "EXECUTE saved", "EXECUTE saved(1)", #"EXECUTE "Saved" (-1.5, 'a', NULL, true);"#,
        "DECLARE c CURSOR FOR SELECT * FROM t",
    ])
    func everyStatementPostgresPlansIsStillExplained(sql: String) async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: false, on: session)

        #expect(try refusal(outcome) == nil)
        #expect(explains(connection) == ["EXPLAIN \(sql)"])
    }

    @Test(arguments: [
        (DriverID.mysql, "INSERT INTO t (id, a) VALUES (1, 1) ON DUPLICATE KEY UPDATE a = 1"),
        (.mysql, "INSERT INTO t (id) SELECT id FROM u"),
        (.mysql, "REPLACE INTO t (id) VALUES (1)"),
        (.mysql, "DELETE a FROM t a JOIN u b ON a.id = b.id WHERE b.id = 1"),
        (.mysql, "UPDATE t a JOIN u b ON a.id = b.id SET a.a = 1 WHERE b.id = 1"),
        (.sqlite, "INSERT OR REPLACE INTO t (id) VALUES (1)"),
        (.sqlite, "UPDATE OR REPLACE t SET a = 1 WHERE id = 1"),
        (.sqlite, "REPLACE INTO t (id) VALUES (1)"),
        (.sqlite, "INSERT INTO t (id) VALUES (1) ON CONFLICT (id) DO UPDATE SET a = 1 RETURNING id"),
    ])
    func theWriteFormsOfOtherEnginesAreStillExplained(text: (DriverID, String)) async throws {
        let connection = connection(text.0 == .mysql ? .mysql : .sqlite)
        let session = session(text.0, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(text.1, analyze: false, on: session)

        #expect(outcome.status == "ok", "\(outcome.resultJSON ?? "")")
        #expect(explains(connection) == ["\(text.0 == .mysql ? "EXPLAIN" : "EXPLAIN QUERY PLAN") \(text.1)"])
    }

    // MARK: The user's transaction

    @Test func anOpenTransactionGetsTheEstimatedPlanBehindASavepoint() async throws {
        let connection = connection(inTransaction: true)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("open transaction"))
        #expect(connection.statements == [
            "BEGIN", "SAVEPOINT berrydb_apply_1", "EXPLAIN SELECT * FROM t", "RELEASE SAVEPOINT berrydb_apply_1",
        ])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// PostgreSQL would leave the whole transaction only able to roll back
    /// (https://www.postgresql.org/docs/current/tutorial-transactions.html).
    @Test func aPlanThatFailsIsUndoneAloneInTheUsersTransaction() async throws {
        let missing = DriverError.queryFailed(message: "relation \"gone\" does not exist", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("FROM gone", with: missing)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)

        let outcome = await explain("SELECT * FROM gone", analyze: false, on: session)

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("does not exist") == true)
        #expect(connection.statements.contains("ROLLBACK TO SAVEPOINT berrydb_apply_1"))
        #expect(!connection.statements.contains("ROLLBACK"))
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func autocommitOffGetsTheEstimatedPlan() async throws {
        let connection = connection(.mysql)
        let session = session(.mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("SET autocommit = 0", on: session)
        try await run("COMMIT", on: session)

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("autocommit off"))
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
    }

    /// The card can stay open for minutes, and the user can open a
    /// transaction meanwhile.
    @Test func aTransactionOpenedWhileTheCardWaitsStopsTheAnalyze() async throws {
        let connection = connection(inTransaction: true)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate { try? await self.run("BEGIN", on: session) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, gate: gate)

        let reason = try #require(try refusal(outcome))
        #expect(gate.asked.map(\.planOnly) == [false])
        #expect(reason.contains("open transaction"))
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
    }

    /// The card promised that the statement does not run, so a transaction
    /// that ends meanwhile does not make it run.
    @Test func aPlanOnlyCardNeverLeadsToARun() async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)
        let gate = ExplainGate { try? await self.run("COMMIT", on: session) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, gate: gate)

        #expect(try refusal(outcome) != nil)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(explains(connection) == ["EXPLAIN SELECT * FROM t"])
    }
}
