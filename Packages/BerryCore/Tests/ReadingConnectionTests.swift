import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

private func statement(_ sql: String, _ parameters: [SQLParameter] = []) -> ReadingStatement {
    ReadingStatement(sql: sql, parameters: parameters, answer: .end)
}

/// Reads rows of a scripted server.
@Suite("Reading connection", .timeLimit(.minutes(5)))
struct ReadingConnectionTests {
    /// A session whose next connections are `sides`, with a reader that waits
    /// for nobody else.
    private struct Scene {
        let main = RecordedConnection(matching: .contains)
        let opened: PlanScript
        let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
        let turns = ServerTurns()
        let session: Session
        let reading: ReadingConnection

        init(_ driver: DriverID, filePath: String? = nil, sides: [any DriverConnection]) async {
            opened = PlanScript(connections: sides)
            let user: any DriverConnection = driver == .sqlserver ? SwitchedPlanConnection(database: "shop") : main
            session = await opened.session(driver, on: user, filePath: filePath)
            reading = ReadingConnection(session: session, connections: pool, turns: turns)
        }
    }

    private static func one(_ hold: (@Sendable (String) async -> Void)? = nil) -> RecordedConnection {
        RecordedConnection(
            matching: .contains, replies: [.rows("SELECT count", columns: ["n"], rows: [[.int(7)]])], hold: hold
        )
    }

