import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Which connection a plan is made on, and that the session's own one is
/// left alone, on connections that record what they are sent.
@Suite("Plan router", .timeLimit(.minutes(5)))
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

    /// The structured form is sent where the text is, and takes nothing that
    /// can run the statement: only what the user's text begins with can.
    @Test func aStructuredPlanIsMadeOnTheReadOnlyConnection() async throws {
        let main = recorded(), side = recorded()
        let script = PlanScript(connections: [side])
        let session = await script.session(.postgres, on: main)
        let router = router()

        let steps = try QueryService.planSteps(for: "DELETE FROM t", detail: .structured, on: session)
        #expect(steps.format == .postgresJSON)
        #expect(!PlanRouter.mayRunStatement(steps.plan, driver: .postgres))
        let plan = try await router.capture(steps, on: session)

        #expect(plan.format == .postgresJSON)
        #expect(main.statements.isEmpty)
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly])
        #expect(side.statements.last == "EXPLAIN (VERBOSE, FORMAT JSON) DELETE FROM t")
        await router.closeAll()

        for text in ["ANALYZE DELETE FROM t", #"("analyze") DELETE FROM t"#] {
            let steps = try QueryService.planSteps(for: text, detail: .structured, on: session)
            #expect(PlanRouter.mayRunStatement(steps.plan, driver: .postgres), "\(text)")
        }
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

    /// The JSON form has no plan of some statements, whatever they begin
    /// with, and the server says so in the document.
    @Test(arguments: ["-- old ones\nUPDATE t SET a = 1", "WITH d AS (SELECT 1) DELETE FROM t"])
    func aDocumentWithoutAPlanIsAskedForAgainAsATable(statement: String) async throws {
        let empty = #"{"query_plan": {"operation": "<not executable by iterator executor>"}, "query_type": "update"}"#
        let side = RecordedConnection(matching: .contains, replies: [
            .rows("FORMAT=JSON", columns: ["EXPLAIN"], rows: [[.text(empty)]]),
            .rows("FORMAT=TRADITIONAL", columns: ["id", "select_type"], rows: [[.int(1), .text("UPDATE")]]),
        ])
        let session = await PlanScript(connections: [side]).session(.mysql, on: recorded(.mysql))
        let router = router()

        let steps = try QueryService.planSteps(for: statement, detail: .structured, on: session)
        let plan = try await router.capture(steps, on: session)

        #expect(plan.columns.map(\.name) == ["id", "select_type"] && plan.format == .mysqlJSON)
        #expect(side.statements.suffix(2) == ["EXPLAIN FORMAT=JSON \(statement)", "EXPLAIN FORMAT=TRADITIONAL \(statement)"])
        #expect(!PlanReader.isPlan(
            [ColumnMeta(name: "EXPLAIN", declaredType: "")], [[.text(empty)]], of: steps.plan, driver: .mysql
        ))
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
            "SELECT CONCAT(REPLACE(a, 'x', 'y')) FROM t", "SELECT REPLACE(a, 'x', 'y') FROM t", "TABLE t",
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

    // MARK: Plans the assistant asks for

    @Test(arguments: [(DriverID.postgres, "BEGIN"), (.mysql, "SET autocommit = 0")])
    func theAssistantsPlanIsMadeBesideAnOpenTransaction(driver: DriverID, sql: String) async throws {
        let main = recorded(driver), side = recorded(driver)
        let session = await PlanScript(connections: [side]).session(driver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run(sql, on: session)
        let steps = try QueryService.planSteps(for: "SELECT * FROM t", on: session)

        #expect(try !router.assistantUsesOwnConnection(for: steps, on: session))
        _ = try await router.captureForAssistant(steps, on: session)

        #expect(main.statements == [sql])
        #expect(side.statements.last == "EXPLAIN SELECT * FROM t")
        await router.closeAll()
    }

    @Test(arguments: [
        (DriverID.postgres, ["CREATE TEMP TABLE t (id INT)"], SidePlanRefused.sessionState),
        (.postgres, ["BEGIN", "SET search_path = app"], .sessionState),
        (.postgres, ["SET enable_seqscan = off"], .sessionState), (.mysql, ["USE shop"], .sessionState),
        (.mysql, ["SET NAMES latin1"], .sessionState), (.mysql, ["SET NAMES utf8mb4", "SET sql_mode = ''"], .sessionState),
        (.mysql, ["/*!80000 SET NAMES utf8mb4 */"], .sessionState),
        (.sqlite, [], .noConnection),
    ])
    func theAssistantsPlanIsRefusedWhereAnotherConnectionReadsDifferently(
        driver: DriverID, held: [String], refusal: SidePlanRefused
    ) async throws {
        let main = recorded(driver)
        let script = PlanScript(connections: [recorded(driver)])
        let session = await script.session(driver, on: main, filePath: ":memory:")
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        for sql in held { try await run(sql, on: session) }
        let steps = try QueryService.planSteps(for: "SELECT * FROM t", on: session)

        #expect(throws: refusal) { try router.assistantUsesOwnConnection(for: steps, on: session) }
        await #expect(throws: refusal) { try await router.captureForAssistant(steps, on: session) }

        #expect(!main.statements.contains { $0.contains("EXPLAIN") })
        #expect(script.configs.isEmpty)
    }

    /// `USE` on the session's connection, which then says where it is.
    private func use(_ database: String, on session: Session) async throws {
        try await run("USE \(database)", on: session)
        (session.connection as? RecordedConnection)?.announceDatabase(database)
    }

    @Test func theAssistantsPlanIsMadeInTheDatabaseTheSessionChose() async throws {
        let main = recorded(.mysql), first = recorded(.mysql), second = recorded(.mysql), writes = recorded(.mysql)
        let script = PlanScript(connections: [first, second, writes])
        let session = await script.session(.mysql, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        func plan(_ statement: String) async throws {
            _ = try await router.captureForAssistant(QueryService.planSteps(for: statement, on: session), on: session)
        }

        try await use("shop", on: session)
        try await plan("SELECT * FROM t")
        try await use("archive", on: session)
        try await plan("SELECT * FROM t")
        // The read-only connection is opened where it is to read, and the
        // other one is moved.
        #expect(script.configs.map(\.database) == ["shop", "archive"])
        try await plan("DELETE FROM t")
        try await use("shop", on: session)
        try await plan("DELETE FROM t")
        try await plan("SELECT 2 FROM t")

        #expect(script.configs.map(\.database) == ["shop", "archive", nil])
        #expect(first.statements == ["EXPLAIN SELECT * FROM t", "EXPLAIN SELECT 2 FROM t"])
        #expect(second.statements == ["EXPLAIN SELECT * FROM t"])
        #expect(writes.statements.filter { !$0.hasPrefix("SET") }
            == ["USE archive", "EXPLAIN DELETE FROM t", "USE shop", "EXPLAIN DELETE FROM t"])
        #expect(!main.statements.contains { $0.contains("EXPLAIN") })
        await router.closeAll()
    }

    /// More than the database is lost to another connection.
    @Test(arguments: [
        "CREATE TEMPORARY TABLE x (id INT)", "PREPARE s FROM 'SELECT 1'", "LOCK TABLES t READ", "SET sql_mode = ''",
        "EXECUTE IMMEDIATE 'CREATE TEMPORARY TABLE x (id INT)'",
    ])
    func aChosenDatabaseDoesNotHideWhatElseTheSessionHolds(held: String) async throws {
        let session = await PlanScript(connections: [recorded(.mysql)]).session(.mysql, on: recorded(.mysql))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run(held, on: session)
        try await use("shop", on: session)
        let steps = try QueryService.planSteps(for: "SELECT * FROM t", on: session)

        await #expect(throws: SidePlanRefused.sessionState) { try await router.captureForAssistant(steps, on: session) }
    }

    /// A statement bound to one database is not planned in another.
    @Test func aStatementBoundToAnotherDatabaseIsNotPlanned() async throws {
        let session = await PlanScript(connections: [recorded(.mysql)]).session(.mysql, on: recorded(.mysql))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await use("shop", on: session)
        let steps = try QueryService.planSteps(for: "SELECT * FROM t", on: session)

        await #expect(throws: SidePlanRefused.noConnection) {
            try await router.captureForAssistant(steps, on: session.requiring(database: "archive"))
        }
        _ = try await router.captureForAssistant(steps, on: session.requiring(database: "shop"))
        await router.closeAll()
    }

    /// The same statement makes the other connection read literals as the
    /// session does, also on a server whose default is another character set.
    @Test(arguments: [
        ("set names utf8mb4", "SET NAMES utf8mb4"),
        ("SET NAMES 'utf8mb4' COLLATE 'utf8mb4_bin'", "SET NAMES utf8mb4 COLLATE utf8mb4_bin"),
    ])
    func theAssistantsPlanTakesOverTheCharacterSet(typed: String, names: String) async throws {
        let reads = recorded(.mysql), writes = recorded(.mysql)
        let session = await PlanScript(connections: [reads, writes]).session(.mysql, on: recorded(.mysql))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let router = router()
        try await run(typed, on: session)
        for statement in ["SELECT * FROM t", "DELETE FROM t"] {
            _ = try await router.captureForAssistant(QueryService.planSteps(for: statement, on: session), on: session)
        }

        #expect(reads.calls.map(\.entryPoint) == [.execute, .prepareReadOnly, .executeReadOnly])
        #expect(reads.statements == [names, "EXPLAIN SELECT * FROM t"])
        #expect(writes.statements.suffix(2) == [names, "EXPLAIN DELETE FROM t"])
        await router.closeAll()
    }

    /// Only the assistant's plan follows the session. The others go to its
    /// own connection, or are not made.
    @Test func otherPlansStillStayAwayFromAChangedSession() async throws {
        for change in ["USE shop", "SET NAMES utf8mb4"] {
            let main = recorded(.mysql)
            let session = await PlanScript(connections: []).session(.mysql, on: main)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }
            try await run(change, on: session)
            main.announceDatabase("shop")
            #expect(try place("SELECT * FROM t", on: session) == .ownConnection)
            await #expect(throws: SidePlanRefused.sessionState) {
                try await router().captureAside(of: "SELECT * FROM t", rowLimit: nil, mayMeasure: false, on: session)
            }
        }
    }

    @Test func theAssistantsPlanIsRefusedWhenNoOtherConnectionOpens() async throws {
        for statement in ["SELECT 1", "DELETE FROM t"] {
            let main = recorded(.mysql)
            let session = await PlanScript(connections: []).session(.mysql, on: main)
            let router = router()
            let steps = try QueryService.planSteps(for: statement, on: session)

            await #expect(throws: SidePlanRefused.noConnection) {
                try await router.captureForAssistant(steps, on: session)
            }
            #expect(main.statements.isEmpty)
            await router.closeAll()
        }
    }

    /// The database is not known, so the other connection cannot go there.
    @Test func theAssistantsPlanKeepsTheFallbackOfSQLServer() async throws {
        let main = SwitchedPlanConnection()
        let session = await PlanScript().session(.sqlserver, on: main)
        let router = router()
        let steps = try QueryService.planSteps(for: "SELECT 1", on: session)

        #expect(try router.assistantUsesOwnConnection(for: steps, on: session))
        _ = try await router.captureForAssistant(steps, on: session)

        #expect(main.batches == [Self.on, "SELECT 1", Self.off])
        await router.closeAll()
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

    /// A connection of the other pool can have been opened before the mode was
    /// turned on.
    @Test func inReadOnlyModeNoPlanGoesToTheConnectionThatCanWrite() async throws {
        let session = await PlanScript(connections: []).session(.mysql, on: recorded(.mysql))
        let locking = "SELECT * FROM t FOR UPDATE"
        #expect(try place(locking, on: session) == .side(.plain(database: nil)))
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        #expect(try place(locking, on: session) == .side(.readOnly))
    }

    /// The session connected before its mode was turned on, and no other
    /// connection can be opened.
    @Test func aQueryInPlaceOfAWriteIsNotSentWhereTheServerWouldWrite() async throws {
        let main = recorded(.mysql)
        let session = await PlanScript(connections: []).session(.mysql, on: main)
        session.tightenProtection(by: ConnectionProtection(isReadOnly: true))
        let plans = router()
        var asked = try QueryService.planSteps(for: "SELECT * FROM t", on: session)
        asked.needsReadOnlyConnection = true
        let steps = asked

        await #expect(throws: PlanRequestRefused.needsReconnect) {
            _ = try await plans.capture(steps, on: session)
        }

        #expect(!main.statements.contains { $0.hasPrefix("EXPLAIN") })
        await plans.closeAll()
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

/// The plan stored with a saved run, which is measured where the server
/// itself keeps the connection from writing and never made on the session's.
@Suite("Plan of a saved run", .timeLimit(.minutes(5)))
struct PlanAsideTests {
    private static let analyze = "EXPLAIN (ANALYZE, VERBOSE, BUFFERS, SETTINGS, FORMAT JSON)"
    private static let estimate = "EXPLAIN (VERBOSE, FORMAT JSON)"

    private func router() -> PlanRouter {
        PlanRouter(
            readOnly: ReadOnlyConnections(
                purpose: .plan, driverType: { _ in PlanScriptedDriver.self }, clock: ManualTime().clock
            ),
            plain: PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        )
    }

    private func recorded(_ replies: [RecordedConnection.Reply] = []) -> RecordedConnection {
        RecordedConnection(
            matching: .contains,
            replies: replies + [.rows("EXPLAIN", columns: ["plan"], rows: [[.text("Seq Scan")]])]
        )
    }

    private func isUntouched(_ connection: RecordedConnection) -> Bool {
        guard connection.calls.isEmpty else { return false }
        return connection.serverTransactionStateReads + connection.transactionStateProbes == 0
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    /// MySQL measures only as text there, which cannot be compared.
    @Test(arguments: [(DriverID.postgres, analyze, PlanKind.actual), (.mysql, "EXPLAIN FORMAT=JSON", .estimated)])
    func asideMeasuresAReadOnTheReadOnlyConnection(driver: DriverID, prefix: String, expected: PlanKind) async throws {
        let main = recorded(), side = recorded()
        let script = PlanScript(connections: [side])
        let session = await script.session(driver, on: main)
        let router = router()

        let (plan, kind) = try await router.captureAside(
            of: "SELECT * FROM t", rowLimit: nil, mayMeasure: true, on: session
        )

        #expect(kind == expected)
        #expect(plan.rows == [[.text("Seq Scan")]])
        #expect(isUntouched(main))
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly])
        #expect(side.statements == ["\(prefix) SELECT * FROM t"])
        #expect(side.calls.last?.timeout == PlanRouter.asideTimeout)
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    @Test(arguments: [(DriverID.postgres, estimate), (.sqlite, "EXPLAIN QUERY PLAN")])
    func asideEstimatesAWrite(driver: DriverID, prefix: String) async throws {
        let main = recorded(), side = recorded()
        let session = await PlanScript(connections: [side]).session(driver, on: main, filePath: "/data/shop.sqlite")
        let router = router()

        let (_, kind) = try await router.captureAside(
            of: "UPDATE t SET a = 1", rowLimit: 500, mayMeasure: true, on: session
        )

        #expect(kind == .estimated)
        #expect(isUntouched(main))
        #expect(side.statements == ["\(prefix) UPDATE t SET a = 1"])
        await router.closeAll()
    }

    @Test(arguments: [DriverID.postgres, .mysql, .sqlite])
    func theServerVersionIsReadOnceBesideTheSession(driver: DriverID) async throws {
        let main = recorded()
        let side = recorded([
            .rows("version", columns: ["v"], rows: [[.text("16.4")]]), .rows("VERSION", columns: ["v"], rows: [[.text("16.4")]]),
        ])
        let session = await PlanScript(connections: [side]).session(driver, on: main, filePath: "/data/shop.sqlite")
        let router = router()

        #expect(session.serverVersion.known == nil)
        #expect(await router.serverVersion(of: session) == "16.4")
        #expect(await router.serverVersion(of: session) == "16.4")

        #expect(side.statements.count == 1)
        #expect(isUntouched(main))
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    /// Only a connection that can write plans it there.
    @Test(arguments: ["UPDATE t SET a = 1", "INSERT INTO t VALUES (1)", "SELECT * FROM t FOR UPDATE"])
    func asidePlansNoWriteOnMySQL(statement: String) async throws {
        let main = recorded()
        let script = PlanScript(connections: [recorded()])
        let session = await script.session(.mysql, on: main)
        let router = router()

        await #expect(throws: SidePlanRefused.statement) {
            _ = try await router.captureAside(of: statement, rowLimit: nil, mayMeasure: true, on: session)
        }

        #expect(isUntouched(main))
        #expect(script.configs.isEmpty)
        await router.closeAll()
    }

    @Test func asideEstimatesOnProduction() async throws {
        let main = recorded(), side = recorded()
        let session = await PlanScript(connections: [side]).session(.postgres, on: main, isProduction: true)
        let router = router()

        let (_, kind) = try await router.captureAside(of: "SELECT 1", rowLimit: nil, mayMeasure: true, on: session)

        #expect(kind == .estimated)
        #expect(side.statements == ["\(Self.estimate) SELECT 1"])
        #expect(isUntouched(main))
        await router.closeAll()
    }

    /// The caller found the run too long to repeat, the text is not proven to
    /// be a read, or it takes a lock.
    @Test(arguments: [
        ("SELECT 1", false), ("SELECT nextval('s')", true), ("SELECT * FROM t FOR SHARE", true),
        ("WITH d AS (DELETE FROM t RETURNING a) SELECT * FROM d", true), ("SELECT 1 INTO u", true),
        ("TABLE t", true), ("SELECT f(a := 1)", true),
    ])
    func asideEstimatesWhatIsNotToRunAgain(statement: String, mayMeasure: Bool) async throws {
        let main = recorded(), side = recorded()
        let session = await PlanScript(connections: [side]).session(.postgres, on: main)
        let router = router()

        let (_, kind) = try await router.captureAside(
            of: statement, rowLimit: nil, mayMeasure: mayMeasure, on: session
        )

        #expect(kind == .estimated)
        #expect(side.statements == ["\(Self.estimate) \(statement)"])
        #expect(isUntouched(main))
        await router.closeAll()
    }

    /// A driver reports a measurement that took too long as cancelled.
    @Test(arguments: [DriverError.queryFailed(message: "division by zero", code: nil), .cancelled])
    func asideFallsBackToTheEstimateWhenMeasuringFails(failure: DriverError) async throws {
        let main = recorded(), side = recorded([.fails("EXPLAIN (ANALYZE", with: failure)])
        let session = await PlanScript(connections: [side]).session(.postgres, on: main)
        let router = router()

        let (plan, kind) = try await router.captureAside(of: "SELECT 1", rowLimit: nil, mayMeasure: true, on: session)

        #expect(kind == .estimated)
        #expect(plan.rows == [[.text("Seq Scan")]])
        #expect(side.statements == ["\(Self.analyze) SELECT 1", "\(Self.estimate) SELECT 1"])
        #expect(isUntouched(main))
        await router.closeAll()
    }

    @Test func aCancelledAsideAsksForNoEstimate() async throws {
        let held = HeldStatement("ANALYZE")
        let side = RecordedConnection(matching: .contains, hold: held.hold)
        let session = await PlanScript(connections: [side]).session(.postgres, on: recorded())
        let router = router()
        let capture = Task {
            try await router.captureAside(of: "SELECT 1", rowLimit: nil, mayMeasure: true, on: session).kind
        }
        try await until { side.statements.count == 1 }

        capture.cancel()

        await #expect(throws: (any Error).self) { try await capture.value }
        #expect(side.statements == ["\(Self.analyze) SELECT 1"])
        #expect(await router.readOnly.unfinishedLeases == 0)
        await router.closeAll()
    }

    /// The run had the limit, and without it the plan is one of another
    /// statement.
    @Test func asidePlansTheTextWithItsRowLimit() async throws {
        let side = recorded([.fails("ANALYZE")])
        let session = await PlanScript(connections: [side]).session(.postgres, on: recorded())
        let router = router()

        _ = try await router.captureAside(of: "SELECT * FROM t;", rowLimit: 500, mayMeasure: true, on: session)
        _ = try await router.captureAside(of: "SELECT * FROM t LIMIT 5", rowLimit: 500, mayMeasure: false, on: session)

        #expect(side.statements == [
            "\(Self.analyze) SELECT * FROM t LIMIT 500;", "\(Self.estimate) SELECT * FROM t LIMIT 500;",
            "\(Self.estimate) SELECT * FROM t LIMIT 5",
        ])
        await router.closeAll()
    }

    /// The run was made under what the session holds, a setting included, so
    /// a plan made without it is not the plan of that run.
    @Test(arguments: [
        ("BEGIN", SidePlanRefused.sessionState), ("CREATE TEMP TABLE t (id INT)", .sessionState),
        ("SET enable_seqscan = off", .sessionState), ("", .noConnection),
    ])
    func asideNeverUsesTheSessionsConnection(before: String, refusal: SidePlanRefused) async throws {
        let main = recorded()
        let script = PlanScript(connections: before.isEmpty ? [] : [recorded()])
        let session = await script.session(.postgres, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        if !before.isEmpty { try await run(before, on: session) }
        let sent = main.statements
        let router = router()

        for statement in ["SELECT 1", "DELETE FROM t"] {
            await #expect(throws: refusal) {
                _ = try await router.captureAside(of: statement, rowLimit: nil, mayMeasure: true, on: session)
            }
        }

        #expect(main.statements == sent)
        #expect(script.configs.isEmpty == !before.isEmpty)
        await router.closeAll()
    }

    /// Its plan runs nothing and is made on the connection that can write,
    /// which has no read-only one beside it.
    @Test func asidePlansAWriteOfSQLServerOnThePlanConnection() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript(connections: [SwitchedPlanConnection(database: "master")])
        let session = await script.session(.sqlserver, on: main)
        let router = router()

        let (plan, kind) = try await router.captureAside(
            of: "DELETE FROM a", rowLimit: nil, mayMeasure: true, on: session
        )

        #expect(kind == .estimated)
        #expect(plan.format == .sqlServerShowplanXML)
        #expect(main.batches.isEmpty)
        #expect(script.connections[0].batches.contains("DELETE FROM a"))
        await router.closeAll()
    }

    @Test func asideOfASQLServerSessionWithATransactionIsRefused() async throws {
        let main = SwitchedPlanConnection(database: "shop")
        let script = PlanScript()
        let session = await script.session(.sqlserver, on: main)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await run("CREATE TABLE #t (id INT)", on: session)

        await #expect(throws: SidePlanRefused.sessionState) {
            _ = try await self.router().captureAside(of: "SELECT 1", rowLimit: nil, mayMeasure: true, on: session)
        }

        #expect(main.batches == ["CREATE TABLE #t (id INT)"])
        #expect(script.configs.isEmpty)
    }

    /// The server would run the statement with nothing to keep it from
    /// writing.
    @Test func aMeasuredPlanIsRefusedOnAConnectionThatCanWrite() async throws {
        let side = recorded()
        let session = await PlanScript().session(.postgres, on: recorded())
        let steps = try QueryService.planSteps(for: "SELECT 1", kind: .actual, on: session)

        await #expect(throws: PlanRequestRefused.wouldRunTheStatement) {
            try await QueryService.capturePlan(
                steps, of: session, onSide: side, database: nil, authorization: nil, isBackground: true
            )
        }

        #expect(isUntouched(side))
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
