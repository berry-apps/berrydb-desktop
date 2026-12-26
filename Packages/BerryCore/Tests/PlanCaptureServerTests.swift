import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

private let explainServers = TestServer.postgresFamily + TestServer.mysqlFamily

/// Plans of the servers that answer an `EXPLAIN`, asked for the way the app
/// does.
@Suite("Query plans on servers with EXPLAIN", .serialized, .enabled(if: !explainServers.isEmpty))
struct PlanCaptureServerTests {
    private func withSession(on server: TestServer, _ body: (Session, _ table: String) async throws -> Void) async throws {
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let driver: any DatabaseDriver.Type = isPostgres ? PostgresDriver.self : MySQLDriver.self
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_plan_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            try await rows("CREATE TABLE \(table) (id INT PRIMARY KEY)", on: session)
            try await rows("INSERT INTO \(table) VALUES (1)", on: session)
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await rows("ROLLBACK", on: session)
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func plan(_ sql: String, on session: Session) async throws -> RawPlan {
        try await QueryService.capturePlan(QueryService.planSteps(for: sql, on: session), on: session)
    }

    @Test(arguments: explainServers)
    func aPlanRunsNothing(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            for sql in ["SELECT * FROM \(table)", "DELETE FROM \(table) WHERE id = 1"] {
                let plan = try await plan(sql, on: session)
                #expect(!plan.rows.isEmpty, "\(sql)")
                #expect(!plan.columns.isEmpty, "\(sql)")
            }
            #expect(try await rows("SELECT id FROM \(table)", on: session).count == 1)
        }
    }

