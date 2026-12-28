import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// Other people's sessions on a real server, seen and acted on through the
/// monitor of an app session. Each scene has a database or schema of its own
/// and looks only at the sessions it opened, so other tests can use the
/// server at the same time.
private struct ActivityScene {
    let setup: ProcessMonitorScenario.Setup
    /// The database a client connects to, and the table all scenes use.
    let config: ConnectionConfig
    let table: String
    let name: String

    /// Runs `body` with a table `t (id, v)` of four rows, and removes what it
    /// made afterwards.
    static func run(
        _ server: TestServer, _ driver: DriverID, as login: String? = nil, _ body: (ActivityScene) async throws -> Void
    ) async throws {
        switch driver {
        case .postgres: DriverRegistry.register(PostgresDriver.self)
        case .mysql: DriverRegistry.register(MySQLDriver.self)
        default: DriverRegistry.register(SQLServerDriver.self)
        }
        let name = "berry_act_\(UUID().uuidString.prefix(8).lowercased())"
        let base = ConnectionConfig(
            driver: driver, name: "activity", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let admin = try await connect(base)
        // One database per scene, or a schema on PostgreSQL, which is as
        // separate and quicker to make.
        let isSchema = driver == .postgres
        var failure: (any Error)?
        do {
            try await execute("CREATE \(isSchema ? "SCHEMA" : "DATABASE") \(name)", on: admin)
            let config = isSchema ? base : base.withDatabase(name)
            let table = isSchema ? "\(name).t" : "t"
            let maker = try await connect(config)
            do {
                try await execute("CREATE TABLE \(table) (id int NOT NULL PRIMARY KEY, v int)", on: maker)
                try await execute("INSERT INTO \(table) VALUES (1, 0), (2, 0), (3, 0), (4, 0)", on: maker)
            } catch { failure = error }
            await maker.close()
            if let failure { throw failure }

            // A login without privileges signs in to the server's own
            // database: SQL Server lets it into no database it is not a user of.
            var signedIn = config
            if let login {
                try await createLogin(login, driver: driver, on: admin)
                signedIn = base.withLogin(login, password: password)
            }
            let manager = ConnectionManager()
            let session = try await manager.open(signedIn)
            let pool = MetadataConnections(purpose: .monitor)
            let setup = ProcessMonitorScenario.Setup(
                manager: manager, session: session, pool: pool, monitor: ServerActivityMonitor(connections: pool), config: signedIn
            )
            do {
                try await body(ActivityScene(setup: setup, config: config, table: table, name: name))
            } catch { failure = error }
            await setup.close()
        } catch { failure = failure ?? error }
        for statement in cleanup(name, login: login, driver: driver) { try? await execute(statement, on: admin) }
        await admin.close()
        if let failure { throw failure }
    }

    static let password = "Berry_act_2026!"

    private static func createLogin(_ login: String, driver: DriverID, on admin: any DriverConnection) async throws {
        switch driver {
        case .postgres: try await execute("CREATE ROLE \(login) LOGIN PASSWORD '\(password)'", on: admin)
        case .mysql: try await execute("CREATE USER '\(login)'@'%' IDENTIFIED BY '\(password)'", on: admin)
        default: try await execute("CREATE LOGIN \(login) WITH PASSWORD = '\(password)'", on: admin)
        }
        if driver == .mysql { try await execute("GRANT SELECT ON *.* TO '\(login)'@'%'", on: admin) }
    }

    private static func cleanup(_ name: String, login: String?, driver: DriverID) -> [String] {
        switch driver {
        case .postgres:
            ["DROP SCHEMA IF EXISTS \(name) CASCADE"] + (login.map { ["DROP ROLE IF EXISTS \($0)"] } ?? [])
        case .mysql:
            ["DROP DATABASE IF EXISTS \(name)"] + (login.map { ["DROP USER IF EXISTS '\($0)'@'%'"] } ?? [])
        default:
            ["ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", "DROP DATABASE IF EXISTS \(name)"]
                + (login.map { ["DROP LOGIN \($0)"] } ?? [])
        }
    }

    static func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        switch config.driver {
        case .postgres: try await PostgresDriver().connect(config)
        case .mysql: try await MySQLDriver().connect(config)
        default: try await SQLServerDriver().connect(config)
        }
    }

    /// Through the text protocol on MySQL, see
    /// `ProcessMonitorMySQLTests.anotherSessionIsEndedAndTheAppsOwnIsRefused()`.
    static func execute(_ sql: String, on connection: any DriverConnection) async throws {
        if let mysql = connection as? MySQLDriverConnection {
            _ = try await mysql.queryAll(sql)
        } else {
            _ = try await ProcessMonitorScenario.rows(connection.execute(sql))
        }
    }

    /// Opens `count` clients for the time `body` runs.
    func withClients(
        _ count: Int, _ body: ([any DriverConnection]) async throws -> Void
    ) async throws {
        var clients: [any DriverConnection] = []
        var failure: (any Error)?
        do {
            for _ in 0..<count { clients.append(try await Self.connect(config)) }
            try await body(clients)
        } catch { failure = error }
        // Not awaited: the server ended some of them, or they still wait.
        for client in clients { Task { await client.close() } }
        if let failure { throw failure }
    }

    /// The statement that opens a transaction on this engine.
    func begin() throws -> String {
        try #require(setup.session.dialect.transactions.begin)
    }

    func id(of client: any DriverConnection) throws -> ServerSessionID {
        try ProcessMonitorScenario.sessionID(of: client)
    }