    @Test func rowsComeFromAReadOnlyConnectionOfItsOwn() async throws {
        let side = Self.one()
        let scene = await Scene(.postgres, sides: [side])

        let rows = try await scene.reading.rows(
            statement("SELECT count(*) FROM t WHERE id > $1::bigint", [.int(3)]), limit: .seconds(10), mostBytes: 1_000
        )

        #expect(rows == [[.int(7)]])
        #expect(scene.opened.configs.map(\.isReadOnly) == [true])
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly])
        #expect(side.calls.last?.timeout == .seconds(10))
        #expect(side.calls.last?.parameterCount == 1)
        #expect(scene.main.calls.isEmpty)
        await scene.pool.closeAll()
    }

    @Test func theSessionIsNamed() async throws {
        let server = OwnConnectionServer(), registry = OwnServerSessions(), session = server.session(.postgres)
        let pool = PlanConnections(purpose: .reading, ownSessions: registry, driverType: OwnConnectionServer.driverType)

        try await ReadingConnection(session: session, connections: pool, turns: ServerTurns()).catalog { _ in }

        #expect(server.configs.map(\.applicationName) == ["BerryDB reading"])
        #expect(await registry.roles(sessionID: session.id, profileID: nil) == [ServerSessionID(1): .reading])
        await pool.closeAll()
    }

    @Test func aPrivateDatabaseIsNotRead() async throws {
        for path in [nil, ":memory:"] as [String?] {
            let scene = await Scene(.sqlite, filePath: path, sides: [Self.one()])
            await #expect(throws: SidePlanRefused.noConnection) {
                try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(2), mostBytes: 1_000)
            }
            await #expect(throws: SidePlanRefused.noConnection) { try await scene.reading.plan(statement("SELECT 1")) }
            #expect(scene.opened.configs.isEmpty)
            #expect(scene.main.calls.isEmpty)
        }
    }

    @Test func aSideConnectionReadsWhereTheSessionIs() async throws {
        let script = PlanScript()
        #expect(try await script.session(.sqlserver).databaseForSideConnection() == "shop")
        // The connection would stay in `master`.
        let unnamed = await script.session(.sqlserver, on: SwitchedPlanConnection())
        #expect(throws: SidePlanRefused.noConnection) { try unnamed.databaseForSideConnection() }
        // It opens in the database of the settings, and no other one.
        let main = RecordedConnection()
        main.announceDatabase("other")
        let postgres = await script.session(.postgres, on: main)
        #expect(try postgres.databaseForSideConnection() == nil)
        let memory = await script.session(.sqlite, on: main, filePath: ":memory:")
        #expect(throws: SidePlanRefused.noConnection) { try memory.databaseForSideConnection() }
    }

    /// Nothing is read when the server does not take the read-only mode.
    @Test func aConnectionThatCouldWriteIsNotUsed() async throws {
        let side = RecordedConnection(
            matching: .contains, readOnlySetup: DriverError.readOnlyUnavailable("refused")
        )
        let scene = await Scene(.postgres, sides: [side])

        await #expect(throws: SidePlanRefused.noConnection) {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }

        #expect(side.statements.isEmpty)
        #expect(side.isClosed)
    }

    @Test func anAnswerThatIsTooLongIsNotKept() async throws {
        let side = RecordedConnection(
            matching: .contains, replies: [.rows("SELECT name", columns: ["name"], rows: [[.text("abcdef")], [.text("ghijkl")]])]
        )
        let scene = await Scene(.postgres, sides: [side])

        await #expect(throws: ReadingAnswerTooLarge.self) {
            try await scene.reading.rows(statement("SELECT name FROM t"), limit: .seconds(10), mostBytes: 11)
        }
        let rows = try await scene.reading.rows(statement("SELECT name FROM t"), limit: .seconds(10), mostBytes: 12)

        #expect(rows.count == 2)
        #expect(scene.opened.configs.count == 1)
        await scene.pool.closeAll()
    }

    /// SQL Server has no read-only mode.
    @Test func onlyAReadIsSentWhereTheServerWouldWrite() async throws {
        let side = SwitchedPlanConnection()
        let scene = await Scene(.sqlserver, sides: [side])

        await #expect(throws: SidePlanRefused.statement) {
            try await scene.reading.rows(statement("DELETE FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }

        #expect(!side.batches.contains { $0.contains("DELETE") })
        await scene.pool.closeAll()
    }

    // MARK: Waiting

    /// Another reading has the turn of the server, for as long as it likes.
    @Test func aReadingThatWaitsLeavesTheConnectionToOthers() async throws {
        let held = HeldStatement(), heard = Heard()
        let side = Self.one()
        let scene = await Scene(.postgres, sides: [side])
        let place = ServerPlace(scene.session)
        let other = Task { try await scene.turns.take(on: place) { await held.hold("") } }
        try await until { await scene.turns.serversInUse == 1 }

        let waiting = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000) {
                heard.add($0 ? "waits" : "goes on")
            }
        }
        try await until { await scene.turns.waiting(on: place) == 1 }
        try await within {
            try await scene.reading.catalog { connection in _ = try await rows("SELECT relkind", on: connection) }
        }
        #expect(heard.texts == ["waits"])
        #expect(side.statements == ["SELECT relkind"])

        held.release()
        try await other.value
        let answer = try await within { try await waiting.value }
        #expect(answer == [[.int(7)]])
        #expect(heard.texts == ["waits", "goes on"])
        #expect(scene.opened.configs.count == 1)
        await scene.pool.closeAll()
    }

    /// Each check is a round trip. The one of the lease that has the statement
    /// is always made.
    @Test func aConnectionThatAnsweredLatelyIsCheckedOncePerStatement() async throws {
        let time = ManualTime()
        let side = RecordedConnection(matching: .contains, replies: [.fails("SELECT broken")])
        let session = await PlanScript(connections: [side]).session(.postgres, on: RecordedConnection(matching: .contains))
        let pool = PlanConnections(purpose: .reading, now: { time.now }, driverType: { _ in PlanScriptedDriver.self })
        let reading = ReadingConnection(session: session, connections: pool, turns: ServerTurns())
        func checks(after pause: Duration, _ sql: String = "SELECT 1") async throws -> Int {
            time.advance(by: pause)
            let before = side.pings
            _ = try await reading.rows(statement(sql), limit: .seconds(10), mostBytes: 1_000)
            return side.pings - before
        }

        // The first one opens the connection.
        let first = try await checks(after: .zero), second = try await checks(after: .seconds(29))
        #expect(first == 1 && second == 1)
        let idle = try await checks(after: .seconds(30))
        #expect(idle == 2)

        await #expect(throws: DriverError.self) { try await checks(after: .zero, "SELECT broken") }
        let afterError = try await checks(after: .zero)
        #expect(afterError == 2)
        await pool.closeAll()
    }

    /// `DROP DATABASE` and `RESTORE` are refused while a connection is in the
    /// database.
    @Test func aReadingOfSQLServerWaitsOutsideTheDatabase() async throws {
        let held = HeldStatement()
        let side = SwitchedPlanConnection()
        let scene = await Scene(.sqlserver, sides: [side])
        let place = ServerPlace(scene.session)
        let other = Task { try await scene.turns.take(on: place) { await held.hold("") } }
        try await until { await scene.turns.serversInUse == 1 }

        let waiting = Task { try await scene.reading.rows(statement("SELECT 1"), limit: .seconds(10), mostBytes: 1_000) }
        try await until { await scene.turns.waiting(on: place) == 1 }

        #expect(side.batches == ["SET LOCK_TIMEOUT 5000", "SET DEADLOCK_PRIORITY LOW", "USE master"])
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await waiting.value } }
        try await until { await scene.turns.waiting(on: place) == 0 }
        held.release()
        try await other.value
        await scene.pool.closeAll()
    }

    /// The statement can run for many minutes, and the catalog is read while
    /// someone looks on.
    @Test func theCatalogDoesNotWaitForALongStatement() async throws {
        let held = HeldStatement("stuck")
        let side = Self.one(held.hold)
        let scene = await Scene(.postgres, sides: [side])
        let reading = ReadingConnection(
            session: scene.session, connections: scene.pool, turns: scene.turns,
            patience: ReadingConnection.Patience(forTheConnection: .milliseconds(50))
        )
        let long = Task { try await reading.rows(statement("SELECT count(*) FROM stuck"), limit: .seconds(100), mostBytes: 1_000) }
        try await until { !side.statements.isEmpty }

        await #expect(throws: SideConnectionInUse.self) { try await within { try await reading.catalog { _ in } } }
        await #expect(throws: SideConnectionInUse.self) { try await within { try await reading.plan(statement("SELECT 1")) } }
        #expect(await scene.pool.leasesWaiting == 0)

        held.release()
        let answer = try await within { try await long.value }
        #expect(answer == [[.int(7)]])
        try await within { try await reading.catalog { _ in } }
        await scene.pool.closeAll()
    }

    // MARK: Ending

    /// What a window does that closes while its reading runs.
    @Test func aReadingThatIsCancelledAndClosedLeavesNothingOpen() async throws {
        let held = HeldStatement("stuck")
        let side = Self.one(held.hold)
        let scene = await Scene(.postgres, sides: [side])
        let running = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM stuck"), limit: .seconds(100), mostBytes: 1_000)
        }
        try await until { !side.statements.isEmpty }

        running.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await running.value } }
        await scene.reading.close()

        try await until { side.isClosed }
        #expect(await scene.pool.cachedSessionCount == 0)
        #expect(scene.opened.configs.count == 1)
    }

    /// No statement was sent, so nothing has to reach the server before its
    /// tunnel closes.
    @Test func closingTheSessionDoesNotWaitForALogin() async throws {
        let held = HeldStatement("lock_wait_timeout")
        let side = Self.one(held.hold)
        let scene = await Scene(.mysql, sides: [side])
        let stuck = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }
        try await until { !side.statements.isEmpty }

        try await within(.seconds(4)) { await scene.pool.close(sessionID: scene.session.id) }

        await #expect(throws: (any Error).self) { try await within { try await stuck.value } }
        held.release()
        try await until { side.isClosed }
    }

    /// The connection is free again once the statement has ended, so it is
    /// kept.
    @Test func aStoppedStatementLeavesTheTurnAndTheConnection() async throws {
        let held = HeldStatement("stuck")
        let side = Self.one(held.hold)
        let scene = await Scene(.postgres, sides: [side])

        let stuck = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM stuck"), limit: .seconds(100), mostBytes: 1_000)
        }
        try await until { !side.statements.isEmpty }
        stuck.cancel()

        await #expect(throws: CancellationError.self) { try await stuck.value }
        let rows = try await within {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }
        #expect(rows == [[.int(7)]])
        #expect(scene.opened.configs.count == 1)
        #expect(await scene.turns.serversInUse == 0)
        await scene.pool.closeAll()
    }

    /// The server took the statement and heeds no stop. Whoever waits behind
    /// it goes on with another connection.
    @Test func aServerThatDoesNotAnswerHoldsNobodyUp() async throws {
        let gate = ROGate()
        let server = OwnConnectionServer { if $0.contains("stuck") { await gate.pass() } }
        let turns = ServerTurns()
        let pool = PlanConnections(purpose: .reading, driverType: OwnConnectionServer.driverType)
        let reading = ReadingConnection(
            session: server.session(.postgres), connections: pool, turns: turns,
            patience: ReadingConnection.Patience(afterServerLimit: .zero, afterStop: .milliseconds(50))
        )

        let stuck = Task { try await reading.rows(statement("SELECT stuck"), limit: .milliseconds(50), mostBytes: 10) }
        await #expect(throws: SideReadTimedOut.self) { try await within { try await stuck.value } }
        _ = try await within { try await reading.rows(statement("SELECT 1"), limit: .seconds(100), mostBytes: 10) }

        #expect(server.connections.count == 2)
        #expect(await turns.serversInUse == 0)
        await gate.open()
        try await until { server.connections[0].isClosed }
        await pool.closeAll()
    }

    @Test func aCallerDoesNotWaitForAConnectionThatIsStillOpening() async throws {
        let held = HeldStatement("lock_wait_timeout")
        let slow = Self.one(held.hold), next = Self.one()
        let scene = await Scene(.mysql, sides: [slow, next])

        let stuck = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }
        try await until { !slow.statements.isEmpty }
        stuck.cancel()
        await #expect(throws: CancellationError.self) { try await within { try await stuck.value } }
        let rows = try await within {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }

        #expect(rows == [[.int(7)]])
        held.release()
        try await until { slow.isClosed }
        #expect(!slow.statements.contains { $0.hasPrefix("SELECT") })
        await scene.pool.closeAll()
    }

    /// The tunnel closes after the session's connections, and a stop could
    /// not reach the server then.
    @Test func closingTheSessionEndsTheReadingFirst() async throws {
        let held = HeldStatement("stuck")
        let side = Self.one(held.hold)
        let scene = await Scene(.postgres, sides: [side])
        let stuck = Task {
            try await scene.reading.rows(statement("SELECT count(*) FROM stuck"), limit: .seconds(100), mostBytes: 1_000)
        }
        try await until { !side.statements.isEmpty }

        scene.session.gate.close()
        await scene.pool.close(sessionID: scene.session.id)

        #expect(side.isClosed)
        await #expect(throws: (any Error).self) { try await within { try await stuck.value } }
        await #expect(throws: DriverError.self) {
            try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
        }
        #expect(scene.opened.configs.count == 1)
    }

    /// A reading that goes on later does so on another connection.
    @Test func aClosedReadingCanReadAgain() async throws {
        let sides = [Self.one(), Self.one()]
        let scene = await Scene(.postgres, sides: sides)
        for _ in sides {
            _ = try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)
            await scene.reading.close()
        }

        #expect(sides.map(\.isClosed) == [true, true])
        #expect(await scene.pool.cachedSessionCount == 0)
        // Nothing is open.
        await scene.reading.close()
    }

    // MARK: The catalog and the plan

    /// `executeReadOnly` is refused inside the scope on PostgreSQL.
    @Test func theCatalogIsReadInAScopeThatEndsBeforeTheRows() async throws {
        let side = RecordedConnection(
            matching: .contains, replies: [.rows("SELECT count", columns: ["n"], rows: [[.int(7)]])],
            scopesReads: true, boundsStatements: true
        )
        let scene = await Scene(.postgres, sides: [side])

        try await scene.reading.catalog { connection in _ = try await rows("SELECT relkind", on: connection) }
        _ = try await scene.reading.rows(statement("SELECT count(*) FROM t"), limit: .seconds(10), mostBytes: 1_000)

        #expect(side.endedScopes.map(\.commit) == [true])
        #expect(side.statementBound == MetadataConnections.statementTimeout)
        let calls = side.calls.filter { $0.sql != nil }
        #expect(calls.map(\.sql) == ["SELECT relkind", "SELECT count(*) FROM t"])
        #expect(calls.map { $0.scope != nil } == [true, false])
        await scene.pool.closeAll()
    }

    @Test func thePlanIsAskedForWithTheValuesOfTheStatement() async throws {
        let json = #"[{"Plan": {"Node Type": "Result", "Startup Cost": 0, "Total Cost": 0.01, "Plan Rows": 1}}]"#
        let side = RecordedConnection(
            matching: .contains, replies: [.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(json)]])]
        )
        let scene = await Scene(.postgres, sides: [side])

        let plan = try await scene.reading.plan(statement("SELECT count(*) FROM t WHERE id > $1::bigint", [.int(3)]))

        #expect(plan?.steps.count == 1)
        #expect(side.statements == ["EXPLAIN (VERBOSE, FORMAT JSON) SELECT count(*) FROM t WHERE id > $1::bigint"])
        #expect(side.calls.last?.parameterCount == 1)
        #expect(side.calls.last?.entryPoint == .executeReadOnly)
        await scene.pool.closeAll()
    }

    @Test func aServerThatShowsNoPlanGivesNone() async throws {
        let side = RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN")])
        let scene = await Scene(.mysql, sides: [side])

        #expect(try await scene.reading.plan(statement("SELECT count(*) FROM t")) == nil)
        await scene.pool.closeAll()
    }

    /// In the database that the session is in, and never the statement itself.
    @Test func aPlanOfSQLServerNeverRunsTheStatement() async throws {
        let side = SwitchedPlanConnection()
        let scene = await Scene(.sqlserver, sides: [side])

        _ = try await scene.reading.plan(statement("SELECT count(*) FROM t"))

        #expect(side.batches == [
            "SET LOCK_TIMEOUT 5000", "SET DEADLOCK_PRIORITY LOW", "USE master", "USE shop",
            "SET SHOWPLAN_XML ON", "SELECT count(*) FROM t", "SET SHOWPLAN_XML OFF", "USE master",
        ])
        await scene.pool.closeAll()
    }
}

