@testable import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

/// Query Analyzer end-to-end: runs real EXPLAIN
/// against an in-process SQLite database and confirms the full-scan signal flips
/// once a covering index exists. Deterministic — no Docker.
@Suite("Plan harvester on SQLite")
struct PlanHarvesterTests {
    private func makeSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-plan-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: path))
        try await drain("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)", on: session)
        try await drain("INSERT INTO users (id, email) VALUES (1, 'a'), (2, 'b')", on: session)
        return session
    }

    private func drain(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    @Test func flagsFullScanUntilIndexed() async throws {
        let session = try await makeSession()
        defer { Task { await session.connection.close() } }
        let router = PlanRouter.unhurried()

        let query = "SELECT * FROM users WHERE email = 'a'"

        // No index on email → EXPLAIN QUERY PLAN reports a full scan.
        let before = await PlanHarvester.analyze(
            statements: [query], session: session, through: router
        ) { .run }.insights
        let scan = before.first { $0.id == "query.full_scan.users" }
        #expect(scan?.severity == .warning)
        #expect(scan?.category == .query)

        // Add the index → the same query now rides it, so no finding.
        try await drain("CREATE INDEX idx_users_email ON users (email)", on: session)
        let after = await PlanHarvester.analyze(
            statements: [query], session: session, through: router
        ) { .run }.insights
        #expect(after.first { $0.id == "query.full_scan.users" } == nil)
        await router.closeAll()
    }

    @Test func skipsNonSelectWorkload() async throws {
        let session = try await makeSession()
        defer { Task { await session.connection.close() } }

        let result = await PlanHarvester.analyze(
            statements: ["INSERT INTO users (id, email) VALUES (3, 'c')"], session: session, through: PlanRouter.unhurried()
        ) { .run }
        #expect(result.insights.isEmpty && result.skipped == nil && result.queries == 0 && result.queriesRead == 0)
    }

    /// A session on a connection that records what it is sent, and the
    /// connections its plans can be made on, so a test sees every probe the
    /// harvester sends and where.
    private struct Recorded {
        let session: Session
        let main = RecordedConnection(matching: .contains)
        let side: RecordedConnection
        let plans: SidePlanConnections

        init(
            _ driver: DriverID = .postgres, dialect: any SQLDialect = TestSQLDialect(), explain: Bool = true,
            replies: [RecordedConnection.Reply] = [], hasSide: Bool = true
        ) {
            let name = UUID().uuidString
            side = RecordedConnection(matching: .contains, replies: replies)
            plans = SidePlanConnections(name: name, side: hasSide ? side : nil)
            session = Session(
                id: UUID(), profileID: UUID(), isProduction: false,
                config: ConnectionConfig(driver: driver, name: name),
                connection: main, capabilities: Capabilities(explain: explain), dialect: dialect,
                driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
            )
        }

        func harvest(
            _ statements: [String], shouldProbe: @Sendable () async -> ProbeDecision = { .run }
        ) async -> PlanHarvestResult {
            await PlanHarvester.analyze(
                statements: statements, session: session, through: plans.router, shouldProbe: shouldProbe
            )
        }
    }

    /// A probe on the user's connection waits for their statement, takes the
    /// Stop meant for it, and on PostgreSQL aborts their transaction when it
    /// fails.
    @Test func neverUsesSessionConnection() async throws {
        let recorded = Recorded()

        let result = await recorded.harvest(["SELECT * FROM a"])

        #expect(recorded.main.calls.isEmpty)
        #expect(recorded.side.statements == ["EXPLAIN SELECT * FROM a"])
        #expect(result.skipped == nil)
        await recorded.plans.router.closeAll()
    }

    /// Each further try would be another login where the pool forgets one
    /// that failed, as the one that plans a locking read on MySQL does. The
    /// read-only pool remembers it.
    @Test(arguments: [(DriverID.postgres, ""), (.mysql, " FOR UPDATE")])
    func stopsWhenNoSideConnectionOpens(driver: DriverID, suffix: String) async throws {
        let recorded = Recorded(driver, hasSide: false)

        let result = await recorded.harvest(["a", "b", "c"].map { "SELECT * FROM \($0)\(suffix)" })

        #expect(result.skipped == .sideConnectionUnavailable)
        #expect(recorded.plans.connects == 1)
        #expect(recorded.main.calls.isEmpty)
        await recorded.plans.router.closeAll()
    }

    /// The window closed. A result that reads as complete would be stored as
    /// the day's digest.
    @Test func stopsWhenTheRouterIsClosed() async throws {
        let recorded = Recorded()
        await recorded.plans.router.closeAll()

        let result = await recorded.harvest(["SELECT * FROM a", "SELECT * FROM b"])

        #expect(result.skipped == .sideConnectionUnavailable)
        #expect(recorded.plans.connects == 0)
        #expect(recorded.main.calls.isEmpty)
    }

    /// A transaction opened between the policy's answer and the probe.
    @Test func stopsOnStateThePolicyDidNotSee() async throws {
        let recorded = Recorded()
        defer { SessionStateTracker.shared.forget(sessionID: recorded.session.id) }
        SessionStateTracker.shared.recordSucceeded("BEGIN", sessionID: recorded.session.id)

        let result = await recorded.harvest(["SELECT * FROM a", "SELECT * FROM b"])

        #expect(result.skipped == .sessionHoldsHiddenState)
        #expect(recorded.plans.connects == 0)
        #expect(recorded.main.calls.isEmpty)
        await recorded.plans.router.closeAll()
    }

    /// A statement on a table that is gone, or one whose plan took too long,
    /// which a driver reports as cancelled.
    @Test(arguments: [DriverError.queryFailed(message: "no such table", code: nil), .cancelled])
    func aStatementTheServerRefusesDoesNotEndTheHarvest(refusal: DriverError) async throws {
        let recorded = Recorded(replies: [
            .fails("gone", with: refusal),
            .rows(
                "EXPLAIN", columns: ["QUERY PLAN"],
                rows: [[.text("Seq Scan on b  (cost=0.00..1.00 rows=1 width=4)")], [.text("  Filter: (x = 1)")]]
            ),
        ])

        let result = await recorded.harvest(["SELECT * FROM gone", "SELECT * FROM b WHERE x = 1"])

        #expect(recorded.side.statements == ["EXPLAIN SELECT * FROM gone", "EXPLAIN SELECT * FROM b WHERE x = 1"])
        #expect(result.skipped == nil)
        #expect(result.insights.contains { $0.id == "query.full_scan.b" })
        #expect(recorded.main.calls.isEmpty)
        await recorded.plans.router.closeAll()
    }

    /// The Processes view's own statements, which older versions recorded in
    /// the history.
    @Test func skipsProcessListAndKillStatements() async throws {
        let engines: [(DriverID, any SQLDialect)] = [
            (.postgres, PostgresDialect()), (.mysql, MySQLDialect()), (.sqlserver, SQLServerDialect()),
        ]
        for (driver, dialect) in engines {
            let recorded = Recorded(driver, dialect: dialect)
            let list = try #require(dialect.processListSQL())
            let kill = try #require(dialect.killSessionSQL(id: "42"))

            _ = await recorded.harvest([list, kill] + [dialect.activity?.current?.sql].compactMap(\.self))

            #expect(recorded.main.calls.isEmpty, "\(driver)")
            #expect(recorded.side.calls.isEmpty, "\(driver)")
            #expect(recorded.plans.connects == 0, "\(driver)")
            await recorded.plans.router.closeAll()
        }
    }

    @Test func rechecksPolicyBeforeEachProbe() async throws {
        let recorded = Recorded()
        let asked = Counter()

        // The user opens a transaction after the first probe.
        let result = await recorded.harvest(["SELECT * FROM a", "SELECT * FROM b", "SELECT * FROM c"]) {
            asked.increment() == 1 ? .run : .skip(.sessionHoldsHiddenState)
        }

        #expect(asked.value == 2)
        #expect(recorded.side.statements == ["EXPLAIN SELECT * FROM a"])
        #expect(recorded.main.calls.isEmpty)
        #expect(result.skipped == .sessionHoldsHiddenState)
        await recorded.plans.router.closeAll()
    }

    /// A probe is sent without anyone asking for it, so a text whose EXPLAIN
    /// would do more than plan, such as one with a second statement, is
    /// left out.
    @Test func sendsNoProbeThatWouldRunAWrite() async throws {
        let recorded = Recorded()

        _ = await recorded.harvest(["SELECT 1; UPDATE a SET x = 1", "SELECT 1 DELETE FROM a", "SELECT * FROM b"])

        #expect(recorded.side.statements == ["EXPLAIN SELECT * FROM b"])
        #expect(recorded.main.calls.isEmpty)
        await recorded.plans.router.closeAll()
    }

    @Test func skipsSessionWithoutExplainCapability() async throws {
        let recorded = Recorded(explain: false)

        let result = await recorded.harvest(["SELECT * FROM a"])

        #expect(recorded.main.calls.isEmpty)
        #expect(recorded.plans.connects == 0)
        #expect(result.skipped == .planUnsupported)
        #expect(result.insights.isEmpty)
        await recorded.plans.router.closeAll()
    }
}

/// Counts calls from the harvester's `@Sendable` policy closure.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    /// The count after this call.
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