    /// The structured plan runs nothing either, also when the text begins with
    /// an ANALYZE, which PostgreSQL refuses behind a list of options.
    @Test(arguments: TestServer.postgresFamily)
    func aStructuredPlanRunsNothing(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            func capture(_ sql: String) async throws -> RawPlan {
                try await QueryService.capturePlan(
                    QueryService.planSteps(for: sql, detail: .structured, on: session), on: session
                )
            }
            for sql in ["SELECT * FROM \(table)", "DELETE FROM \(table)", "UPDATE \(table) SET id = 2"] {
                let plan = try await capture(sql)
                #expect(plan.rows.count == 1, "\(sql)")
                #expect(plan.rows.first?.first?.displayString?.contains("Node Type") == true, "\(sql)")
            }
            for sql in ["ANALYZE DELETE FROM \(table)", "(ANALYZE) DELETE FROM \(table)"] {
                await #expect(throws: (any Error).self, "\(sql)") { _ = try await capture(sql) }
            }
            #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
        }
    }

    /// The same plans, on a connection apart from the user's. MySQL and
    /// MariaDB plan a write on another one than a read.
    @Test(arguments: explainServers)
    func aPlanOnItsOwnConnectionRunsNothing(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            let router = PlanRouter()
            var failure: (any Error)?
            do {
                for sql in [
                    "SELECT * FROM \(table)", "DELETE FROM \(table) WHERE id = 1", "UPDATE \(table) SET id = 2",
                    "INSERT INTO \(table) VALUES (3)", "SELECT * FROM \(table) FOR UPDATE",
                    "SELECT * FROM (SELECT * FROM \(table) FOR UPDATE) d",
                ] {
                    let steps = try QueryService.planSteps(for: sql, on: session)
                    #expect(try router.place(for: steps, on: session) != .ownConnection, "\(sql)")
                    let plan = try await router.capture(steps, on: session)
                    let own = try await QueryService.capturePlan(steps, on: session)
                    #expect(!plan.rows.isEmpty, "\(sql)")
                    #expect(plan.columns.map(\.name) == own.columns.map(\.name), "\(sql)")
                    let background = try await router.captureInBackground(steps, on: session)
                    #expect(background.columns.map(\.name) == own.columns.map(\.name), "\(sql)")
                }
                let pools = await (router.readOnly.cachedSessionCount, router.plain.cachedSessionCount)
                #expect(pools == (1, session.config.driver == .mysql ? 1 : 0))
                #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
            } catch {
                failure = error
            }
            await router.closeAll()
            if let failure { throw failure }
        }
    }

    /// The servers plan none of these writes in read-only mode, and plan the
    /// query in place of each.
    @Test(arguments: TestServer.mysqlFamily)
    func theQueryOfAWriteIsPlannedInReadOnlyMode(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            try await rows("ALTER TABLE \(table) PARTITION BY HASH (id) PARTITIONS 2", on: session)
            var config = session.config
            config.isReadOnly = true
            let manager = ConnectionManager()
            let mode = try await manager.open(config)
            let router = PlanRouter()
            var failure: (any Error)?
            do {
                for sql in [
                    "UPDATE \(table) SET id = 2 WHERE id = 1", "UPDATE \(table) SET id = (SELECT 5) ORDER BY id LIMIT 1",
                    "UPDATE \(table) a JOIN \(table) b USING (id) SET a.id = 2", "DELETE FROM \(table)",
                    "DELETE a FROM \(table) a JOIN \(table) b USING (id)", "INSERT INTO \(table) SELECT id + 1 FROM \(table)",
                    "SELECT * FROM \(table) FOR UPDATE", "DELETE FROM \(table) AS a PARTITION (p0) WHERE a.id > 0",
                ] {
                    let read = try #require(try QueryService.readToPlan(insteadOf: sql, on: mode), "\(sql)")
                    let steps = try QueryService.planSteps(for: read.sql, detail: .structured, on: mode)
                    let plan = try await router.capture(steps, on: mode)
                    #expect(!plan.rows.isEmpty, "\(sql)")
                    let own = try await QueryService.capturePlan(steps, on: mode)
                    #expect(!own.rows.isEmpty, "\(sql)")
                }
                #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
            } catch {
                failure = error
            }
            await router.closeAll()
            await manager.close(mode.id)
            SessionStateTracker.shared.forget(sessionID: mode.id)
            if let failure { throw failure }
        }
    }

    /// The plan stored with a saved run is a forecast that can be read again.
    /// A connection that cannot write plans no write.
    @Test(arguments: TestServer.mysqlFamily)
    func asidePlansReadsAndWrites(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            let router = PlanRouter()
            var failure: (any Error)?
            do {
                let isMariaDB = try await rows("SELECT VERSION()", on: session)
                    .first?.first?.displayString?.contains("MariaDB") == true
                let (plan, kind) = try await router.captureAside(
                    of: "SELECT * FROM \(table)", rowLimit: 5, mayMeasure: true, on: session
                )
                #expect(kind == .estimated && plan.format == .mysqlJSON)
                let version = await router.serverVersion(of: session)
                #expect(version?.contains("MariaDB") == isMariaDB)
                let engine = try #require(KeptPlan.Engine(.mysql, version: version))
                let kept = KeptPlan(plan, engine: engine, statement: "SELECT * FROM \(table)", serverVersion: version)
                #expect(try kept.read().graph.steps.contains { $0.object?.name == table })

                for write in [
                    "INSERT INTO \(table) VALUES (3)", "UPDATE \(table) SET id = 2", "DELETE FROM \(table)",
                    "SELECT * FROM \(table) FOR UPDATE",
                ] {
                    await #expect(throws: SidePlanRefused.statement, "\(write)") {
                        _ = try await router.captureAside(of: write, rowLimit: nil, mayMeasure: true, on: session)
                    }
                }
                #expect(await router.plain.cachedSessionCount == 0)
                #expect(try await rows("SELECT id FROM \(table)", on: session) == [[.int(1)]])
            } catch {
                failure = error
            }
            await router.closeAll()
            if let failure { throw failure }
        }
    }

    /// The plan of a write gives up on a table that another session locked,
    /// long before the server's own limit of a year or a day.
    @Test(arguments: TestServer.mysqlFamily)
    func aPlanOfAWriteWaitsFiveSecondsForALock(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            let other = try await MySQLDriver().connect(session.config)
            let router = PlanRouter()
            var failure: (any Error)?
            do {
                for try await _ in other.execute("LOCK TABLES \(table) WRITE") {}
                let steps = try QueryService.planSteps(for: "DELETE FROM \(table)", on: session)
                let clock = ContinuousClock()
                let began = clock.now
                await #expect(throws: DriverError.self) {
                    try await within(.seconds(60)) { try await router.capture(steps, on: session) }
                }
                #expect(clock.now - began < .seconds(10))
                for try await _ in other.execute("UNLOCK TABLES") {}
                #expect(try await !router.capture(steps, on: session).rows.isEmpty)
            } catch {
                failure = error
            }
            await router.closeAll()
            await other.close()
            if let failure { throw failure }
        }
    }

    /// The failed plan takes nothing of the user's transaction with it.
    @Test(arguments: explainServers)
    func aPlanThatFailsLeavesTheOpenTransaction(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            try await rows("BEGIN", on: session)
            try await rows("INSERT INTO \(table) VALUES (2)", on: session)
            await #expect(throws: DriverError.self) { try await plan("SELECT * FROM berry_missing", on: session) }
            #expect(try await !plan("SELECT * FROM \(table)", on: session).rows.isEmpty)
            try await rows("COMMIT", on: session)
            #expect(try await rows("SELECT id FROM \(table)", on: session).count == 2)
        }
    }

    /// The text looks like a read, and the function it calls writes. The
    /// server refuses that on the read-only connection.
    @Test(arguments: TestServer.postgresFamily)
    func aMeasuredPlanCannotWrite(server: TestServer) async throws {
        try await withSession(on: server) { session, table in
            try await rows(
                """
                CREATE FUNCTION \(table)_clear() RETURNS int LANGUAGE sql AS 'DELETE FROM \(table); SELECT 1'
                """, on: session
            )
            let pool = ReadOnlyConnections()
            var failure: (any Error)?
            do {
                let lease = try await pool.lease(for: session)
                let connection = lease.connection
                let runner: QueryService.StatementRunner = { connection.executeReadOnly($0, timeout: .seconds(10)) }
                let measured = try await QueryService.capturePlan(
                    QueryService.planSteps(for: "SELECT * FROM \(table)", kind: .actual, on: session), on: session,
                    via: runner
                )
                #expect(measured.rows.contains { $0.first?.displayString?.contains("actual time") == true })
                await #expect(throws: DriverError.self) {
                    try await QueryService.capturePlan(
                        QueryService.planSteps(for: "SELECT \(table)_clear()", kind: .actual, on: session), on: session,
                        via: runner
                    )
                }
                await lease.finish(failed: true)
            } catch {
                failure = error
            }
            await pool.close(sessionID: session.id)
            #expect(try await rows("SELECT id FROM \(table)", on: session).count == 1)
            try await rows("DROP FUNCTION \(table)_clear()", on: session)
            if let failure { throw failure }
        }
    }
}