/// The statements that drivers handed on.
final class Heard: Sendable {
    private let all = Mutex<[String]>([])
    var texts: [String] { all.withLock { $0 } }
    func add(_ text: String) { all.withLock { $0.append(text) } }
}

/// Waits until the server lists the statement of `work`, or `work` has ended:
/// one that the server refuses is never listed, and its error says why.
private func untilSeen<Value: Sendable>(
    _ work: Task<Value, any Error>, _ isListed: @escaping @Sendable () async -> Bool
) async throws {
    let ended = Heard()
    Task {
        _ = await work.result
        ended.add("ended")
    }
    try await until {
        if !ended.texts.isEmpty { return true }
        return await isListed()
    }
}

/// A reader on a session of each engine that a test server or a file gives.
struct ReadingTarget: Sendable, CustomStringConvertible {
    let stop: StopTarget
    /// Takes longer than any test and reads no table.
    let endless: String
    /// How many sessions of the server run a statement with `#`, apart from
    /// the one that asks. Nil for a file, which has no such list.
    let running: String?
    /// Where the server ends the statement, what `SELECT 1` is sent with for
    /// a limit of two seconds.
    let limited: [String]

    /// `v` is compared with the first value of a statement.
    private var condition: String {
        switch stop.driver {
        case .postgres: "v >= $1::bigint"
        case .sqlserver: "v >= \(ReadingStatement.variable(0))"
        default: "v >= ?"
        }
    }

