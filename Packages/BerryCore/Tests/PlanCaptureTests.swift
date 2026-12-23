import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// How a query plan is asked for, and what is refused, on connections that
/// record what they are sent.
@Suite("Plan capture")
struct PlanCaptureTests {
    private static let on = "SET SHOWPLAN_XML ON"
    private static let off = "SET SHOWPLAN_XML OFF"

    private func sqlServer(on connection: any DriverConnection, profileID: UUID? = nil) -> Session {
        Session(
            id: UUID(), profileID: profileID, isProduction: false,
            config: ConnectionConfig(driver: .sqlserver, name: "recorded"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    private func explaining(
        _ driver: DriverID, on connection: RecordedConnection, profileID: UUID? = nil, isProduction: Bool = false
    ) -> Session {
        Session(
            id: UUID(), profileID: profileID, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: driver == .mysql ? MySQLDialect() : PostgresDialect(), driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: true
        )
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    private func capture(_ statement: String, on session: Session) async throws -> RawPlan {
        try await QueryService.capturePlan(QueryService.planSteps(for: statement, on: session), on: session)
    }

    // MARK: The order of the batches

    @Test func theStatementIsSentBetweenTheSwitches() async throws {
        let connection = SwitchedPlanConnection()

        let plan = try await capture("DELETE FROM t", on: sqlServer(on: connection))

        #expect(connection.batches == [Self.on, "DELETE FROM t", Self.off])
        #expect(plan.format == .sqlServerShowplanXML)
        #expect(plan.rows == [[.text(SwitchedPlanConnection.planXML)]])
    }

    @Test func planIsNotSentWhenSetupFails() async throws {
        let connection = SwitchedPlanConnection(failing: [Self.on])

        await #expect(throws: PlanSetupFailed(message: "Query failed: refused")) {
            try await capture("DELETE FROM t", on: sqlServer(on: connection))
        }

        #expect(!connection.batches.contains("DELETE FROM t"))
    }

    /// The batches of the setup after the one that failed are not sent
    /// either.
    @Test func cleanupRunsWhenSetupFails() async throws {
        let connection = SwitchedPlanConnection(failing: ["SET A"])
        let steps = PlanSteps(
            setup: ["SET A ON", "SET B ON"], plan: "SELECT 1", cleanup: ["SET B OFF", "SET C OFF"],
            format: .sqlServerShowplanXML
        )

        await #expect(throws: PlanSetupFailed.self) {
            try await QueryService.capturePlan(steps, on: sqlServer(on: connection))
        }

        #expect(connection.batches == ["SET A ON", "SET B OFF", "SET C OFF"])
    }

    @Test func cleanupRunsWhenPlanFails() async throws {
        let connection = SwitchedPlanConnection(failing: ["FROM gone"])
        let session = sqlServer(on: connection)

        await #expect(throws: DriverError.self) { try await capture("SELECT * FROM gone", on: session) }

        #expect(connection.batches == [Self.on, "SELECT * FROM gone", Self.off])
        #expect(session.gate.isFree)
        try await run("SELECT 1", on: session)
    }

    /// The plan arrived, and still the caller is told: the connection would
    /// answer its next statement with a plan.
    @Test func aFailedCleanupIsReportedAndNothingRunsAfterIt() async throws {
        let connection = SwitchedPlanConnection(failing: [Self.off])
        let session = sqlServer(on: connection)

        await #expect(throws: PlanCleanupFailed.self) { try await capture("SELECT 1", on: session) }
        #expect(session.gate.isFree)

        await #expect(throws: DriverError.self) { try await run("SELECT 42", on: session) }
        #expect(!connection.batches.contains("SELECT 42"))
    }

    /// Without a driver that runs the batches in one stretch, the statement
    /// could run instead of being planned.
    @Test func stepsThatSwitchNeedTheDriver() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = sqlServer(on: connection)
        let steps = try QueryService.planSteps(for: "DELETE FROM t", on: session)

        await #expect(throws: PlanRequestRefused.unsupported(.estimated)) {
            try await QueryService.capturePlan(steps, on: session)
        }
        await #expect(throws: PlanRequestRefused.unsupported(.estimated)) {
            try await QueryService.capturePlan(steps, on: session, via: { connection.execute($0) })
        }