    /// The list once `condition` holds for the listed session `id`.
    func listing(
        _ id: ServerSessionID, where condition: @escaping (SessionSnapshot) -> Bool
    ) async throws -> (listing: ServerActivityListing, session: SessionSnapshot) {
        let listing = try await ProcessMonitorScenario.listing(of: setup) { $0.sessions.contains { $0.id == id && condition($0) } }
        return (listing, try #require(listing.sessions.first { $0.id == id }))
    }

    /// What `information_schema.PROCESSLIST` says, on MySQL and MariaDB.
    func sessionsOfTheOlderTable(through client: any DriverConnection) async throws -> [SessionSnapshot] {
        let dialect = setup.session.dialect
        return try await DialectActivityProvider(dialect: dialect).snapshot(ActivityContext(
            querying: MonitorQuerying(session: setup.session, connection: client), ownSessions: [:],
            knownAccess: ActivityAccess(source: dialect.activity?.listName)
        )).sessions
    }

    /// The whole characters in the first 1,024 bytes.
    static func firstKilobyte(of statement: String) -> String {
        var beginning = statement.prefix(1_024)
        while beginning.utf8.count > 1_024 { beginning.removeLast() }
        return String(beginning)
    }

    func cancel(_ target: SessionSnapshot, listedIn listing: ServerActivityListing) async throws {
        let outcome = try await setup.monitor.send(
            .cancelStatement, to: target, listedIn: listing, on: setup.session, presenter: RecordingPrompter(.typeExpectedName)
        )
        #expect(outcome == .sent)
    }

    /// The states session `id` goes through until the server lists it no
    /// more, for up to a minute. Every look comes after a pause, as in the
    /// app: MySQL answers reads that follow each other closely with the
    /// same list, see `MySQLDialect.processListSQL()`. Right after a KILL
    /// it has the session in neither of its lists for a moment, so the
    /// session is gone when it is missing for a second.
    func statesUntilGone(_ id: ServerSessionKey) async throws -> [SessionSnapshot] {
        var seen: [SessionSnapshot] = []
        var lastSeen = ContinuousClock.now
        let deadline = lastSeen + .seconds(60)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            let listed = try await setup.monitor.listing(for: setup.session).sessions
            if let now = listed.first(where: { $0.key == id }) {
                seen.append(now)
                lastSeen = .now
            } else if ContinuousClock.now - lastSeen > .seconds(1) {
                return seen
            }
        }
        throw ConformanceFailure("session \(id) was still listed after a minute: \(String(describing: seen.last))")
    }

    // MARK: Scenarios