    var description: String { stop.description }

    static let sqlite = ReadingTarget(stop: .sqlite, endless: StopTarget.sqlite.endless, running: nil, limited: [])

    static let servers: [ReadingTarget] = StopTarget.servers.map { stop in
        switch stop.driver {
        case .postgres:
            ReadingTarget(stop: stop, endless: stop.endless, running: """
                SELECT count(*) FROM pg_stat_activity
                WHERE application_name = 'BerryDB reading' AND state = 'active' AND query LIKE '%#%'
                """, limited: [
                    "SELECT set_config('statement_timeout', '2000ms', true), set_config('lock_timeout', '5s', true), pg_backend_pid()",
                ])
        case .mysql:
            // `SLEEP` answers a stop with a value and no error. `MD5` and
            // `SHA1` are in a component of their own since 9.6
            // (https://dev.mysql.com/doc/relnotes/mysql/9.6/en/news-9-6-0.html).
            ReadingTarget(stop: stop, endless: "BENCHMARK(100000000000, SHA2('a', 256))", running: """
                SELECT COUNT(*) FROM information_schema.processlist WHERE info LIKE '%#%' AND id <> CONNECTION_ID()
                """, limited: ["SELECT /*+ MAX_EXECUTION_TIME(2000) */ 1", "SET STATEMENT max_statement_time=2 FOR SELECT 1"])
        default:
            ReadingTarget(stop: stop, endless: stop.endless, running: """
                SELECT COUNT(*) FROM sys.dm_exec_requests AS r CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
                WHERE r.session_id <> @@SPID AND t.text LIKE '%#%'
                """, limited: [])
        }
    }

