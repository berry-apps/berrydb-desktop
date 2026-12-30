import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The connections plans are made on, opened from a script. Several tests
/// hold a connect or a plan; the time limit turns a pool that never lets one
/// through into a failure.
@Suite("Plan connections", .timeLimit(.minutes(5)))
struct PlanConnectionsTests {
    private static let on = "SET SHOWPLAN_XML ON"
    private static let off = "SET SHOWPLAN_XML OFF"
    private static let opening = ["SET LOCK_TIMEOUT 5000", "USE master"]

    private func plan(_ statement: String, on session: Session, through pool: PlanConnections) async throws -> RawPlan {
        let steps = try QueryService.planSteps(for: statement, on: session)
        return try await pool.withLease(for: session) { connection in
            try await QueryService.capturePlan(
                steps, of: session, onSide: connection, database: nil, authorization: nil
            )
        }
    }

    // MARK: Leases

    @Test func opensOnceAndWaitsAtMostFiveSecondsForALock() async throws {
        let opened = PlanScript()
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        _ = try await plan("SELECT 1", on: session, through: pool)
        _ = try await plan("SELECT 2", on: session, through: pool)

        #expect(opened.configs.map(\.applicationName) == ["BerryDB plan"])
        #expect(opened.connections[0].batches
            == Self.opening + [Self.on, "SELECT 1", Self.off, Self.on, "SELECT 2", Self.off])
        #expect((session.connection as? SwitchedPlanConnection)?.batches == [])
        await pool.closeAll()
        #expect(opened.connections[0].isClosed)
    }

    /// Its session may still answer with plans.
    @Test func discardsConnectionWhenCleanupFails() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(failing: [Self.off]), SwitchedPlanConnection()])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        await #expect(throws: PlanCleanupFailed.self) { try await plan("SELECT 1", on: session, through: pool) }
        #expect(opened.connections[0].isClosed)
        #expect(await pool.cachedSessionCount == 0)

        _ = try await plan("SELECT 2", on: session, through: pool)
        #expect(opened.configs.count == 2)
        #expect(opened.connections[1].batches.contains("SELECT 2"))
        await pool.closeAll()
    }

    /// Any other failure leaves the connection in use.
    @Test func aStatementTheServerRefusesKeepsTheConnection() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(failing: ["FROM gone"])])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        await #expect(throws: DriverError.self) { try await plan("SELECT * FROM gone", on: session, through: pool) }
        _ = try await plan("SELECT 1", on: session, through: pool)

        #expect(opened.configs.count == 1)
        await pool.closeAll()
    }

    /// Azure SQL Database has no `USE`.
    @Test func aServerThatRefusesToLeaveTheDatabaseKeepsTheConnection() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(failing: ["USE master"])])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        _ = try await plan("SELECT 1", on: session, through: pool)
        _ = try await plan("SELECT 2", on: session, through: pool)

        #expect(opened.configs.count == 1)
        #expect(!opened.connections[0].isClosed)
        await pool.closeAll()
    }

    @Test func leaseIsExclusive() async throws {
        let held = HeldStatement("first")
        let opened = PlanScript(connections: [SwitchedPlanConnection(hold: held.hold)])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        let first = Task { try await plan("SELECT first", on: session, through: pool) }
        try await until { await pool.cachedSessionCount == 1 }
        let second = Task { try await plan("SELECT second", on: session, through: pool) }
        try await until { await pool.leasesWaiting == 1 }
        try await until { opened.connections[0].batches == Self.opening }
        held.release()
        _ = try await first.value
        _ = try await second.value

        #expect(opened.connections[0].batches
            == Self.opening + [Self.on, "SELECT first", Self.off, Self.on, "SELECT second", Self.off])
        #expect(opened.configs.count == 1)
        await pool.closeAll()
    }

    /// FreeTDS cannot end a statement that runs, so the plan of a cancelled
    /// caller can go on. The next one must not wait for it.
    @Test func aCancelledPlanDoesNotHoldUpTheNextOne() async throws {
        let server = ROGate()
        let deaf = SwitchedPlanConnection(hold: { if $0.contains("stuck") { await server.pass() } })
        let opened = PlanScript(connections: [deaf, SwitchedPlanConnection()])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        let stuck = Task { try await plan("SELECT stuck", on: session, through: pool) }
        await server.waitUntilReached()
        let waiting = Task { try await plan("SELECT waiting", on: session, through: pool) }
        try await until { await pool.leasesWaiting == 1 }
        stuck.cancel()
        _ = try await waiting.value

        #expect(opened.connections[1].batches.contains("SELECT waiting"))
        #expect(!opened.connections[0].isClosed)
        await server.open()
        await #expect(throws: (any Error).self) { try await stuck.value }
        #expect(opened.connections[0].isClosed)
        #expect(!opened.connections[1].isClosed)
        await pool.closeAll()
    }

    /// The other drivers end the statement on the server, and closing under
    /// one that still runs can stop the process in MySQLNIO.
    @Test func aCancelledPlanKeepsAConnectionThatCanEndItsStatement() async throws {
        let held = HeldStatement("DELETE FROM stuck")
        let side = RecordedConnection(matching: .contains, hold: held.hold)
        let opened = PlanScript(connections: [side])
        let session = await opened.session(.mysql)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        let stuck = Task { try await plan("DELETE FROM stuck", on: session, through: pool) }
        try await until { side.statements.contains("EXPLAIN DELETE FROM stuck") }
        stuck.cancel()
        await #expect(throws: (any Error).self) { try await stuck.value }
        held.release()
        _ = try await plan("DELETE FROM t", on: session, through: pool)

        #expect(side.statements.last == "EXPLAIN DELETE FROM t")
        #expect(opened.configs.count == 1)
        await pool.closeAll()
    }

    /// Nothing runs on it yet, and the open may never end.
    @Test func aCallerCancelledWhileTheConnectionOpensLeavesItToNobody() async throws {
        let held = HeldStatement("lock_wait_timeout")
        let slow = RecordedConnection(matching: .contains, hold: held.hold), next = RecordedConnection(matching: .contains)
        let opened = PlanScript(connections: [slow, next])
        let session = await opened.session(.mysql)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        let stuck = Task { try await plan("DELETE FROM stuck", on: session, through: pool) }
        try await until { !slow.statements.isEmpty }
        stuck.cancel()
        try await until { await pool.cachedSessionCount == 0 }
        _ = try await plan("DELETE FROM t", on: session, through: pool)

        #expect(next.statements.last == "EXPLAIN DELETE FROM t")
        held.release()
        await #expect(throws: (any Error).self) { try await stuck.value }
        #expect(!slow.statements.contains { $0.hasPrefix("EXPLAIN") })
        await pool.closeAll()
    }

    @Test func aCallerCancelledWhileItWaitsLeavesTheQueue() async throws {
        let held = HeldStatement("first")
        let opened = PlanScript(connections: [SwitchedPlanConnection(hold: held.hold)])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        let first = Task { try await plan("SELECT first", on: session, through: pool) }
        try await until { await pool.cachedSessionCount == 1 }
        let second = Task { try await plan("SELECT second", on: session, through: pool) }
        try await until { await pool.leasesWaiting == 1 }
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(await pool.leasesWaiting == 0)
        held.release()
        _ = try await first.value

        #expect(opened.configs.count == 1)
        #expect(!opened.connections[0].isClosed)
        await pool.closeAll()
    }

    @Test func aConnectionThatNoLongerAnswersIsReplaced() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(), SwitchedPlanConnection()])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        _ = try await plan("SELECT 1", on: session, through: pool)
        await opened.connections[0].close()

        _ = try await plan("SELECT 2", on: session, through: pool)

        #expect(opened.connections[1].batches == Self.opening + [Self.on, "SELECT 2", Self.off])
        await pool.closeAll()
    }

    /// It is not checked again before the lease, and still by the lease.
    @Test func aConnectionThatWasLostSinceItsLastAnswerIsReplacedByTheLease() async throws {
        let time = ManualTime()
        let opened = PlanScript(connections: [SwitchedPlanConnection(), SwitchedPlanConnection()])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(purpose: .reading, now: { time.now }, driverType: { _ in PlanScriptedDriver.self })
        try await pool.prepare(for: session)
        await opened.connections[0].close()

        try await pool.prepare(for: session)
        #expect(opened.configs.count == 1)

        let used = try await pool.withLease(for: session) { ($0 as? SwitchedPlanConnection)?.id }
        #expect(used == opened.connections[1].id)
        #expect(opened.configs.count == 2)
        await pool.closeAll()
    }

    // MARK: Opening and closing

    /// The login is made while the user still looks at the new connection.
    @Test func opensSQLServerPlanConnectionEagerly() async throws {
        let opened = PlanScript()
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        await pool.openEarly(for: session)
        await pool.openEarly(for: session)

        try await until { opened.connections[0].batches == Self.opening }
        #expect(opened.configs.count == 1)
        _ = try await plan("SELECT 1", on: session, through: pool)
        #expect(opened.configs.count == 1)

        for driver in [DriverID.libsql, .mysql, .postgres, .sqlite] {
            let other = PlanScript()
            await pool.openEarly(for: await other.session(driver))
            #expect(other.configs.isEmpty)
        }
        await pool.closeAll()
        #expect(await pool.cachedSessionCount == 0)
    }

    /// Hours can pass before the first plan, and a server or a firewall ends
    /// an idle connection meanwhile.
    @Test func anEarlyConnectionThatWasLostIsReplacedByTheFirstPlan() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(), SwitchedPlanConnection()])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        await pool.openEarly(for: session)
        try await until { opened.connections[0].batches == Self.opening }
        await opened.connections[0].close()

        _ = try await plan("SELECT 1", on: session, through: pool)

        #expect(opened.connections[1].batches == Self.opening + [Self.on, "SELECT 1", Self.off])
        await pool.closeAll()
    }

    @Test func aFailedEarlyOpenIsTriedAgainByTheFirstPlan() async throws {
        let opened = PlanScript(failingConnects: 1)
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        await pool.openEarly(for: session)
        try await until { await pool.cachedSessionCount == 0 }

        _ = try await plan("SELECT 1", on: session, through: pool)
        #expect(opened.configs.count == 2)
        await pool.closeAll()
    }

    /// Without the bound a plan could wait for a lock for good.
    @Test func aConnectionWithoutTheLockTimeoutIsNotUsed() async throws {
        let opened = PlanScript(connections: [SwitchedPlanConnection(failing: ["LOCK_TIMEOUT"])])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })

        await #expect(throws: PlanConnectionUnavailable.self) { try await plan("SELECT 1", on: session, through: pool) }

        #expect(opened.connections[0].isClosed)
        #expect(!opened.connections[0].batches.contains("SELECT 1"))
    }

    @Test func aClosedSessionIsNeverConnectedAgain() async throws {
        let opened = PlanScript()
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        _ = try await plan("SELECT 1", on: session, through: pool)

        await pool.close(sessionID: session.id)

        #expect(opened.connections[0].isClosed)
        await pool.openEarly(for: session)
        await #expect(throws: CancellationError.self) { try await plan("SELECT 2", on: session, through: pool) }
        #expect(opened.configs.count == 1)

        await pool.closeAll()
        let other = PlanScript()
        let otherSession = await other.session(.sqlserver)
        await #expect(throws: CancellationError.self) { try await plan("SELECT 1", on: otherSession, through: pool) }
        #expect(other.configs.isEmpty)
    }

    /// The one that runs is told to stop, the one that waits gets no
    /// connection, and the connection closes once it is free.
    @Test func closingTheSessionEndsItsPlans() async throws {
        let held = HeldStatement("first")
        let opened = PlanScript(connections: [SwitchedPlanConnection(hold: held.hold)])
        let session = await opened.session(.sqlserver)
        let pool = PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        let first = Task { try await plan("SELECT first", on: session, through: pool) }
        try await until { await pool.cachedSessionCount == 1 }
        let second = Task { try await plan("SELECT second", on: session, through: pool) }
        try await until { await pool.leasesWaiting == 1 }

        await pool.close(sessionID: session.id)

        await #expect(throws: CancellationError.self) { try await second.value }
        held.release()
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(opened.connections[0].isClosed)
        #expect(!opened.connections[0].batches.contains("SELECT first"))
        #expect(opened.configs.count == 1)
    }
}

