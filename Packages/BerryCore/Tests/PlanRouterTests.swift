import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Which connection a plan is made on, and that the session's own one is
/// left alone, on connections that record what they are sent.
@Suite("Plan router", .timeLimit(.minutes(1)))
struct PlanRouterTests {
    private static let on = "SET SHOWPLAN_XML ON"
    private static let off = "SET SHOWPLAN_XML OFF"
    private static let lockTimeout = "SET LOCK_TIMEOUT 5000"

    private func router() -> PlanRouter {
        PlanRouter(
            readOnly: ReadOnlyConnections(
                purpose: .plan, driverType: { _ in PlanScriptedDriver.self }, clock: ManualTime().clock
            ),
            plain: PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        )
    }

    private func recorded(
        _ driver: DriverID = .postgres, hold: (@Sendable (String) async -> Void)? = nil
    ) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: [
                .noTransactionIsOpen(driver == .mysql ? .mysql : .postgres),
                .rows("EXPLAIN", columns: ["plan"], rows: [[.text("Seq Scan")]]),
            ],
            hold: hold
        )
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    @discardableResult
    private func capture(_ statement: String, on session: Session, through router: PlanRouter) async throws -> RawPlan {
        try await router.capture(QueryService.planSteps(for: statement, on: session), on: session)
    }

    private func place(_ statement: String, on session: Session) throws -> PlanRouter.Place {
        try router().place(for: QueryService.planSteps(for: statement, on: session), on: session)
    }

    // MARK: Engines that answer EXPLAIN

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite])
    func aPlanIsMadeOnTheReadOnlyConnection(driver: DriverID) async throws {
        let main = recorded(), side = recorded()
        let script = PlanScript(connections: [side])
        let session = await script.session(driver, on: main, filePath: "/data/shop.sqlite")
        let router = router()

        let plan = try await capture("SELECT * FROM t", on: session, through: router)

        #expect(plan.rows == [[.text("Seq Scan")]])
        #expect(main.statements.isEmpty)
        #expect(main.serverTransactionStateReads == 0)
        #expect(main.transactionStateProbes == 0)
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly])
        #expect(side.calls.last?.timeout == PlanRouter.timeout)
        #expect(script.configs.map(\.applicationName) == ["BerryDB plan (read-only)"])
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    /// A long statement in another tab holds the session's connection.
    @Test func aPlanDoesNotWaitForTheUsersStatement() async throws {
        let held = HeldStatement("long")
        let main = recorded(hold: held.hold)
        let session = await PlanScript(connections: [recorded()]).session(.postgres, on: main)
        let router = router()
        let running = Task { try await run("SELECT long", on: session) }
        try await until { main.statements == ["SELECT long"] }

        try await capture("SELECT * FROM t", on: session, through: router)

        #expect(main.statements == ["SELECT long"])
        held.release()
        try await running.value
        await router.closeAll()
    }

    /// MySQL refuses to plan a write in a read-only transaction.
    @Test func aWriteIsPlannedOnTheOtherConnectionOnMySQL() async throws {
        let main = recorded(), side = recorded()
        let script = PlanScript(connections: [side])
        let session = await script.session(.mysql, on: main)
        let router = router()

        try await capture("UPDATE t SET a = 1", on: session, through: router)

        #expect(main.statements.isEmpty)
        #expect(side.statements == ["SET SESSION lock_wait_timeout = 5", "EXPLAIN UPDATE t SET a = 1"])
        #expect(script.configs.map(\.applicationName) == ["BerryDB plan"])
        await router.closeAll()
    }

    @Test func whatMySQLPlansInAReadOnlyTransaction() async throws {
        let session = await PlanScript().session(.mysql, on: recorded())
        for write in [
            "INSERT INTO t VALUES (1)", "REPLACE INTO t VALUES (1)", "DELETE FROM t",
            "WITH c AS (SELECT 1) DELETE FROM t", "FORMAT=JSON UPDATE t SET a = 1",
            "SELECT * FROM t FOR UPDATE", "SELECT * FROM (SELECT * FROM t FOR UPDATE) d",
        ] {
            #expect(try place(write, on: session) == .side(.plain(database: nil)), "\(write)")
        }
        for read in [
            "WITH c AS (SELECT 1) SELECT * FROM c", "(SELECT 1)", "SELECT * FROM (SELECT `update` FROM t) d",
            "SELECT CONCAT(REPLACE(a, 'x', 'y')) FROM t", "TABLE t",
        ] {
            #expect(try place(read, on: session) == .side(.readOnly), "\(read)")
        }
        // Refused there, whatever it holds.
        #expect(try place("SELECT /*!80000 1, */ 2", on: session) == .ownConnection)
    }

    @Test func aWriteIsPlannedReadOnlyElsewhere() async throws {
        for driver in [DriverID.postgres, .sqlite] {
            let session = await PlanScript().session(driver, on: recorded(), filePath: "/data/shop.sqlite")
            #expect(try place("DELETE FROM t", on: session) == .side(.readOnly))
        }
    }

    /// libSQL has no read-only connection.
    @Test func aPlanOfLibSQLUsesTheOtherConnection() async throws {
        let main = SwitchedPlanConnection()
        let script = PlanScript()
        let session = await script.session(.libsql, on: main)
        let router = router()

        try await capture("SELECT 1", on: session, through: router)

        #expect(main.batches.isEmpty)
        #expect(script.connections[0].batches == ["EXPLAIN QUERY PLAN SELECT 1"])
        #expect(script.configs.map(\.applicationName) == ["BerryDB plan"])
        await router.closeAll()
    }

    /// Another connection would plan without it.
    @Test(arguments: [
        (DriverID.postgres, "CREATE TEMP TABLE t (id INT)"), (.postgres, "SET search_path = app"),
        (.postgres, "SET ROLE reader"), (.postgres, "BEGIN"), (.postgres, "SET enable_seqscan = off"),
        (.mysql, "USE shop"), (.mysql, "SET autocommit = 0"), (.mysql, "SET @id = 5"),
        (.sqlite, "ATTACH 'other.sqlite' AS other"), (.sqlite, "ANALYZE"),
    ])
    func whatTheSessionHoldsKeepsThePlanOnItsConnection(driver: DriverID, sql: String) async throws {
        let main = recorded(driver)
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(driver, on: main, filePath: "/data/shop.sqlite")
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run(sql, on: session)

        try await capture("SELECT * FROM t", on: session, through: router)

        #expect(main.statements.contains { $0.hasPrefix("EXPLAIN") })
        #expect(script.configs.isEmpty)
    }

    /// A text typed so that the server runs the statement, or stores the plan
    /// in the session, is no plan alone.
    @Test func aRequestThatMayDoMoreStaysOnTheSessionsConnection() async throws {
        let postgres = await PlanScript().session(.postgres, on: recorded())
        #expect(try place("ANALYZE DELETE FROM t", on: postgres) == .ownConnection)
        #expect(try place("(ANALYZE) DELETE FROM t", on: postgres) == .ownConnection)
        let mysql = await PlanScript().session(.mysql, on: recorded())
        #expect(try place("FORMAT=JSON INTO @plan SELECT 1", on: mysql) == .ownConnection)
        let sqlite = await PlanScript().session(.sqlite, on: recorded(), filePath: "/data/shop.sqlite")
        #expect(try place("PRAGMA foreign_keys = ON", on: sqlite) == .ownConnection)
    }

    /// The write gate reads these as reads, but the server runs the
    /// statement: on a read-only connection within a minute only, and on the
    /// other one with nothing that keeps it from writing.
    @Test(arguments: [
        (DriverID.postgres, "ANALYZE SELECT 1"), (.postgres, "(ANALYZE, BUFFERS) SELECT 1"),
        (.mysql, "ANALYZE SELECT * FROM t"), (.mysql, "ANALYZE SELECT * FROM t FOR UPDATE"),
    ])
    func aRequestThatRunsAReadStaysOnTheSessionsConnection(driver: DriverID, text: String) async throws {
        let session = await PlanScript().session(driver, on: recorded(driver))
        #expect(try place(text, on: session) == .ownConnection)
    }

    /// Another connection would open another, empty database.
    @Test(arguments: [nil, "", ":memory:", "file::memory:?cache=shared", "file:x?mode=memory"])
    func aDatabaseInMemoryIsPlannedWhereItIs(path: String?) async throws {
        let session = await PlanScript().session(.sqlite, on: recorded(), filePath: path)
        #expect(try place("SELECT 1", on: session) == .ownConnection)
    }

    /// As on a server that lets the user connect once.
    @Test(arguments: [DriverID.postgres, .mysql])
    func withoutAnotherConnectionTheSessionsOwnMakesThePlan(driver: DriverID) async throws {
        for statement in ["SELECT 1", "DELETE FROM t"] {
            let main = recorded(driver)
            let session = await PlanScript(connections: []).session(driver, on: main)
            let router = router()

            let plan = try await capture(statement, on: session, through: router)

            #expect(plan.rows == [[.text("Seq Scan")]])
            #expect(main.statements.contains("EXPLAIN \(statement)"))
            await router.closeAll()
        }
    }

    /// The server's answer is the answer.
    @Test func aPlanTheServerRefusesIsNotAskedForAgain() async throws {
        let refusal = DriverError.queryFailed(message: "no such table", code: nil)
        let main = recorded()
        let side = RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN", with: refusal)])
        let session = await PlanScript(connections: [side]).session(.postgres, on: main)
        let router = router()

        await #expect(throws: DriverError.self) { try await capture("SELECT * FROM gone", on: session, through: router) }

        #expect(main.statements.isEmpty)
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    @Test func aCancelledPlanGivesItsLeaseBack() async throws {
        let held = HeldStatement("EXPLAIN")
        let main = recorded(), side = recorded(hold: held.hold)
        let session = await PlanScript(connections: [side]).session(.postgres, on: main)
        let router = router()
        let plan = Task { try await capture("SELECT 1", on: session, through: router) }
        try await until { side.statements == ["EXPLAIN SELECT 1"] }

        plan.cancel()

        await #expect(throws: (any Error).self) { try await plan.value }
        #expect(await router.readOnly.unfinishedLeases == 0)
        #expect(main.statements.isEmpty)
        #expect(main.cancelRequests == 0)
        await router.closeAll()
    }

    // MARK: SQL Server

    /// Between plans the connection is in `master`, where it keeps nobody from
    /// dropping or restoring the user's database.
    @Test func aPlanIsMadeInTheDatabaseOfTheSession() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript(connections: [SwitchedPlanConnection(database: "master")])
        let session = await script.session(.sqlserver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()

        try await capture("DELETE FROM a", on: session, through: router)
        try await capture("DELETE FROM b", on: session, through: router)
        #expect(main.batches.isEmpty)
        try await run("USE archive", on: session)
        try await main.setDatabase("archive")
        let sent = main.batches
        try await capture("DELETE FROM c", on: session, through: router)

        #expect(main.batches == sent)
        #expect(script.connections[0].batches == [
            Self.lockTimeout, "USE shop", Self.on, "DELETE FROM a", Self.off, "USE master",
            "USE shop", Self.on, "DELETE FROM b", Self.off, "USE master",
            "USE archive", Self.on, "DELETE FROM c", Self.off, "USE master",
        ])
        await router.closeAll()
    }

    /// The name can be too long to read whole, or the database renamed since.
    @Test func aDatabaseThatIsNotKnownKeepsThePlanOnTheSessionsConnection() async throws {
        for (database, failing) in [(nil, []), ("renamed", ["USE renamed"])] as [(String?, [String])] {
            let main = SwitchedPlanConnection(database: database)
            let script = PlanScript(connections: [SwitchedPlanConnection(failing: failing)])
            let session = await script.session(.sqlserver, on: main)
            let router = router()

            try await capture("SELECT 1", on: session, through: router)

            #expect(main.batches == [Self.on, "SELECT 1", Self.off])
            #expect(!script.connections[0].batches.contains("SELECT 1"))
            await router.closeAll()
        }
    }

    @Test func refusesHiddenStateWithoutAskingTheServer() async throws {
        let cases: [(String, PlanRefusedOnSessionState)] = [
            ("BEGIN TRAN", .openTransaction), ("SET IMPLICIT_TRANSACTIONS ON", .openTransaction),
            ("CREATE TABLE #t (id INT)", .sessionLocalState),
        ]
        for (sql, refusal) in cases {
            let main = SwitchedPlanConnection(database: "shop")
            main.reportTransactionState(.unknown)
            let script = PlanScript()
            let session = await script.session(.sqlserver, on: main)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            try await run(sql, on: session)

            await #expect(throws: refusal) { try await capture("SELECT 1", on: session, through: router()) }

            #expect(main.batches == [sql])
            #expect(script.configs.isEmpty)
        }
    }

    /// An import in another tab. Its transaction is not one the user could
    /// commit first, so the plan waits for its end.
    @Test func aTransactionOfTheAppsOwnIsWaitedForAndNotRefused() async throws {
        let importing = ROGate()
        let server = ReportedTransaction()
        let main = SwitchedPlanConnection(database: "shop", hold: { sql in
            await server.hears(sql)
            if sql.contains("INSERT") { await importing.pass() }
        })
        await server.speaks(for: main)
        let session = await PlanScript().session(.sqlserver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let scope = Task {
            let options = TransactionScope.Options(recordHistory: false, work: .csvImport)
            _ = try await TransactionScope.run(on: session, options: options) { runner -> (Bool, TransactionScope.End) in
                try await runner.run("INSERT INTO t VALUES (1)")
                return (true, .commit)
            }
        }
        await importing.waitUntilReached()
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        let plan = Task { try await capture("SELECT 1", on: session, through: router()) }
        try await until { session.gate.queuedCount == 1 }
        await importing.open()

        #expect(try await plan.value.rows == [[.text(SwitchedPlanConnection.planXML)]])
        try await scope.value
        #expect(main.batches.suffix(3) == [Self.on, "SELECT 1", Self.off])
    }

    @Test func aChangedSettingKeepsThePlanOnTheSessionsConnection() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript()
        let session = await script.session(.sqlserver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("SET FORCEPLAN ON", on: session)

        try await capture("SELECT 1", on: session, through: router())

        #expect(main.batches.contains("SELECT 1"))
        #expect(script.configs.isEmpty)
    }

    @Test func withoutAnotherConnectionSQLServerPlansOnTheSessions() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let session = await PlanScript(connections: []).session(.sqlserver, on: main)

        try await capture("SELECT 1", on: session, through: router())

        #expect(main.batches == [Self.on, "SELECT 1", Self.off])
    }

    /// The plan connection is lost with it, the session's own is not.
    @Test func aFailedCleanupLeavesTheSessionsConnectionUsable() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript(connections: [SwitchedPlanConnection(failing: [Self.off], database: "shop")])
        let session = await script.session(.sqlserver, on: main)

        await #expect(throws: PlanCleanupFailed.self) {
            try await capture("SELECT 1", on: session, through: router())
        }

        #expect(script.connections[0].isClosed)
        try await run("SELECT 2", on: session)
        #expect(main.batches == ["SELECT 2"])
    }

    // MARK: Plans nobody asked for

    @discardableResult
    private func captureInBackground(
        _ statement: String, on session: Session, through router: PlanRouter
    ) async throws -> RawPlan {
        try await router.captureInBackground(QueryService.planSteps(for: statement, on: session), on: session)
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite])
    func aBackgroundPlanIsMadeOnTheOtherConnection(driver: DriverID) async throws {
        let main = recorded(driver), side = recorded()
        let script = PlanScript(connections: [side])
        let session = await script.session(driver, on: main, filePath: "/data/shop.sqlite")
        let router = router()

        let plan = try await captureInBackground("SELECT * FROM t", on: session, through: router)

        #expect(plan.rows == [[.text("Seq Scan")]])
        #expect(main.calls.isEmpty)
        #expect(main.serverTransactionStateReads == 0)
        #expect(main.transactionStateProbes == 0)
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly])
        #expect(side.calls.last?.timeout == PlanRouter.backgroundTimeout)
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    @Test func aBackgroundPlanOfLibSQLIsMadeOnTheOtherConnection() async throws {
        let main = SwitchedPlanConnection()
        let script = PlanScript()
        let session = await script.session(.libsql, on: main)
        let router = router()

        try await captureInBackground("SELECT 1", on: session, through: router)

        #expect(main.batches.isEmpty)
        #expect(script.connections[0].batches == ["EXPLAIN QUERY PLAN SELECT 1"])
        await router.closeAll()
    }

    /// On both pools: MySQL plans a locking read on the one that can write.
    @Test(arguments: [
        (DriverID.postgres, "SELECT 1"), (.mysql, "SELECT 1"), (.mysql, "SELECT * FROM t FOR UPDATE"),
    ])
    func aBackgroundPlanNeverFallsBackToTheSessionsConnection(driver: DriverID, statement: String) async throws {
        let main = recorded(driver)
        let session = await PlanScript(connections: []).session(driver, on: main)
        let router = router()

        await #expect(throws: SidePlanRefused.noConnection) {
            try await captureInBackground(statement, on: session, through: router)
        }

        #expect(main.calls.isEmpty)
        await router.closeAll()
    }

    @Test(arguments: [
        (DriverID.postgres, "BEGIN"), (.postgres, "CREATE TEMP TABLE t (id INT)"), (.postgres, "SET search_path = app"),
        (.mysql, "SET autocommit = 0"), (.mysql, "USE shop"),
    ])
    func aBackgroundPlanIsRefusedOnHiddenState(driver: DriverID, sql: String) async throws {
        let main = recorded(driver)
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(driver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run(sql, on: session)
        let sent = main.statements

        // Also for a text that is refused by itself: the state is the reason
        // that ends a run of plans.
        for statement in ["SELECT * FROM t", "ANALYZE SELECT 1"] {
            await #expect(throws: SidePlanRefused.sessionState) {
                try await captureInBackground(statement, on: session, through: router)
            }
        }

        #expect(main.statements == sent)
        #expect(script.configs.isEmpty)
        await router.closeAll()
    }

    /// The statement ran under the settings of some earlier session, not
    /// under those this one has now.
    @Test func aBackgroundPlanIgnoresChangedSettings() async throws {
        let main = recorded(), side = recorded()
        let session = await PlanScript(connections: [side]).session(.postgres, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run("SET enable_seqscan = off", on: session)

        try await captureInBackground("SELECT * FROM t", on: session, through: router)

        #expect(main.statements == ["SET enable_seqscan = off"])
        #expect(side.statements == ["EXPLAIN SELECT * FROM t"])
        await router.closeAll()
    }

    @Test func aBackgroundPlanOfAPrivateDatabaseIsRefused() async throws {
        let main = recorded()
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(.sqlite, on: main, filePath: ":memory:")
        let router = router()

        await #expect(throws: SidePlanRefused.noConnection) {
            try await captureInBackground("SELECT 1", on: session, through: router)
        }

        #expect(main.calls.isEmpty)
        #expect(script.configs.isEmpty)
        await router.closeAll()
    }

    @Test(arguments: [
        (DriverID.postgres, "ANALYZE SELECT 1"), (.mysql, "SELECT * FROM (SELECT GET_LOCK('a', 1)) d"),
        (.mysql, "SELECT /*!80000 1, */ 2"),
    ])
    func aBackgroundPlanThatMayDoMoreIsRefused(driver: DriverID, statement: String) async throws {
        let main = recorded(driver)
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(driver, on: main)
        let router = router()

        await #expect(throws: SidePlanRefused.statement) {
            try await captureInBackground(statement, on: session, through: router)
        }

        #expect(main.calls.isEmpty)
        #expect(script.configs.isEmpty)
        await router.closeAll()
    }

    /// The caller must not go on to the next statement.
    @Test(arguments: ["SELECT 1", "SELECT * FROM t FOR UPDATE"])
    func aClosedRouterEndsABackgroundPlan(statement: String) async throws {
        let main = recorded(.mysql)
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(.mysql, on: main)
        let router = router()
        await router.closeAll()

        await #expect(throws: CancellationError.self) {
            try await captureInBackground(statement, on: session, through: router)
        }

        #expect(main.calls.isEmpty)
        #expect(script.configs.isEmpty)
    }

    /// SQL Server's plans go to the other connection as well, and a session
    /// that cannot name its database has none.
    @Test func aBackgroundPlanOfSQLServerIsMadeOnTheOtherConnectionOrRefused() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript(connections: [SwitchedPlanConnection(database: "master")])
        let session = await script.session(.sqlserver, on: main)
        let router = router()
        try await captureInBackground("SELECT 1", on: session, through: router)
        #expect(main.batches.isEmpty)
        #expect(script.connections[0].batches.contains("SELECT 1"))
        await router.closeAll()

        let unnamed = SwitchedPlanConnection(database: nil)
        let other = await PlanScript().session(.sqlserver, on: unnamed)
        await #expect(throws: SidePlanRefused.noConnection) {
            try await captureInBackground("SELECT 1", on: other, through: self.router())
        }
        #expect(unnamed.batches.isEmpty)

        let held = SwitchedPlanConnection(database: "shop")
        let holding = await PlanScript().session(.sqlserver, on: held)
        defer { SessionStateTracker.shared.forget(sessionID: holding.id) }
        try await run("CREATE TABLE #t (id INT)", on: holding)
        await #expect(throws: SidePlanRefused.sessionState) {
            try await captureInBackground("SELECT 1", on: holding, through: self.router())
        }
        #expect(held.batches == ["CREATE TABLE #t (id INT)"])
    }
}

/// Lets a scripted connection report the transaction that a server would.
private actor ReportedTransaction {
    private var connection: SwitchedPlanConnection?

    func speaks(for connection: SwitchedPlanConnection) { self.connection = connection }

    func hears(_ sql: String) {
        if sql.hasPrefix("BEGIN") { connection?.reportTransactionState(.open) }
        if sql.hasPrefix("COMMIT") { connection?.reportTransactionState(.none) }
    }
}