    @MainActor
    private func withReader(
        _ body: @MainActor (_ user: Session, _ table: String, ReadingConnection, PlanConnections) async throws -> Void
    ) async throws {
        try await stop.withTable { session, table in
            let pool = PlanConnections(purpose: .reading, driverType: DriverRegistry.driverType)
            let reading = ReadingConnection(session: session, connections: pool, turns: ServerTurns())
            var failure: (any Error)?
            do { try await body(session, table, reading, pool) } catch { failure = error }
            await pool.closeAll()
            if let failure { throw failure }
        }
    }

    func sessions(running table: String, askedOn session: Session) async throws -> [[BerryValue]] {
        guard let running else { return [[.int(0)]] }
        let sql = running.replacingOccurrences(of: "#", with: table)
        return try await within { try await rows(sql, on: session.connection) }
    }

    /// By a stop, or with `limit` by the time that is over.
    @MainActor
    func checkTheStatementEndsOnTheServer(limit: Duration?) async throws {
        try await withReader { session, table, reading, pool in
            let endless = statement("SELECT \(self.endless) AS n FROM \(table)")
            let running = Task { try await reading.rows(endless, limit: limit ?? .seconds(200), mostBytes: 1_000) }
            if self.running != nil {
                try await untilSeen(running) { (try? await self.sessions(running: table, askedOn: session)) == [[.int(1)]] }
            }
            if limit == nil {
                running.cancel()
                await #expect(throws: CancellationError.self) { try await within { try await running.value } }
            } else {
                await #expect(throws: SideReadTimedOut.self) { try await within { try await running.value } }
            }

            // Before the driver's own time to give up, and by the server's list.
            try await until(.seconds(60)) { (try? await self.sessions(running: table, askedOn: session)) == [[.int(0)]] }
            let after = try await within {
                try await reading.rows(statement("SELECT v FROM \(table)"), limit: .seconds(60), mostBytes: 1_000)
            }
            #expect(after == [[.int(0)]])
            #expect(await pool.cachedSessionCount == 1)
        }
    }