    /// The statement stops, and the same session runs another one.
    func cancelKeepsTheSession(sleep: String) async throws {
        try await withClients(1) { clients in
            let client = clients[0]
            let id = try id(of: client)
            let running = Task { try await Self.execute(sleep, on: client) }
            let (shown, target) = try await listing(id) { $0.runsStatement && $0.query.contains(sleep) }
            #expect(target.missingPrivilege == nil)
            let prompter = RecordingPrompter(.typeExpectedName)
            let outcome = try await setup.monitor.send(
                .cancelStatement, to: target, listedIn: shown, on: setup.session, presenter: prompter
            )
            #expect(outcome == .sent)
            #expect(prompter.prompts.count == 1)
            _ = await running.result
            let (after, idle) = try await listing(id) { !$0.runsStatement }
            #expect(idle.key == target.key)
            try await Self.execute("SELECT 1", on: client)
            #expect(try self.id(of: client) == id)

            // Nothing runs any more, so a second cancel is refused.
            await #expect(throws: SessionActionError.sessionChanged) {
                _ = try await setup.monitor.send(.cancelStatement, to: target, listedIn: after, on: setup.session, presenter: prompter)
            }
        }
    }

    /// A session that changed a row and went idle is listed with the age of
    /// its transaction, which is what others may be waiting for.
    func aChangedIdleSessionShowsItsTransaction() async throws {
        try await withClients(1) { clients in
            try await Self.execute(begin(), on: clients[0])
            try await Self.execute("UPDATE \(table) SET v = 1 WHERE id = 1", on: clients[0])
            let (_, idle) = try await listing(id(of: clients[0])) { $0.state == .idleInTransaction }
            #expect((idle.transactionAge ?? .seconds(-1)) >= .zero)
            #expect(!idle.waitsForLock && !idle.runsStatement)
        }
    }

    /// The session that reads the list has a time zone seven hours from the
    /// server's system, as on a server whose `time_zone` is set apart from
    /// its system's. The ages of a transaction and of a wait are still those
    /// of a moment ago.
    func agesDoNotFollowTheTimeZoneOfTheSession() async throws {
        let monitor = try await setup.pool.connection(for: setup.session)
        try await Self.execute("SET time_zone = '+07:00'", on: monitor)
        try await withClients(2) { clients in
            let ids = try clients.map { try id(of: $0) }
            try await Self.execute(begin(), on: clients[0])
            try await Self.execute("UPDATE \(table) SET v = 1 WHERE id = 1", on: clients[0])
            let second = Task { try await Self.execute("UPDATE \(table) SET v = 2 WHERE id = 1", on: clients[1]) }
            let (shown, _) = try await listing(ids[1]) { $0.waitsForLock }
            let recent = Duration.zero..<Duration.seconds(600)
            let holder = try #require(shown.sessions.first { $0.id == ids[0] })
            #expect(holder.transactionAge.map(recent.contains) == true, "\(String(describing: holder.transactionAge))")
            let waits = try #require(shown.lockWaits).of([ids[1]]).waits
            #expect(!waits.isEmpty)
            for wait in waits {
                #expect(wait.age.map(recent.contains) == true, "\(wait)")
            }
            try await Self.execute("ROLLBACK", on: clients[0])
            try await second.value
        }
    }

    /// A member of pg_signal_backend without pg_read_all_stats is shown
    /// another role's session without its statement and without the time it
    /// began. The session is named as out of reach, and a request to end it
    /// sends nothing.
    func aSessionShownWithoutItsStartIsOutOfReach(of login: String) async throws {
        let other = "\(login)_o"
        let admin = try await Self.connect(config)
        var failure: (any Error)?
        do {
            try await Self.execute("CREATE ROLE \(other) LOGIN PASSWORD '\(Self.password)'", on: admin)
            try await Self.execute("GRANT pg_signal_backend TO \(login)", on: admin)
            let client = try await Self.connect(config.withLogin(other, password: Self.password))
            do {
                let (shown, concealed) = try await listing(id(of: client)) { _ in true }
                #expect(concealed.missingPrivilege == "pg_read_all_stats")
                #expect(concealed.key.start == nil && concealed.statementStartedAt == nil)
                await #expect(throws: SessionActionError.sessionChanged) {
                    _ = try await setup.monitor.send(
                        .endSession, to: concealed, listedIn: shown, on: setup.session, presenter: RecordingPrompter(.typeExpectedName)
                    )
                }
                try await Self.execute("SELECT 1", on: client)
            } catch { failure = error }
            await client.close()
        } catch { failure = failure ?? error }
        try? await Self.execute("DROP ROLE IF EXISTS \(other)", on: admin)
        await admin.close()
        if let failure { throw failure }
    }

    /// Ends a session with a large open transaction: the server lists it,
    /// undoing its changes, until they are undone. The session sits idle
    /// when it is ended, or runs `during`.
    func endingALargeTransactionIsSeenThrough(
        fill: [String], update: String, during: String? = nil
    ) async throws -> [SessionSnapshot] {
        var states: [SessionSnapshot] = []
        try await withClients(1) { clients in
            let client = clients[0]
            let session = try self.id(of: client)
            for statement in fill { try await Self.execute(statement, on: client) }
            try await Self.execute(begin(), on: client)
            try await Self.execute(update, on: client)
            var running: Task<Void, any Error>?
            if let during { running = Task { try await Self.execute(during, on: client) } }
            let (shown, target) = try await listing(session) { listed in
                guard let during else { return listed.state == .idleInTransaction }
                return listed.runsStatement && listed.query.contains(during)
            }
            #expect(target.transactionAge != nil)
            let prompter = RecordingPrompter(.typeExpectedName)
            let outcome = try await setup.monitor.send(.endSession, to: target, listedIn: shown, on: setup.session, presenter: prompter)
            #expect(outcome == .sent)
            #expect(prompter.prompts.count == 1)
            states = try await statesUntilGone(target.key)
            _ = await running?.result
        }
        return states
    }

    /// A login without privileges sees what it lacks, for the list and for
    /// ending another session.
    func namesWhatTheLoginLacks(view: String, end: String?, grant: String) async throws {
        try await withClients(1) { clients in
            let listing = try await setup.monitor.listing(for: setup.session)
            #expect(listing.access.missingViewPrivilege == view)
            let login = try #require(listing.access.login)
            #expect(setup.session.dialect.activity?.grant(view, login) == grant)
            let other = listing.sessions.first { $0.id == (try? id(of: clients[0])) }
            #expect(other?.missingPrivilege == end)
        }
    }

    // MARK: Plans

    /// The plan of what a client runs, read while the user's own connection
    /// is busy, and that it has none any more once the client is gone.
    /// `run` runs for longer than a test and `statement` is its text.
    func planOfARunningStatement(
        in config: ConnectionConfig? = nil, _ statement: String, own: String, names table: String,
        run: @escaping @Sendable (any DriverConnection) async throws -> Void
    ) async throws -> RunningPlan {
        let client = try await Self.connect(config ?? self.config)
        let session = setup.session
        let busy = Task { try await ProcessMonitorScenario.rows(QueryService.execute(own, on: session, autoLimit: nil)) }
        let running = Task { try await run(client) }
        let router = PlanRouter()
        var result: Result<RunningPlan, any Error>
        do {
            let mainID = try id(of: session.connection)
            _ = try await listing(mainID) { $0.runsStatement && $0.query.contains(own) }
            let (shown, target) = try await listing(id(of: client)) { $0.runsStatement && $0.query.contains(statement) }
            let source = try #require(session.dialect.activity?.plan)
            #expect(ServerActivityMonitor.mayHavePlan(target, from: source, driver: session.config.driver))
            let plan = try await setup.monitor.plan(of: target, listedIn: shown, on: session, through: router)
            let after = try await setup.monitor.listing(for: session).sessions
            #expect(after.first { $0.id == mainID }?.query.contains(own) == true, "the plan waited for the user's statement")
            guard case .plan? = PlanReader.read(plan.raw, statement: target.query, objects: [], driver: session.config.driver) else {
                throw ConformanceFailure("\(plan.raw)")
            }
            #expect(plan.raw.rows.first?.first?.displayString?.contains(table) == true, "\(plan.raw.rows)")

            let ended = try await setup.monitor.send(
                .endSession, to: target, listedIn: shown, on: session, presenter: RecordingPrompter(.typeExpectedName)
            )
            #expect(ended == .sent)
            _ = await running.result
            // MySQL can list the session until its thread is gone.
            _ = try await ProcessMonitorScenario.listing(of: setup) { !$0.sessions.contains { $0.key == target.key } }
            await #expect(throws: RunningPlanError.finished) {
                _ = try await setup.monitor.plan(of: target, listedIn: shown, on: session, through: router)
            }
            result = .success(plan)
        } catch { result = .failure(error) }
        session.connection.cancelCurrentQuery()
        _ = await busy.result
        await client.close()
        await router.closeAll()
        return try result.get()
    }

    // MARK: Blocking

    /// A session of the limited login itself waits for one it may not see.
    /// `hold` runs on the administrator's session and `wait` on the login's.
    func aBlockerTheLoginMayNotSeeIsHidden(
        of login: String, allow: [String], hold: [String], wait: String, release: String
    ) async throws {
        let waiter = try await Self.connect(config.withLogin(login, password: Self.password))
        var failure: (any Error)?
        do {
            try await withClients(1) { clients in
                for statement in allow { try await Self.execute(statement, on: clients[0]) }
                for statement in hold { try await Self.execute(statement, on: clients[0]) }
                let (holder, waiting) = (try id(of: clients[0]), try id(of: waiter))
                let blocked = Task { try await Self.execute(wait, on: waiter) }
                let (shown, _) = try await listing(waiting) { $0.waitsForLock }
                #expect(shown.access.missingViewPrivilege != nil)
                let waits = try #require(shown.lockWaits).of([waiting])
                let own = shown.sessions.filter { [holder, waiting].contains($0.id) }
                let tree = BlockingTree(sessions: own, waits: waits, access: shown.access)
                #expect(tree.blockedCount == 1)
                let top = try #require(tree.rows.first)
                if waits.omitsTableLocks {
                    #expect(top.subject == .hidden)
                } else if shown.access.leavesOutSessions {
                    #expect(top.subject == .concealed(holder))
                } else {
                    #expect(top.subject == .session(holder))
                    let listed = own.first { $0.id == holder }
                    #expect(listed?.state == .unknown && listed?.rawState == "")
                }
                try await Self.execute(release, on: clients[0])
                try await blocked.value
            }
        } catch { failure = error }
        await waiter.close()
        if let failure { throw failure }
    }

    /// The tree of these sessions and what they wait for.
    func blocking(in listing: ServerActivityListing, among ids: [ServerSessionID]) throws -> (tree: BlockingTree, waits: LockWaits) {
        let own = Set(ids)
        let waits = try #require(listing.lockWaits).of(own)
        return (BlockingTree(sessions: listing.sessions.filter { own.contains($0.id) }, waits: waits), waits)
    }

    /// A changed a row and sits idle, B changed another one and waits for
    /// A's, C waits for B's.
    func chainIsReadAsATree() async throws {
        let open = try begin()
        try await withClients(3) { clients in
            let ids = try clients.map { try id(of: $0) }
            let (a, b, c) = (clients[0], clients[1], clients[2])
            try await Self.execute(open, on: a)
            try await Self.execute("UPDATE \(table) SET v = 1 WHERE id = 1", on: a)
            try await Self.execute(open, on: b)
            try await Self.execute("UPDATE \(table) SET v = 1 WHERE id = 2", on: b)
            let second = Task { try await Self.execute("UPDATE \(table) SET v = 2 WHERE id = 1", on: b) }
            _ = try await listing(ids[1]) { $0.waitsForLock }
            let third = Task { try await Self.execute("UPDATE \(table) SET v = 3 WHERE id = 2", on: c) }
            let (shown, last) = try await listing(ids[2]) { $0.waitsForLock }
            #expect(last.state == .waiting)
            let first = ids[0]
            let holder = try #require(shown.sessions.first { $0.id == first })
            #expect(holder.state == .idleInTransaction && holder.transactionAge != nil)

            let (tree, waits) = try blocking(in: shown, among: ids)
            #expect(tree.rows.map(\.subject) == ids.map { BlockingTree.Subject.session($0) })
            #expect(tree.rows.map(\.parent) == [nil, 0, 1])
            #expect(tree.rows.map(\.behind) == [2, 1, 0])
            for wait in waits.waits {
                #expect(wait.lock == "row" && wait.object?.hasSuffix(".t") == true, "\(wait)")
            }

            try await Self.execute("ROLLBACK", on: a)
            try await second.value
            try await Self.execute("ROLLBACK", on: b)
            try await third.value
        }
    }

    /// Someone reads a table in an open transaction, a second changes the
    /// table, and a third wants to read it.
    func changeOfATableIsReported(alter: String) async throws {
        try await withClients(3) { clients in
            let ids = try clients.map { try id(of: $0) }
            try await Self.execute(begin(), on: clients[0])
            try await Self.execute("UPDATE \(table) SET v = 1 WHERE id = 1", on: clients[0])
            let change = Task { try await Self.execute(alter, on: clients[1]) }
            _ = try await listing(ids[1]) { $0.waitsForLock }
            let read = Task { try await Self.execute("SELECT * FROM \(table)", on: clients[2]) }
            let (shown, _) = try await listing(ids[2]) { $0.waitsForLock }
            let (tree, waits) = try blocking(in: shown, among: ids)
            if waits.omitsTableLocks {
                #expect(tree.rows.first?.subject == .unreported)
            } else {
                #expect(tree.rows.map(\.subject) == ids.map { BlockingTree.Subject.session($0) })
                #expect(waits.waits.allSatisfy { $0.lock == "table" && $0.object?.hasSuffix(".t") == true })
            }
            // The change does not wait for the reader that came after it.
            #expect(!waits.waits.contains { $0.waiter == ids[1] && $0.blocker == .session(ids[2]) })
            #expect(tree.blockedCount == 2)
            try await Self.execute("ROLLBACK", on: clients[0])
            try await change.value
            try await read.value
        }
    }

    /// A transaction prepared for two-phase commit whose session is gone.
    /// `name` is nil where the server does not tell the name it was given.
    func preparedTransactionIsNamed(prepare: [String], finish: String, name: String?) async throws {
        try await withClients(3) { clients in
            for statement in prepare { try await Self.execute(statement, on: clients[0]) }
            await clients[0].close()
            let waiter = try id(of: clients[1])
            let waiting = Task { try await Self.execute("UPDATE \(table) SET v = 3 WHERE id = 4", on: clients[1]) }
            var shown: ServerActivityListing?
            var failure: (any Error)?
            do {
                shown = try await ProcessMonitorScenario.listing(of: setup) { listing in
                    listing.lockWaits?.waits.contains { $0.waiter == waiter } == true
                }
            } catch { failure = error }
            // It outlives its session, so it is undone whatever was read.
            try await Self.execute(finish, on: clients[2])
            try await waiting.value
            if let failure { throw failure }
            let blockers = shown?.lockWaits?.of([waiter]).waits.map(\.blocker) ?? []
            #expect(blockers.count == 1)
            guard case .prepared(let named)? = blockers.first else {
                Issue.record("\(blockers)")
                return
            }
            #expect(named == name)
        }
    }
}