/// What the scripted driver hands out for one session, in order, and the
/// configurations it was asked to connect with.
final class PlanScript: @unchecked Sendable {
    private let all: [any DriverConnection]
    private let lock = NSLock()
    private var asked: [ConnectionConfig] = []
    private var failingConnects: Int

    init(connections: [any DriverConnection] = [SwitchedPlanConnection()], failingConnects: Int = 0) {
        all = connections
        available = connections
        self.failingConnects = failingConnects
    }

    var connections: [SwitchedPlanConnection] { all.compactMap { $0 as? SwitchedPlanConnection } }

    var configs: [ConnectionConfig] { lock.withLock { asked } }

    func connect(_ config: ConnectionConfig) throws -> any DriverConnection {
        try lock.withLock {
            asked.append(config)
            if failingConnects > 0 {
                failingConnects -= 1
                throw DriverError.connectionFailed("scripted")
            }
            guard !available.isEmpty else { throw DriverError.connectionFailed("no connection scripted") }
            return available.removeFirst()
        }
    }

    private var available: [any DriverConnection]

    /// A session whose further connections come from this script.
    func session(
        _ driver: DriverID, on main: any DriverConnection = SwitchedPlanConnection(database: "shop"),
        filePath: String? = nil, isProduction: Bool = false
    ) async -> Session {
        let name = UUID().uuidString
        await PlanScriptRegistry.shared.register(self, for: name)
        let dialect: any SQLDialect = switch driver {
        case .sqlserver: SQLServerDialect()
        case .mysql: MySQLDialect()
        case .sqlite, .libsql: SQLiteDialect()
        default: PostgresDialect()
        }
        return Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: name, filePath: filePath),
            connection: main, capabilities: Capabilities(transactions: true, explain: true), dialect: dialect,
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
    }
}

/// The driver is built with no arguments, so it finds its script by the
/// configuration's name.
private actor PlanScriptRegistry {
    static let shared = PlanScriptRegistry()
    private var scripts: [String: PlanScript] = [:]

    func register(_ script: PlanScript, for name: String) { scripts[name] = script }
    func script(for name: String) -> PlanScript? { scripts[name] }
}

struct PlanScriptedDriver: DatabaseDriver {
    static let id = DriverID.sqlserver
    static let displayName = "Scripted"
    static let capabilities = Capabilities(explain: true)
    static let dialect: any SQLDialect = SQLServerDialect()
    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let script = await PlanScriptRegistry.shared.script(for: config.name) else {
            throw DriverError.connectionFailed("No script registered for this configuration")
        }
        return try script.connect(config)
    }
}