    /// The reader sees what is committed, waits for no statement of the user
    /// and leaves the user's transaction as it is.
    @MainActor
    func checkTheUsersTransactionIsLeftAlone() async throws {
        try await withReader { session, table, reading, _ in
            let begin = switch stop.driver {
            case .mysql: "START TRANSACTION"
            case .sqlserver: "BEGIN TRANSACTION"
            default: "BEGIN"
            }
            let other = "\(table)_other"
            for sql in ["CREATE TABLE \(other) (v BIGINT)", begin, "INSERT INTO \(other) VALUES (1)"] {
                _ = try await within { try await rows(sql, on: session.connection) }
            }
            let read = try await within {
                try await reading.rows(statement("SELECT v FROM \(table)"), limit: .seconds(60), mostBytes: 1_000)
            }
            #expect(read == [[.int(0)]])
            _ = try await within { try await rows("ROLLBACK", on: session.connection) }
            let count = "SELECT v FROM \(other)"
            #expect(try await within { try await rows(count, on: session.connection) }.isEmpty)
            _ = try await within { try await rows("DROP TABLE \(other)", on: session.connection) }
        }
    }

    /// The server takes the request for the plan with the value apart, and
    /// the connection reads rows again after it.
    @MainActor
    func checkAPlanIsMadeWithAValue() async throws {
        try await withReader { _, table, reading, pool in
            let read = statement("SELECT v FROM \(table) WHERE \(self.condition)", [.int(0)])
            let plan = try await within { try await reading.plan(read) }
            #expect(plan?.steps.isEmpty == false)
            let answer = try await within { try await reading.rows(read, limit: .seconds(60), mostBytes: 1_000) }
            #expect(answer == [[.int(0)]])
            #expect(await pool.cachedSessionCount == 1)
        }
    }

