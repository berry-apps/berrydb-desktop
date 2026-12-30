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

/// What `explain_query` sends to the server, and on which connection. The
/// connections record it, so a statement that EXPLAIN would run is seen
/// without a server.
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
            config: ConnectionConfig(
                driver: driver, name: UUID().uuidString, filePath: driver == .sqlite ? "/data/shop.sqlite" : nil
            ),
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
        _ statement: String, analyze: Bool, on session: Session, plansOn side: (any DriverConnection)? = nil,
        gate: ExplainGate = ExplainGate(), readOnly: ReadOnlyTwin? = nil
    ) async -> ToolOutcome {
        var route: (@MainActor (Session) async -> ReadOnlyRoute)?
        if let readOnly { route = { readOnly.route($0) } }
        let router = SidePlans.router(for: session, on: side)
        let executor = QueryToolExecutor(
            session: session, gate: gate, onPropose: { _, _ in }, activeTabStatements: { _ in [statement] },
            readOnlyRoute: route, planRouter: { router }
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
    /// user end the import it waited for. A plan is made beside the import.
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
            session: session, gate: ExplainGate(), onPropose: { _, _ in }, queryTimeoutSeconds: 0.1
        )
        let outcome = await executor.execute(AIToolCall(id: "b", name: "run_sql", args: ["sql": "SELECT 2"]))
        let plan = await explain("SELECT 1", analyze: false, on: session, plansOn: self.connection())
        held.release()
        try await running.value

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("a CSV import") == true, "\(outcome.resultJSON ?? "")")
        #expect(outcome.resultJSON?.contains("reconnecting") == false)
        #expect(plan.status == "ok", "\(plan.resultJSON ?? "")")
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
        let side = self.connection()
        let session = session(driver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: true, on: session, plansOn: side)

        #expect(outcome.status == "ok")
        #expect(try refusal(outcome) == "writes are not executed for a plan; estimated plan returned")
        #expect(outcome.planRanStatement == false)
        #expect(explains(side) == ["EXPLAIN \(sql)"])
        #expect(connection.statements.isEmpty)
    }

    /// A read the strict proof does not cover is not called a write.
    @Test(arguments: ["SELECT * FROM t WHERE id = 1 FOR UPDATE", #"SELECT "archive_orders"(1)"#])
    func anUnprovenReadIsNotAnalyzed(sql: String) async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: true, on: session, plansOn: side)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("proven to be a read"))
        #expect(explains(side) == ["EXPLAIN \(sql)"])
    }

    /// The connection that measures does not take over what the session
    /// changed: it would compare text by another collation.
    @Test(arguments: ["SET NAMES utf8mb4 COLLATE utf8mb4_bin", "USE shop"])
    func aSessionThatAnotherConnectionFollowsIsNotAnalyzed(held: String) async throws {
        let main = connection(.mysql), side = connection(.mysql)
        let session = session(.mysql, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run(held, on: session)
        main.announceDatabase("shop")
        let readOnly = ReadOnlyTwin()

        let outcome = await explain("SELECT * FROM t WHERE id = 1", analyze: true, on: session, plansOn: side, readOnly: readOnly)

        #expect(outcome.status == "ok", "\(outcome.resultJSON ?? "")")
        #expect(try #require(try refusal(outcome)).contains("temporary tables and settings"))
        #expect(readOnly.connection.statements.isEmpty)
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t WHERE id = 1"])
    }

    /// The statement runs, so the server has to keep it from writing: a
    /// function the read calls can.
    @Test func aProvenReadIsAnalyzedOnTheReadOnlyConnectionOnly() async throws {
        let connection = connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let readOnly = ReadOnlyTwin()

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, readOnly: readOnly)

        #expect(try refusal(outcome) == nil && outcome.planRanStatement == true)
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

        #expect(outcome.status == "error" && outcome.planRanStatement == nil)
        try await until { await readOnly.handedBack == [true] }
    }

    /// The lease was there, and the server then kept no read-only mode, as
    /// behind some connection poolers, or the idle connection was gone.
    @Test(arguments: [DriverError.readOnlyUnavailable("no read-only mode"), .connectionLost("closed")])
    func aReadOnlyConnectionThatFailsLeavesTheEstimatedPlan(error: DriverError) async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let readOnly = ReadOnlyTwin(failingWith: error)

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side, readOnly: readOnly)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("none is available"))
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t"])
        // It can have begun on the connection that is gone.
        #expect(outcome.planRanStatement == nil)
        try await until { await readOnly.handedBack == [true] }
    }

    @Test func withoutAReadOnlyConnectionTheReadIsNotAnalyzed() async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("none is available"))
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t"])
    }

    // MARK: The session's own connection

    @Test(arguments: [
        (DriverID.postgres, "SELECT * FROM t"), (.postgres, "DELETE FROM t WHERE id = 1"), (.mysql, "SELECT * FROM t"),
        (.mysql, "DELETE FROM t WHERE id = 1"), (.sqlite, "SELECT * FROM t"),
    ])
    func aPlanIsNotMadeOnTheSessionsConnection(driver: DriverID, sql: String) async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(driver, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: false, on: session, plansOn: side)

        #expect(outcome.status == "ok", "\(outcome.resultJSON ?? "")")
        #expect(outcome.resultJSON?.contains("plan_scope") == false)
        #expect(explains(side).count == 1)
        #expect(connection.statements.isEmpty)
    }

    /// Another connection could mean another table by the same name, and a
    /// plan of the wrong table is worse than none. A measured plan would be
    /// made without the setting too.
    @Test(arguments: ["SET search_path TO shop", "CREATE TEMP TABLE t (id INT)", "SET enable_seqscan = off"], [false, true])
    func aSessionWithItsOwnStateGetsAReasonAndNoCard(sql: String, analyze: Bool) async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run(sql, on: session)
        let gate = ExplainGate()
        let readOnly = ReadOnlyTwin()

        let outcome = await explain(
            "SELECT * FROM t", analyze: analyze, on: session, plansOn: side, gate: gate, readOnly: readOnly
        )

        #expect(readOnly.connection.statements.isEmpty)
        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("chose a database or schema (USE, search_path)") == true)
        #expect(outcome.resultJSON?.contains("temporary tables or changed settings") == true)
        #expect(gate.asked.isEmpty)
        #expect(connection.statements == [sql])
        #expect(side.statements.isEmpty)
    }

    @Test func aSettingChangedWhileTheCardWaitsStopsThePlan() async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate { try? await self.run("SET search_path TO shop", on: session) }

        let outcome = await explain("SELECT * FROM t", analyze: false, on: session, plansOn: side, gate: gate)

        #expect(outcome.resultJSON?.contains("temporary tables or changed settings") == true)
        #expect(gate.asked.count == 1)
        #expect(connection.statements == ["SET search_path TO shop"])
        #expect(side.statements.isEmpty)
    }

    @Test func withoutAnotherConnectionNoPlanIsMade() async throws {
        let connection = connection()
        let session = session(on: connection)

        let refused = await explain("SELECT * FROM t", analyze: false, on: session)
        let unwired = QueryToolExecutor(
            session: session, gate: ExplainGate(), onPropose: { _, _ in }, activeTabStatements: { _ in ["SELECT 1"] }
        )

        for outcome in [refused, await unwired.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))] {
            #expect(outcome.resultJSON?.contains("none to this session's database is available") == true)
        }
        #expect(connection.statements.isEmpty)
    }

    /// The lock can be one of the user's own transaction, which a reconnect
    /// would lose. The first plan runs out of the tool's time, the second is
    /// ended by the server at the router's bound.
    @Test func aPlanThatTimesOutDoesNotAdviseToReconnect() async throws {
        let held = HeldStatement("EXPLAIN")
        let waiting = RecordedConnection(matching: .contains, replies: [], hold: held.hold)
        let ended = RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN", with: DriverError.cancelled)])
        let connection = connection(inTransaction: true)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)

        for (side, seconds) in [(waiting, 0.1), (ended, 60)] {
            let router = SidePlans.router(for: session, on: side)
            let executor = QueryToolExecutor(
                session: session, gate: ExplainGate(), onPropose: { _, _ in },
                activeTabStatements: { _ in ["SELECT 1"] }, planRouter: { router }, queryTimeoutSeconds: seconds
            )
            let outcome = await executor.execute(AIToolCall(id: "a", name: "explain_query", args: [:]))

            #expect(outcome.status == "error")
            #expect(outcome.resultJSON?.contains("timed out on the separate connection") == true)
            #expect(outcome.resultJSON?.contains("try reconnecting") == false)
        }
        held.release()
        #expect(connection.statements == ["BEGIN"])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    /// The user stops the assistant, not the statement of theirs that runs.
    @Test func aStoppedPlanLeavesTheSessionsConnectionAlone() async throws {
        let held = HeldStatement("EXPLAIN")
        let connection = connection()
        let side = RecordedConnection(matching: .contains, replies: [], hold: held.hold)
        let session = session(on: connection)
        let call = Task { await self.explain("SELECT 1", analyze: false, on: session, plansOn: side) }
        try await until { side.statements == ["EXPLAIN SELECT 1"] }

        call.cancel()
        let outcome = await call.value
        held.release()

        #expect(outcome.status == "denied")
        #expect(connection.statements.isEmpty)
        #expect(connection.cancelRequests == 0)
    }

    // MARK: SQL Server

    private func sqlServerSession(on connection: SwitchedPlanConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlserver, name: UUID().uuidString),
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
        #expect(outcome.resultJSON?.contains("ShowPlanXML") == true && outcome.planRanStatement == false)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(connection.batches == [
            "SET SHOWPLAN_XML ON", "UPDATE t SET a = 1 WHERE id = 1", "SET SHOWPLAN_XML OFF",
        ])
        #expect(session.gate.isFree)
    }

    @Test(arguments: ["BEGIN TRAN", "CREATE TABLE #t (id INT)"])
    func sqlServerIsNotAskedWhileTheSessionHoldsHiddenState(sql: String) async throws {
        let connection = SwitchedPlanConnection(database: "shop")
        connection.reportTransactionState(.unknown)
        let session = sqlServerSession(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run(sql, on: session)
        let gate = ExplainGate()

        let outcome = await explain("SELECT 1", analyze: false, on: session, gate: gate)

        #expect(outcome.status == "error")
        #expect(gate.asked.isEmpty)
        #expect(connection.batches == [sql])
    }

    @Test func aLongSQLServerPlanIsCutInTheAnswer() async throws {
        let plan = "<ShowPlanXML>" + String(repeating: #"<RelOp NodeId="1"/>"#, count: 10_000) + "</ShowPlanXML>"
        let main = SwitchedPlanConnection(database: "shop")
        let session = sqlServerSession(on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(
            "SELECT 1", analyze: false, on: session, plansOn: SwitchedPlanConnection(plan: plan, database: "master")
        )

        let json = try #require(outcome.resultJSON)
        #expect(json.utf8.count < 256 * 1024)
        #expect(json.contains("bytes are shown"))
        #expect(main.batches.isEmpty)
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

        let router = SidePlans.router(for: session, on: nil)
        let executor = QueryToolExecutor(
            session: session, gate: ExplainGate(), onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT 1"] }, planRouter: { router }, queryTimeoutSeconds: 0.1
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
                expected.sql, analyze: expected.analyze, on: session, plansOn: connection(), gate: gate,
                readOnly: ReadOnlyTwin()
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
        let side = self.connection()
        let session = session(.sqlite, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate()

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side, gate: gate)

        #expect(try refusal(outcome) == nil)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(explains(side) == ["EXPLAIN QUERY PLAN SELECT * FROM t"])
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
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(sql, analyze: false, on: session, plansOn: side)

        #expect(try refusal(outcome) == nil)
        #expect(explains(side) == ["EXPLAIN \(sql)"])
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
        let side = self.connection()
        let session = session(text.0, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let outcome = await explain(text.1, analyze: false, on: session, plansOn: side)

        #expect(outcome.status == "ok", "\(outcome.resultJSON ?? "")")
        #expect(explains(side) == ["\(text.0 == .mysql ? "EXPLAIN" : "EXPLAIN QUERY PLAN") \(text.1)"])
    }

    // MARK: The user's transaction

    /// The user's transaction holds nothing of the plan, not even a
    /// savepoint, and a plan that fails leaves it usable.
    @Test func aPlanBesideAnOpenTransactionSaysWhatItDoesNotSee() async throws {
        let missing = DriverError.queryFailed(message: "relation gone does not exist", code: nil)
        let connection = connection(inTransaction: true)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)

        let plan = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: self.connection())
        let failed = await explain(
            "SELECT * FROM gone", analyze: false, on: session,
            plansOn: RecordedConnection(matching: .contains, replies: [.fails("FROM gone", with: missing)])
        )

        #expect(try #require(try refusal(plan)).contains("open transaction"))
        #expect(plan.resultJSON?.contains("plan_scope") == true)
        #expect(failed.status == "error")
        #expect(failed.resultJSON?.contains("does not exist") == true)
        #expect(failed.resultJSON?.contains("does not see uncommitted changes") == true)
        #expect(connection.statements == ["BEGIN"])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    @Test func autocommitOffGetsTheEstimatedPlan() async throws {
        let connection = connection(.mysql)
        let side = self.connection()
        let session = session(.mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("SET autocommit = 0", on: session)
        try await run("COMMIT", on: session)

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side)

        let reason = try #require(try refusal(outcome))
        #expect(reason.contains("autocommit off"))
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t"])
        #expect(outcome.resultJSON?.contains("plan_scope") == true)
        #expect(connection.statements == ["SET autocommit = 0", "COMMIT"])
    }

    /// The card can stay open for minutes, and the user can open a
    /// transaction meanwhile.
    @Test func aTransactionOpenedWhileTheCardWaitsStopsTheAnalyze() async throws {
        let connection = connection(inTransaction: true)
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let gate = ExplainGate { try? await self.run("BEGIN", on: session) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side, gate: gate)

        let reason = try #require(try refusal(outcome))
        #expect(gate.asked.map(\.planOnly) == [false])
        #expect(reason.contains("open transaction"))
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t"])
    }

    /// The card promised that the statement does not run, so a transaction
    /// that ends meanwhile does not make it run.
    @Test func aPlanOnlyCardNeverLeadsToARun() async throws {
        let connection = connection()
        let side = self.connection()
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("BEGIN", on: session)
        let gate = ExplainGate { try? await self.run("COMMIT", on: session) }

        let outcome = await explain("SELECT * FROM t", analyze: true, on: session, plansOn: side, gate: gate)

        #expect(try refusal(outcome) != nil)
        #expect(gate.asked.map(\.planOnly) == [true])
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t"])
    }

    // MARK: Read-only mode

    /// The card, the request and the answer are about the query in place of
    /// the write, and nothing runs whatever `analyze` asks for.
    @Test func aWriteInReadOnlyModeGetsThePlanOfItsQuery() async throws {
        let connection = connection(.mysql)
        let side = self.connection()
        let session = session(.mysql, on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        let gate = ExplainGate(), twin = ReadOnlyTwin()

        let outcome = await explain(
            "DELETE FROM t WHERE id = 1", analyze: true, on: session, plansOn: side, gate: gate, readOnly: twin
        )

        #expect(try refusal(outcome)?.contains("writes are not executed") == true)
        #expect(outcome.resultJSON?.contains("plan_of") == true)
        #expect(gate.asked.map(\.sql) == ["SELECT * FROM t WHERE id = 1"] && gate.asked.map(\.planOnly) == [true])
        #expect(explains(side) == ["EXPLAIN SELECT * FROM t WHERE id = 1"])
        #expect(connection.statements.isEmpty && twin.connection.statements.isEmpty)
    }

    @Test func aWriteWithoutAQueryGetsNoCardInReadOnlyMode() async {
        let connection = connection(.mysql)
        let session = session(.mysql, on: connection)
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        let gate = ExplainGate()

        let outcome = await explain("INSERT INTO t VALUES (1)", analyze: false, on: session, plansOn: connection, gate: gate)

        #expect(outcome.status == "error")
        #expect(gate.asked.isEmpty && connection.statements.isEmpty)
    }
}