private extension LockWaits {
    /// The waits of these sessions only: others use the server too.
    func of(_ ids: Set<ServerSessionID>) -> LockWaits {
        var some = self
        some.waits = waits.filter { ids.contains($0.waiter) }
        return some
    }
}

extension ConnectionConfig {
    func withLogin(_ login: String, password: String) -> ConnectionConfig {
        ConnectionConfig(driver: driver, name: name, host: host, port: port, username: login, password: password, database: database)
    }
}

@Suite("Activity on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty), .timeLimit(.minutes(5)))
struct ActivityPostgresTests {
    @Test(arguments: TestServer.postgresFamily)
    func aChangedIdleSessionShowsItsTransaction(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { try await $0.aChangedIdleSessionShowsItsTransaction() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func cancellingKeepsTheSession(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { try await $0.cancelKeepsTheSession(sleep: "SELECT pg_sleep(60)") }
    }

    /// A superuser's session is out of reach for any privilege there is to
    /// give, so none is recommended.
    @Test(arguments: TestServer.postgresFamily)
    func missingPrivilegesAreNamed(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .postgres, as: login) {
            try await $0.namesWhatTheLoginLacks(
                view: "pg_read_all_stats", end: "superuser", grant: "GRANT pg_read_all_stats TO \"\(login)\";"
            )
        }
        #expect(PostgresDialect().activity?.grant("superuser", login) == nil)
    }

    @Test(arguments: TestServer.postgresFamily)
    func aSessionShownWithoutItsStartIsOutOfReach(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .postgres, as: login) { try await $0.aSessionShownWithoutItsStartIsOutOfReach(of: login) }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aBlockerTheLoginMayNotSeeIsHidden(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .postgres, as: login) { scene in
            try await scene.aBlockerTheLoginMayNotSeeIsHidden(
                of: login, allow: ["GRANT USAGE ON SCHEMA \(scene.name) TO \(login)", "GRANT SELECT, UPDATE ON \(scene.table) TO \(login)"],
                hold: ["BEGIN", "UPDATE \(scene.table) SET v = 1 WHERE id = 1"],
                wait: "UPDATE \(scene.table) SET v = 2 WHERE id = 1", release: "ROLLBACK"
            )
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aChainOfWaitersIsReadAsATree(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { try await $0.chainIsReadAsATree() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func waitingForAChangeOfTheTableIsReported(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { scene in
            try await scene.changeOfATableIsReported(alter: "ALTER TABLE \(scene.table) ADD z int")
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aPreparedTransactionIsNamed(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { scene in
            try await scene.preparedTransactionIsNamed(
                prepare: ["BEGIN", "UPDATE \(scene.table) SET v = 9 WHERE id = 4", "PREPARE TRANSACTION '\(scene.name)'"],
                finish: "ROLLBACK PREPARED '\(scene.name)'", name: scene.name
            )
        }
    }
}

extension ActivityPostgresTests {
    /// The table is only in the other database, so that a plan made
    /// anywhere else fails. The server lists a placeholder and not its
    /// value.
    @Test(arguments: TestServer.postgresFamily)
    func aStatementOfAnotherDatabaseIsEstimatedThere(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { scene in
            let other = scene.config.withDatabase("\(scene.name)_b")
            let admin = try await ActivityScene.connect(scene.config)
            var failure: (any Error)?
            do {
                try await ActivityScene.execute("CREATE DATABASE \(scene.name)_b", on: admin)
                let maker = try await ActivityScene.connect(other)
                try await ActivityScene.execute("CREATE TABLE only_here AS SELECT 1 AS id", on: maker)
                await maker.close()
                let statement = "SELECT pg_sleep(60) FROM only_here WHERE id = $1"
                let plan = try await scene.planOfARunningStatement(
                    in: other, statement, own: "SELECT pg_sleep(61)", names: "only_here"
                ) { client in
                    let client = try #require(client as? any ReadOnlyExecuting)
                    try await client.prepareReadOnly()
                    for try await _ in client.executeReadOnly(statement, parameters: [.int(1)], timeout: .seconds(90)) {}
                }
                #expect(plan.kind == .estimate(withoutValues: true))
                #expect(plan.searchPath == "public")
            } catch { failure = error }
            try? await ActivityScene.execute("DROP DATABASE IF EXISTS \(scene.name)_b WITH (FORCE)", on: admin)
            await admin.close()
            if let failure { throw failure }
        }
    }

    /// The server does not tell the search path of another session, so an
    /// estimate says which one it used, and so does its failure.
    @Test(arguments: TestServer.postgresFamily)
    func aTableThatOnlyTheSessionFindsIsExplained(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { scene in
            try await scene.withClients(1) { clients in
                let schema = "\(scene.name)_s"
                for sql in ["CREATE SCHEMA \(schema)", "SET search_path TO \(schema)", "CREATE TABLE only_there AS SELECT 1 AS id"] {
                    try await ActivityScene.execute(sql, on: clients[0])
                }
                let running = Task { try await ActivityScene.execute("SELECT pg_sleep(60) FROM only_there", on: clients[0]) }
                let (shown, target) = try await scene.listing(scene.id(of: clients[0])) { $0.runsStatement && $0.query.contains("only_there") }
                let router = PlanRouter()
                let error = await #expect(throws: RunningPlanError.self) {
                    _ = try await scene.setup.monitor.plan(of: target, listedIn: shown, on: scene.setup.session, through: router)
                }
                if case .unknownName(let message, "public")? = error { #expect(message.contains("only_there")) } else {
                    Issue.record("\(String(describing: error))")
                }
                await router.closeAll()
                clients[0].cancelCurrentQuery()
                _ = await running.result
                try await ActivityScene.execute("DROP SCHEMA \(schema) CASCADE", on: clients[0])
            }
        }
    }

    /// The part that is listed would be a statement of its own.
    @Test(arguments: TestServer.postgresFamily)
    func aStatementThatWasCutOffHasNoPlan(server: TestServer) async throws {
        try await ActivityScene.run(server, .postgres) { scene in
            try await scene.withClients(1) { clients in
                let statement = "SELECT pg_sleep(60), '\(String(repeating: "é", count: 40))' AS a -- \(String(repeating: "é", count: 2_000))\n, 1"
                let running = Task { try await ActivityScene.execute(statement, on: clients[0]) }
                let (shown, target) = try await scene.listing(scene.id(of: clients[0])) { $0.runsStatement && $0.query.contains("pg_sleep(60)") }
                #expect(target.query.utf8.count < statement.utf8.count)
                let router = PlanRouter()
                await #expect(throws: RunningPlanError.cutOff) {
                    _ = try await scene.setup.monitor.plan(of: target, listedIn: shown, on: scene.setup.session, through: router)
                }
                await router.closeAll()
                clients[0].cancelCurrentQuery()
                _ = await running.result
            }
        }
    }
}

@Suite("Activity on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty), .timeLimit(.minutes(5)))
struct ActivityMySQLTests {
    @Test(arguments: TestServer.mysqlFamily)
    func aChangedIdleSessionShowsItsTransaction(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { try await $0.aChangedIdleSessionShowsItsTransaction() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func cancellingKeepsTheSession(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { try await $0.cancelKeepsTheSession(sleep: "SELECT SLEEP(60)") }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func agesDoNotFollowTheTimeZoneOfTheSession(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { try await $0.agesDoNotFollowTheTimeZoneOfTheSession() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func thePlanARunningStatementUsesIsRead(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            let statement = "SELECT id, SLEEP(60) FROM t WHERE v = 0"
            let plan = try await scene.planOfARunningStatement(statement, own: "SELECT SLEEP(61)", names: "\"t\"") {
                try await ActivityScene.execute(statement, on: $0)
            }
            #expect(plan.kind == .inUse)
        }
    }

    /// Of a long statement the list has the beginning, which is enough to ask
    /// for its plan and to cancel it. The 1,024th byte is the second of a
    /// character, then the first of one, then a character of its own. The
    /// newer table marks the cut itself, in place of the last three characters.
    @Test(arguments: TestServer.mysqlFamily)
    func theBeginningOfALongStatementIsListed(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            for text in ["ế", "Giao hàng ở Huế trước buổi tối. ", "x"] {
                try await scene.withClients(1) { clients in
                    let statement = "SELECT id, SLEEP(60), '\(String(repeating: text, count: 6_000 / text.count))' FROM t WHERE v = 0"
                    let running = Task { try await ActivityScene.execute(statement, on: clients[0]) }
                    let (shown, target) = try await scene.listing(scene.id(of: clients[0])) { $0.runsStatement && $0.query.contains("SLEEP(60)") }
                    if shown.access.source == "performance_schema.processlist" {
                        #expect(target.query == String(ActivityScene.firstKilobyte(of: statement).dropLast(3)) + "...")
                    } else {
                        #expect(target.query == statement.prefix(4_000) + "…")
                    }
                    let router = PlanRouter()
                    let plan = try? await scene.setup.monitor.plan(of: target, listedIn: shown, on: scene.setup.session, through: router)
                    #expect(plan?.kind == .inUse)
                    await router.closeAll()
                    try await scene.cancel(target, listedIn: shown)
                    _ = await running.result
                }
            }
        }
    }

    /// Both tables have the sessions of the clients, and say the same of them.
    /// What else runs on the server changes between the two reads.
    @Test(arguments: TestServer.mysqlFamily)
    func bothTablesListTheSameSessions(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            try await scene.withClients(3) { clients in
                try await ActivityScene.execute(scene.begin(), on: clients[1])
                try await ActivityScene.execute("UPDATE t SET v = 1 WHERE id = 1", on: clients[1])
                let running = Task { try await ActivityScene.execute("SELECT SLEEP(60)", on: clients[2]) }
                let ids = try clients.map { try scene.id(of: $0) }
                // A read of the transactions can be answered with an earlier one.
                _ = try await scene.listing(ids[1]) { $0.transactionAge != nil }
                let (shown, _) = try await scene.listing(ids[2]) { $0.runsStatement && $0.query.contains("SLEEP(60)") }
                let isNewer = !server.label.contains("MARIADB")
                #expect(shown.access.source == (isNewer ? "performance_schema.processlist" : "information_schema.PROCESSLIST"))
                #expect(shown.access.missingViewPrivilege == nil && shown.access.listFailure == nil)

                let older = try await scene.sessionsOfTheOlderTable(through: clients[0])
                for id in ids.dropFirst() {
                    let new = try #require(shown.sessions.first { $0.id == id }), old = try #require(older.first { $0.id == id })
                    #expect(new.state == old.state && new.rawState == old.rawState && new.query == old.query)
                    #expect(new.user == old.user && new.database == old.database && new.clientAddress == old.clientAddress)
                    #expect((new.transactionAge == nil) == (old.transactionAge == nil))
                }
                try await scene.cancel(try #require(shown.sessions.first { $0.id == ids[2] }), listedIn: shown)
                _ = await running.result
            }
        }
    }

    /// The server converts the text from the character set of its client. The
    /// two bytes of "é" are other letters in these, as the older table says.
    @Test(arguments: TestServer.mysqlFamily)
    func aStatementReadsAsItsClientMeantIt(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            for characterSet in ["latin1", "gbk"] {
                try await scene.withClients(2) { clients in
                    try await ActivityScene.execute("SET SESSION character_set_client = '\(characterSet)'", on: clients[1])
                    let running = Task { try await ActivityScene.execute("SELECT SLEEP(60), 'Café'", on: clients[1]) }
                    let id = try scene.id(of: clients[1])
                    let (shown, target) = try await scene.listing(id) { $0.runsStatement && $0.query.contains("SLEEP(60)") }
                    let older = try await scene.sessionsOfTheOlderTable(through: clients[0]).first { $0.id == id }
                    #expect(target.query == older?.query && target.query.hasSuffix("'"), "\(characterSet)")
                    try await scene.cancel(target, listedIn: shown)
                    _ = await running.result
                }
            }
        }
    }

    /// The newer table has only the bytes of a prepared statement. PREPARE
    /// converts its text to the character set of the connection, in which "é"
    /// is one byte that UTF-8 does not have.
    @Test(arguments: TestServer.mysqlFamily)
    func aPreparedStatementIsMarkedWhereItsEndCanBeMissing(server: TestServer) async throws {
        guard !server.label.contains("MARIADB") else { return }
        let short = "SELECT SLEEP(60)", long = "SELECT SLEEP(60), '\(String(repeating: "é", count: 2_000))'"
        let cases = [
            ("utf8mb4", "utf8mb4_bin", 0, short), ("utf8mb4", "utf8mb4_bin", 2_000, ActivityScene.firstKilobyte(of: long) + "…"),
            ("latin1", "latin1_bin", 2_000, "SELECT SLEEP(60), '…"), ("utf8mb4", "latin1_bin", 2_000, "SELECT SLEEP(60), '…"),
        ]
        try await ActivityScene.run(server, .mysql) { scene in
            for (characterSet, collation, count, expected) in cases {
                try await scene.withClients(1) { clients in
                    let text = count == 0
                        ? "'\(short)'" : "CONCAT('\(short), ''', REPEAT(CONVERT(0xC3A9 USING utf8mb4), \(count)), '''')"
                    let steps = [
                        "SET SESSION character_set_client = '\(characterSet)', SESSION collation_connection = '\(collation)'",
                        "SET @berry_text = \(text)", "PREPARE berry_held FROM @berry_text",
                    ]
                    for step in steps { try await ActivityScene.execute(step, on: clients[0]) }
                    let running = Task { try await ActivityScene.execute("EXECUTE berry_held", on: clients[0]) }
                    let (shown, target) = try await scene.listing(scene.id(of: clients[0])) { $0.runsStatement && $0.query.contains("SLEEP(60)") }
                    #expect(target.query == expected, "\(characterSet), \(collation)")
                    try await scene.cancel(target, listedIn: shown)
                    _ = await running.result
                }
            }
        }
    }

    /// What is off is named, and reading it turned nothing on.
    @Test(arguments: TestServer.mysqlFamily)
    func whatKeepsTheLocksOnTablesUnknownIsNamed(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            let settings = "SELECT @@performance_schema, (SELECT COUNT(*) FROM performance_schema.setup_instruments WHERE ENABLED = 'YES')"
            let connection = scene.setup.session.connection
            let before = try await ProcessMonitorScenario.rows(connection.execute(settings))
            // The monitor asks only while a session waits for a lock.
            let waits = await DialectActivityProvider(dialect: scene.setup.session.dialect)
                .lockWaits(MonitorQuerying(session: scene.setup.session, connection: connection))
            #expect(waits.isRead)
            #expect(waits.omitsTableLocks == (waits.tableLockSwitch != nil))
            if before.first?.first?.displayString == "0" { #expect(waits.tableLockSwitch == .performanceSchema) }
            #expect(try await ProcessMonitorScenario.rows(connection.execute(settings)) == before)
        }
    }

    /// Only the sessions of the same user are listed without PROCESS.
    @Test(arguments: TestServer.mysqlFamily)
    func missingPrivilegesAreNamed(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .mysql, as: login) {
            try await $0.namesWhatTheLoginLacks(view: "PROCESS", end: nil, grant: "GRANT PROCESS ON *.* TO `\(login)`@`%`;")
        }
    }

    /// The newer table is open to everybody, the texts of its statements are
    /// not. The monitor signs in for its first list, after the privilege is
    /// gone.
    @Test(arguments: TestServer.mysqlFamily)
    func aLoginThatMayNotReadTheTextsGetsTheOlderList(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .mysql, as: login) { scene in
            try await scene.withClients(1) { clients in
                // Signing in names the database.
                let database = try #require(server.database)
                try await ActivityScene.execute("GRANT SELECT ON `\(database)`.* TO '\(login)'@'%'", on: clients[0])
                try await ActivityScene.execute("REVOKE SELECT ON *.* FROM '\(login)'@'%'", on: clients[0])
                let own = try await ActivityScene.connect(scene.setup.config)
                let statement = "SELECT SLEEP(60), '\(String(repeating: "x", count: 2_000))'"
                let running = Task { try await ActivityScene.execute(statement, on: own) }
                do {
                    let (shown, target) = try await scene.listing(scene.id(of: own)) { $0.runsStatement && $0.query.contains("SLEEP(60)") }
                    #expect(shown.access.source == "information_schema.PROCESSLIST" && shown.access.listFailure == nil)
                    #expect(target.query == statement)
                    try await scene.cancel(target, listedIn: shown)
                } catch {
                    Issue.record(error)
                    own.cancelCurrentQuery()
                }
                _ = await running.result
                await own.close()
            }
        }
    }

    /// MySQL takes a killed session off its process list before its
    /// transaction is undone. The rows are many and wide, so that undoing
    /// them takes several looks at the list: MySQL 8.4.13 and MariaDB
    /// 11.8.10 undid half as many in 0.3 s.
    @Test(arguments: TestServer.mysqlFamily)
    func anEndedSessionIsListedUntilItsChangesAreUndone(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            let double = "INSERT INTO big (v, p) SELECT v, p FROM big"
            let states = try await scene.endingALargeTransactionIsSeenThrough(
                fill: [
                    "CREATE TABLE big (id int AUTO_INCREMENT PRIMARY KEY, v int, p varchar(300))",
                    "INSERT INTO big (v, p) VALUES (0, REPEAT('x', 300))",
                ] + Array(repeating: double, count: 18),
                update: "UPDATE big SET v = v + 1, p = REPEAT('y', 300)"
            )
            #expect(states.contains { $0.state == .undoing }, "\(states.map(\.rawState))")
        }
    }

    /// A wait for a table shows in the login's own session. One for a row
    /// does not without PROCESS: the session reads as running.
    @Test(arguments: TestServer.mysqlFamily)
    func aBlockerTheLoginMayNotSeeIsHidden(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .mysql, as: login) { scene in
            try await scene.aBlockerTheLoginMayNotSeeIsHidden(
                of: login, allow: [], hold: ["LOCK TABLES t WRITE"], wait: "SELECT * FROM t", release: "UNLOCK TABLES"
            )
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aChainOfWaitersIsReadAsATree(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { try await $0.chainIsReadAsATree() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func waitingForAChangeOfTheTableIsReported(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            try await scene.changeOfATableIsReported(alter: "ALTER TABLE \(scene.table) ADD z int")
        }
    }

    /// The servers have its InnoDB number and not its XA name, which
    /// `XA RECOVER` lists.
    @Test(arguments: TestServer.mysqlFamily)
    func aPreparedTransactionIsNamed(server: TestServer) async throws {
        try await ActivityScene.run(server, .mysql) { scene in
            let xa = "'\(scene.name)'"
            try await scene.preparedTransactionIsNamed(
                prepare: ["XA START \(xa)", "UPDATE t SET v = 9 WHERE id = 4", "XA END \(xa)", "XA PREPARE \(xa)"],
                finish: "XA ROLLBACK \(xa)", name: nil
            )
        }
    }
}

/// `.serialized` for the reason `ProcessMonitorSQLServerTests` gives.
@Suite("Activity on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty), .timeLimit(.minutes(5)))
struct ActivitySQLServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aChangedIdleSessionShowsItsTransaction(server: TestServer) async throws {
        try await ActivityScene.run(server, .sqlserver) { try await $0.aChangedIdleSessionShowsItsTransaction() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func missingPrivilegesAreNamed(server: TestServer) async throws {
        let login = "berry_low_\(UUID().uuidString.prefix(8).lowercased())"
        try await ActivityScene.run(server, .sqlserver, as: login) {
            try await $0.namesWhatTheLoginLacks(view: "VIEW SERVER STATE", end: nil, grant: "GRANT VIEW SERVER STATE TO [\(login)];")
        }
    }

    /// The statement waits for a row, which keeps it running. It is the
    /// second of its batch.
    @Test(arguments: TestServer.sqlServerFamily)
    func thePlanARunningStatementUsesIsRead(server: TestServer) async throws {
        try await ActivityScene.run(server, .sqlserver) { scene in
            try await scene.withClients(1) { clients in
                try await ActivityScene.execute(scene.begin(), on: clients[0])
                try await ActivityScene.execute("UPDATE t SET v = 1 WHERE id = 1", on: clients[0])
                let statement = "DECLARE @a int = 0; SELECT * FROM t WHERE v >= @a"
                let plan = try await scene.planOfARunningStatement(statement, own: "WAITFOR DELAY '00:01:01'", names: "[t]") {
                    try await ActivityScene.execute(statement, on: $0)
                }
                #expect(plan.kind == .inUse)
                #expect(plan.raw.rows.first?.first?.displayString?.contains("DECLARE") == false)
            }
        }
    }

    /// SQL Server says that it undoes a session's changes only through the
    /// session's request, so the session runs a statement when it is ended.
    /// Verified against SQL Server 2022 CU28: ended while it waits in
    /// `WAITFOR`, its request takes the status "rollback" with a rising
    /// `percent_complete`; ended while idle in its transaction, it has no
    /// request and stays listed as an idle session until it is gone.
    @Test(arguments: TestServer.sqlServerFamily)
    func theProgressOfUndoingIsReported(server: TestServer) async throws {
        try await ActivityScene.run(server, .sqlserver) { scene in
            let states = try await scene.endingALargeTransactionIsSeenThrough(
                fill: [
                    "CREATE TABLE big (id int IDENTITY PRIMARY KEY, v int, p char(300))",
                    "INSERT INTO big (v, p) SELECT TOP 200000 1, 'x' FROM sys.all_columns a CROSS JOIN sys.all_columns b",
                ],
                update: "UPDATE big SET v = v + 1, p = 'y'", during: "WAITFOR DELAY '00:01:00'"
            )
            let undoing = states.filter { $0.state == .undoing }
            #expect(!undoing.isEmpty, "\(states.map(\.rawState))")
            #expect(undoing.contains { $0.progress != nil })
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aChainOfWaitersIsReadAsATree(server: TestServer) async throws {
        try await ActivityScene.run(server, .sqlserver) { try await $0.chainIsReadAsATree() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func waitingForAChangeOfTheTableIsReported(server: TestServer) async throws {
        try await ActivityScene.run(server, .sqlserver) { scene in
            try await scene.changeOfATableIsReported(alter: "ALTER TABLE \(scene.table) ADD z int")
        }
    }
}