    /// Where the engine has a read-only mode.
    @MainActor
    func checkNothingIsWritten() async throws {
        try await withReader { session, table, reading, _ in
            let write = "INSERT INTO \(table) VALUES (1)"
            await #expect(throws: DriverError.self) {
                try await reading.catalog { _ = try await rows(write, on: $0) }
            }
            await #expect(throws: DriverError.self) {
                try await reading.rows(statement(write), limit: .seconds(60), mostBytes: 1_000)
            }
            let left = try await within { try await rows("SELECT v FROM \(table)", on: session.connection) }
            #expect(left == [[.int(0)]])
        }
    }

    @MainActor
    func checkTheLimitIsSent() async throws {
        try await withReader { _, _, reading, _ in
            let heard = Heard()
            try await StatementText.$listener.withValue({ heard.add($0) }) {
                _ = try await reading.rows(statement("SELECT 1"), limit: .seconds(2), mostBytes: 1_000)
            }
            let texts = heard.texts
            // Where the server has no limit the text is the statement's own. On
            // MySQL the name of the connection stands before each.
            let expected = limited.isEmpty ? ["SELECT 1"] : limited
            #expect(texts.contains { text in expected.contains { text.hasSuffix($0) } }, "\(texts)")
        }
    }
}

@Suite("Reading connection on SQLite")
struct ReadingConnectionSQLiteTests {
    @Test func aStatementThatFailsBeforeItIsSeenEndsTheWait() async throws {
        let refused = Task<Int, any Error> { throw DriverError.notConnected }
        try await untilSeen(refused) { false }
        await #expect(throws: DriverError.self) { try await refused.value }
    }

    @Test(arguments: [nil, .seconds(1)] as [Duration?])
    func aStopReachesTheServer(limit: Duration?) async throws {
        try await ReadingTarget.sqlite.checkTheStatementEndsOnTheServer(limit: limit)
    }

    @Test func theUsersTransactionIsLeftAlone() async throws {
        try await ReadingTarget.sqlite.checkTheUsersTransactionIsLeftAlone()
    }

    @Test func theStatementIsSentAsItIs() async throws { try await ReadingTarget.sqlite.checkTheLimitIsSent() }

    @Test func aPlanIsMadeWithAValue() async throws { try await ReadingTarget.sqlite.checkAPlanIsMadeWithAValue() }

    @Test func nothingIsWritten() async throws { try await ReadingTarget.sqlite.checkNothingIsWritten() }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Reading connection on servers", .serialized, .enabled(if: !ReadingTarget.servers.isEmpty))
struct ReadingConnectionServerTests {
    @Test(arguments: ReadingTarget.servers)
    func aStopReachesTheServer(_ target: ReadingTarget) async throws {
        try await target.checkTheStatementEndsOnTheServer(limit: nil)
    }

    @Test(arguments: ReadingTarget.servers)
    func aStatementEndsWithItsTime(_ target: ReadingTarget) async throws {
        try await target.checkTheStatementEndsOnTheServer(limit: .seconds(2))
    }

    @Test(arguments: ReadingTarget.servers)
    func theUsersTransactionIsLeftAlone(_ target: ReadingTarget) async throws {
        try await target.checkTheUsersTransactionIsLeftAlone()
    }

    @Test(arguments: ReadingTarget.servers)
    func aPlanIsMadeWithAValue(_ target: ReadingTarget) async throws {
        try await target.checkAPlanIsMadeWithAValue()
    }

    @Test(arguments: ReadingTarget.servers.filter { $0.stop.driver != .sqlserver })
    func nothingIsWritten(_ target: ReadingTarget) async throws {
        try await target.checkNothingIsWritten()
    }

    @Test(arguments: ReadingTarget.servers)
    func theTimeLimitIsSentWhereTheServerHasOne(_ target: ReadingTarget) async throws {
        try await target.checkTheLimitIsSent()
    }
}