        #expect(connection.statements.isEmpty)
    }

    // MARK: History

    @Test func capturePlanRecordsNoHistory() async throws {
        let postgres = explaining(
            .postgres, on: RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)]),
            profileID: UUID()
        )
        for session in [sqlServer(on: SwitchedPlanConnection(), profileID: UUID()), postgres] {
            let recorded = try await RecordedHistory.statements(of: session) {
                _ = try await capture("SELECT 2", on: session)
            }
            #expect(recorded.isEmpty)
        }
    }

    // MARK: What the session holds

    @Test func refusesSetupStepsOnMainConnectionWithHiddenState() async throws {
        let cases: [([String], PlanRefusedOnSessionState)] = [
            (["BEGIN TRAN"], .openTransaction),
            (["SET IMPLICIT_TRANSACTIONS ON", "COMMIT"], .implicitTransactions),
            (["CREATE TABLE #t (id INT)"], .sessionLocalState),
            (["USE shop", "SET ROWCOUNT 5", "CREATE TABLE #t (id INT)"], .sessionLocalState),
        ]
        for (statements, refusal) in cases {
            let connection = SwitchedPlanConnection()
            connection.reportTransactionState(.unknown)
            let session = sqlServer(on: connection)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            for sql in statements { try await run(sql, on: session) }

            await #expect(throws: refusal) { try await capture("SELECT 1", on: session) }

            #expect(connection.batches == statements)
            #expect(session.gate.isFree)
        }
    }

    /// No keyword said so: a procedure or an error left it open.
    @Test func aTransactionOnlyTheServerKnowsOfIsRefusedToo() async throws {
        let connection = SwitchedPlanConnection()
        connection.reportTransactionState(.open)
        let session = sqlServer(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: PlanRefusedOnSessionState.openTransaction) { try await capture("SELECT 1", on: session) }

        #expect(connection.batches.isEmpty)
    }

    /// The plan is made in that database, on the same connection.
    @Test func aDatabaseChosenWithUseIsNoReasonToRefuse() async throws {
        let connection = SwitchedPlanConnection()
        let session = sqlServer(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("USE shop", on: session)
        #expect(SessionStateTracker.shared.state(for: session.id).isHiddenFromOtherConnections)

        _ = try await capture("SELECT 1", on: session)

        #expect(connection.batches == ["USE shop", Self.on, "SELECT 1", Self.off])
    }

    // MARK: The turn

    private func scope(on session: Session, running sql: String) -> Task<Void, any Error> {
        Task {
            _ = try await TransactionScope.run(
                on: session, options: TransactionScope.Options(recordHistory: false, work: .csvImport)
            ) { runner in
                try await runner.run(sql)
                return (true, .commit)
            }
        }
    }

    /// The transaction the scope opened is gone when the plan's turn comes,
    /// so it is no reason to refuse.
    @Test func aPlanWaitsForTheScopeThatRuns() async throws {
        let held = HeldStatement("INSERT")
        let connection = SwitchedPlanConnection(hold: held.hold)
        let session = sqlServer(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let running = scope(on: session, running: "INSERT INTO t VALUES (1)")
        try await until { session.gate.running == .csvImport }

        let plan = Task { try await capture("SELECT 1", on: session) }
        try await session.gate.untilQueued(1)
        #expect(!connection.batches.contains(Self.on))
        held.release()
        try await within { try await running.value }
        _ = try await within { try await plan.value }

        #expect(connection.batches.suffix(3) == [Self.on, "SELECT 1", Self.off])
        #expect(session.gate.isFree)
    }

    @Test(arguments: [false, true])
    func aWaitForTheTurnCanBeGivenUp(byStopWaiting: Bool) async throws {
        for driver in [DriverID.sqlserver, .postgres] {
            let held = HeldStatement("INSERT")
            let recorded = RecordedConnection(
                matching: .contains, replies: [.noTransactionIsOpen(.postgres)], hold: held.hold
            )
            let switched = SwitchedPlanConnection(hold: held.hold)
            let session = driver == .sqlserver ? sqlServer(on: switched) : explaining(.postgres, on: recorded)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            let running = scope(on: session, running: "INSERT INTO t VALUES (1)")
            try await until { session.gate.running == .csvImport }
            let plan = Task { try await capture("SELECT 7", on: session) }
            try await session.gate.untilQueued(1)

            if byStopWaiting { session.gate.stopWaiting() } else { plan.cancel() }

            let result = await plan.result
            guard case .failure(let error) = result else {
                Issue.record("\(driver): a plan nobody waits for was made")
                return
            }
            #expect(error.isCancellation, "\(driver): \(error)")
            #expect(session.gate.running == .csvImport)
            held.release()
            try await within { try await running.value }
            #expect(session.gate.isFree)
            #expect(!(switched.batches + recorded.statements).contains { $0.contains("SELECT 7") })
        }
    }

    /// Nobody asked for it, so nobody is told that it waits.
    @Test func aBackgroundPlanWaitsWithoutBeingShown() async throws {
        for driver in [DriverID.sqlserver, .postgres] {
            let recorded = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
            let session = driver == .sqlserver
                ? sqlServer(on: SwitchedPlanConnection()) : explaining(.postgres, on: recorded)
            let turn = try await session.gate.enter(.csvImport, alone: true)
            let steps = try QueryService.planSteps(for: "SELECT 1", on: session)
            let plan = Task { try await QueryService.capturePlan(steps, on: session, isBackground: true) }
            try await session.gate.untilQueued(1)

            #expect(session.gate.waiting == nil, "\(driver)")

            turn?.leave()
            _ = try await within { try await plan.value }
            #expect(session.gate.isFree)
        }
    }

    /// Nothing opens a transaction or runs while the session shows plans.
    @Test func aStatementWaitsForThePlan() async throws {
        let held = HeldStatement("SELECT 1")
        let connection = SwitchedPlanConnection(hold: held.hold)
        let session = sqlServer(on: connection)
        let plan = Task { try await capture("SELECT 1", on: session) }
        try await until { session.gate.running == .explain }

        let next = Task { try await run("SELECT 2", on: session) }
        try await session.gate.untilQueued(1)
        held.release()
        _ = try await within { try await plan.value }
        try await within { try await next.value }

        #expect(connection.batches == [Self.on, "SELECT 1", Self.off, "SELECT 2"])
    }

    /// A caller that is gone before the driver starts gets no switch at all.
    @Test func aCancelledPlanLeavesNothingSwitched() async throws {
        let held = HeldStatement("SELECT 1")
        let connection = SwitchedPlanConnection(hold: held.hold)
        let session = sqlServer(on: connection)
        let plan = Task { try await capture("SELECT 1", on: session) }
        try await until { session.gate.running == .explain }

        plan.cancel()
        _ = await plan.result

        #expect(connection.batches.isEmpty)
        #expect(session.gate.isFree)
    }

    // MARK: The write gate

    /// Each text makes the server run a write behind `EXPLAIN`.
    @Test(arguments: [
        (DriverID.postgres, "ANALYZE UPDATE t SET a = 1 WHERE id = 1"),
        (.postgres, #"("analyze") DELETE FROM t"#),
        (.mysql, "/*!80018 ANALYZE */ UPDATE t, u SET t.a = 1 WHERE t.id = u.id"),
    ])
    func aRequestThatRunsAWriteIsStillAskedAbout(text: (DriverID, String)) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = explaining(text.0, on: connection, isProduction: true)
        let steps = try QueryService.planSteps(for: text.1, on: session)

        let approval = await QueryService.authorize([steps.plan], on: session, presenter: RecordingPrompter(.decline))
        #expect(approval == nil)
        await #expect(throws: PlanRequestRefused.wouldRunTheStatement) {
            try await QueryService.capturePlan(steps, on: session, isBackground: true)
        }
        #expect(connection.statements.isEmpty)
    }

    /// Some servers run the comment and others skip it, so one reading with
    /// two statements is enough.
    @Test(arguments: [
        (DriverID.postgres, "SELECT 1; DELETE FROM t"),
        (.mysql, "SELECT 1; DELETE FROM t"),
        (.mysql, "SELECT 1 /*!80000 ; DELETE FROM t */"),
        (.mysql, "SELECT 1 /*!99999 */ /*M!100100 ; DELETE FROM t */"),
    ])
    func aTextWithMoreThanOneStatementIsRefused(text: (DriverID, String)) async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = explaining(text.0, on: connection)

        #expect(throws: PlanRequestRefused.notOneStatement) { try QueryService.planSteps(for: text.1, on: session) }
        let steps = PlanSteps(plan: "EXPLAIN \(text.1)", format: .postgresText)
        await #expect(throws: PlanRequestRefused.notOneStatement) {
            try await QueryService.capturePlan(steps, on: session)
        }
        #expect(connection.statements.isEmpty)
    }

    /// It runs the statement, so it goes over a connection the server keeps
    /// read-only and never over the session's own.
    @Test func anActualPlanNeedsAnotherConnection() async throws {
        let main = RecordedConnection(matching: .contains)
        let readOnly = RecordedConnection(matching: .contains)
        let session = explaining(.postgres, on: main)
        let steps = try QueryService.planSteps(for: "SELECT 1", kind: .actual, on: session)

        await #expect(throws: PlanRequestRefused.wouldRunTheStatement) {
            try await QueryService.capturePlan(steps, on: session)
        }
        #expect(main.statements.isEmpty)

        _ = try await QueryService.capturePlan(
            steps, on: session, via: { readOnly.executeReadOnly($0, timeout: .seconds(5)) }
        )
        #expect(readOnly.statements == ["EXPLAIN (ANALYZE, BUFFERS) SELECT 1"])
        #expect(main.statements.isEmpty)
    }

    // MARK: SQL Server's text, which passes no write gate

    private func refusal(of statement: String) -> PlanRequestRefused? {
        do {
            _ = try QueryService.planSteps(for: statement, on: sqlServer(on: SwitchedPlanConnection()))
            return nil
        } catch {
            return error as? PlanRequestRefused
        }
    }

    @Test(arguments: [
        "SELECT 1; DELETE FROM t", "SELECT 1 DELETE FROM t", "SELECT 1\nSET SHOWPLAN_XML OFF\nDELETE FROM t",
        "SELECT 1 USE shop", "DELETE FROM t EXEC p", "SELECT 1; ;SELECT 2", "SELECT 1 COMMIT", ";",
        "SELECT 'open", "SELECT 1 /* open", "SELECT 1\u{0}",
    ])
    func planStepsRefuseMultiStatementText(statement: String) {
        #expect(refusal(of: statement) == .notOneStatement)
    }

    @Test(arguments: [
        "SET SHOWPLAN_XML OFF", "SET NOCOUNT ON", "USE shop", "BEGIN TRAN", "COMMIT", "ROLLBACK", "SAVE TRAN a",
        "CREATE TABLE t (id INT)", "DROP TABLE t", "TRUNCATE TABLE t", "KILL 53", "DECLARE @a INT", "sp_who",
        "IF 1 = 1 DELETE FROM t", "WAITFOR DELAY '1'", "[SELECT] 1", "(DELETE FROM t)",
        "EXECUTE AS USER = 'reader'", "EXEC AS LOGIN = 'reader'", "EXECUTE AS CALLER",
    ])
    func planStepsRefuseSetAndUse(statement: String) {
        let refusal = refusal(of: statement)
        #expect(refusal == .hasNoPlan || refusal == .notOneStatement, "\(String(describing: refusal))")
    }

    @Test(arguments: [
        "SELECT * FROM OPENQUERY(far, 'DELETE FROM t')", "SELECT * FROM [OPENQUERY](far, 'x')",
        "INSERT INTO t SELECT * FROM OPENROWSET('p', 'c', 'q')", "EXEC ('DELETE FROM t') AT far",
        "INSERT INTO t EXEC ('SELECT 1') AT far", "INSERT INTO t (id) EXECUTE ('SELECT 1') AT far",
        "SELECT * FROM OPENDATASOURCE('p', 'c').d.s.t",
    ])
    func aTextForAnotherServerIsRefused(statement: String) {
        #expect(refusal(of: statement) == .readsAnotherServer)
    }

    @Test(arguments: [
        "SELECT 1", "SELECT 1;", "-- note\nSELECT 1 -- end", "(SELECT 1) UNION (SELECT 2)", "SELECT 'a; DELETE FROM t'",
        "WITH a AS (SELECT 1 AS x) SELECT * FROM a", "WITH a AS (SELECT * FROM t) DELETE FROM a",
        "INSERT INTO t (id) VALUES (1)", "INSERT INTO t SELECT id FROM u", "INSERT INTO t EXEC p",
        "INSERT t DEFAULT VALUES", "UPDATE t SET a = 1 FROM t JOIN u ON t.id = u.id", "DELETE t FROM t JOIN u ON t.id = u.id",
        "UPDATE t SET a = 1 OUTPUT inserted.id WHERE id = 1", "SELECT * INTO copy FROM t", "EXEC p 1", "EXECUTE p @a = 1",
        "EXEC far.shop.dbo.p",
        "SELECT * FROM t OPTION (USE HINT ('FORCE_ORDER'))", "SELECT * FROM t WITH (NOLOCK) ORDER BY id OFFSET 1 ROWS FETCH NEXT 5 ROWS ONLY",
        "MERGE t USING u ON t.id = u.id WHEN MATCHED THEN UPDATE SET a = 1 WHEN NOT MATCHED THEN INSERT (id) VALUES (u.id) WHEN NOT MATCHED BY SOURCE THEN DELETE;",
        "SELECT [set], [use] FROM t", "SELECT * FROM #t", "SELECT N'xin chào'", "SELECT [tên] FROM [đơn hàng]",
        "SELECT tên FROM đơn_hàng", "SELECT @@VERSION, $1.50, 0xFF", "SELECT SYSDATETIME() AT TIME ZONE 'UTC'",
    ])
    func everyStatementSQLServerPlansIsAccepted(statement: String) {
        #expect(refusal(of: statement) == nil)
    }
}
