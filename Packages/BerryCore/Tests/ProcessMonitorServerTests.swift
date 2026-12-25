import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverMySQL

/// The Processes view's reads and kills on real servers from
/// Tests/docker/compose.yml; each suite is skipped when its variable is
/// unset.
enum ProcessMonitorScenario {
    struct Setup: Sendable {
        let manager: ConnectionManager
        let session: Session
        let pool: MetadataConnections
        let monitor: ServerActivityMonitor
        let config: ConnectionConfig

        func close() async {
            await pool.closeAll()
            await manager.close(session.id)
        }
    }

    static func open(_ server: TestServer, driver: DriverID) async throws -> Setup {
        let config = ConnectionConfig(
            driver: driver, name: "processes", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let pool = MetadataConnections(purpose: .monitor)
        return Setup(
            manager: manager, session: session, pool: pool,
            monitor: ServerActivityMonitor(connections: pool), config: config
        )
    }

    static func rows(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case .rows(let batch) = event { rows.append(contentsOf: batch) }
        }
        return rows
    }

    static func sessionID(of connection: any DriverConnection) throws -> ServerSessionID {
        try #require((connection as? any ServerSessionIdentifying)?.serverSessionID)
    }

    /// Reads the list until `condition` holds for it, for up to 20 seconds:
    /// a statement sent a moment ago is not on the server's list yet.
    static func listing(
        of setup: Setup, where condition: (ServerActivityListing) -> Bool
    ) async throws -> ServerActivityListing {
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let listing = try await setup.monitor.listing(for: setup.session)
            if condition(listing) { return listing }
            guard ContinuousClock.now < deadline else {
                throw ConformanceFailure("the server's list never showed the expected session: \(listing.sessions)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A statement of the user's runs for five seconds on the session's own
    /// connection while the list is read five times. The statement must run
    /// to its end: `finished` says whether its rows are those of a
    /// statement that was not interrupted. The list shows it as the app's
    /// main connection and never shows the monitor's own session.
    static func reloadFiveTimesWhileAStatementRuns(
        _ server: TestServer, driver: DriverID, sleep: String, finished: @Sendable ([[BerryValue]]) -> Bool
    ) async throws {
        let setup = try await open(server, driver: driver)
        var failure: (any Error)?
        var running: Task<[[BerryValue]], any Error>?
        do {
            let mainID = try sessionID(of: setup.session.connection)
            let monitorID = try sessionID(of: try await setup.pool.connection(for: setup.session))
            let session = setup.session
            let clock = ContinuousClock()
            let started = clock.now
            let statement = Task {
                try await rows(QueryService.execute(sleep, on: session, autoLimit: nil))
            }
            running = statement
            var readings = [
                try await self.listing(of: setup) { listing in
                    listing.sessions.contains { $0.id == mainID && $0.query.contains(sleep) }
                },
            ]
            for _ in 0..<5 {
                readings.append(try await setup.monitor.listing(for: setup.session))
            }
            let result = try await statement.value
            let elapsed = clock.now - started

            #expect(finished(result), "the statement was interrupted: \(result)")
            #expect(elapsed >= .milliseconds(4_900), "the statement ended after \(elapsed)")
            for reading in readings {
                let main = try #require(reading.sessions.first { $0.id == mainID })
                #expect(main.ownRole == .main)
                #expect(!reading.sessions.contains { $0.id == monitorID })
            }
            // The statement's start is read by the server's clock, which
            // the test servers share with this machine.
            let main = try #require(readings[0].sessions.first { $0.id == mainID })
            let start = try #require(main.statementStartedAt)
            #expect(abs(start.timeIntervalSinceNow) < 300, "statement start read as \(start)")
        } catch {
            failure = error
        }
        // Closing the session under its statement would abort the process on
        // MySQL (see `ProcessMonitorMySQLTests`) and hide `failure`.
        _ = await running?.result
        await setup.close()
        if let failure { throw failure }
    }

    /// Another client's session is ended through the confirmation, and the
    /// app's own main session is refused without one. `hold` runs `sleep` on
    /// the other client's connection.
    static func endAnotherSessionAndRefuseOwn(
        _ server: TestServer, driver: DriverID, connect: @Sendable (ConnectionConfig) async throws -> any DriverConnection,
        hold: @escaping @Sendable (any DriverConnection, String) async throws -> Void,
        sleep: String, ownSleep: String, killStatement: @Sendable (ServerSessionID) -> String
    ) async throws {
        let setup = try await open(server, driver: driver)
        var failure: (any Error)?
        var other: (any DriverConnection)?
        var own: Task<Void, Never>?
        do {
            let victim = try await connect(setup.config)
            other = victim
            let victimID = try sessionID(of: victim)
            let mainID = try sessionID(of: setup.session.connection)
            let session = setup.session
            let running = Task { _ = try? await hold(victim, sleep) }
            own = Task { _ = try? await rows(QueryService.execute(ownSleep, on: session, autoLimit: nil)) }

            let shown = try await self.listing(of: setup) { listing in
                listing.sessions.contains { $0.id == victimID && $0.query.contains(sleep) }
                    && listing.sessions.contains { $0.id == mainID }
            }
            let target = try #require(shown.sessions.first { $0.id == victimID })
            #expect(target.ownRole == nil)
            let mine = try #require(shown.sessions.first { $0.id == mainID })
            #expect(mine.ownRole == .main)

            let refusing = RecordingPrompter(.typeExpectedName)
            await #expect(throws: SessionActionError.ownSession) {
                _ = try await setup.monitor.send(.endSession, to: mine, listedIn: shown, on: setup.session, presenter: refusing)
            }
            #expect(refusing.prompts.isEmpty)

            let prompter = RecordingPrompter(.typeExpectedName)
            let outcome = try await setup.monitor.send(
                .endSession, to: target, listedIn: shown, on: setup.session, presenter: prompter
            )
            #expect(outcome == .sent)
            #expect(prompter.prompts.count == 1)
            #expect(prompter.prompts.first?.session == target)
            #expect(prompter.prompts.first?.operations.map(\.display) == [killStatement(victimID)])

            _ = try await self.listing(of: setup) { listing in
                !listing.sessions.contains { $0.id == victimID }
            }
            running.cancel()
        } catch {
            failure = error
        }
        // Closing the session under its statement would abort the process on
        // MySQL (see `ProcessMonitorMySQLTests`) and hide `failure`.
        await own?.value
        // Not awaited: the server ended this connection's session.
        if let other { Task { await other.close() } }
        await setup.close()
        if let failure { throw failure }
    }
}

@Suite("Process monitor on Postgres", .serialized, .enabled(if: TestServer.postgres != nil))
struct ProcessMonitorPostgresTests {
    @Test func reloadingFiveTimesLeavesTheUsersStatementRunning() async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ProcessMonitorScenario.reloadFiveTimesWhileAStatementRuns(
            try #require(TestServer.postgres), driver: .postgres, sleep: "SELECT pg_sleep(5)",
            finished: { $0.count == 1 }
        )
    }

    @Test func anotherSessionIsEndedAndTheAppsOwnIsRefused() async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ProcessMonitorScenario.endAnotherSessionAndRefuseOwn(
            try #require(TestServer.postgres), driver: .postgres,
            connect: { try await PostgresDriver().connect($0) },
            hold: { _ = try await ProcessMonitorScenario.rows($0.execute($1)) },
            sleep: "SELECT pg_sleep(60)", ownSleep: "SELECT pg_sleep(3)",
            killStatement: { "SELECT pg_terminate_backend(\($0.text))" }
        )
    }

    /// The main connection is listed under its name, also after the driver
    /// has connected again to change database, and a privilege check under
    /// another.
    @Test func theMainConnectionIsNamedOnPostgres() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let setup = try await ProcessMonitorScenario.open(try #require(TestServer.postgres), driver: .postgres)
        let name = "SELECT application_name FROM pg_stat_activity WHERE pid = pg_backend_pid()"
        var failure: (any Error)?
        do {
            let main = setup.session.connection
            #expect(try await ProcessMonitorScenario.rows(main.execute(name)) == [[.text("BerryDB")]])
            let mainID = try ProcessMonitorScenario.sessionID(of: main)
            let listing = try await ProcessMonitorScenario.listing(of: setup) { listing in
                listing.sessions.contains { $0.id == mainID }
            }
            let listed = try #require(listing.sessions.first { $0.id == mainID })
            #expect(listed.application == "BerryDB")
            #expect(listed.ownRole == .main)

            try await main.setDatabase("postgres")
            #expect(try await ProcessMonitorScenario.rows(main.execute(name)) == [[.text("BerryDB")]])

            let check = try await setup.manager.open(setup.config, role: .privilegeCheck)
            let checked = try? await ProcessMonitorScenario.rows(check.connection.execute(name))
            await setup.manager.close(check.id)
            #expect(checked == [[.text("BerryDB privilege check")]])
        } catch {
            failure = error
        }
        await setup.close()
        if let failure { throw failure }
    }

    /// The monitor's session carries its name and a statement timeout, and
    /// the catalog connection its own name.
    @Test func theMonitorSessionIsNamedAndBounded() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let setup = try await ProcessMonitorScenario.open(try #require(TestServer.postgres), driver: .postgres)
        let catalog = MetadataConnections()
        var failure: (any Error)?
        do {
            let settings = "SELECT current_setting('application_name'), current_setting('statement_timeout')"
            let monitor = try await setup.pool.connection(for: setup.session)
            #expect(try await ProcessMonitorScenario.rows(monitor.execute(settings)) == [[.text("BerryDB monitor"), .text("15s")]])
            let metadata = try await catalog.connection(for: setup.session)
            #expect(try await ProcessMonitorScenario.rows(metadata.execute(settings)) == [[.text("BerryDB metadata"), .text("0")]])
        } catch {
            failure = error
        }
        await catalog.closeAll()
        await setup.close()
        if let failure { throw failure }
    }
}

@Suite("Process monitor on MySQL", .serialized, .enabled(if: TestServer.mysql != nil))
struct ProcessMonitorMySQLTests {
    /// `SLEEP()` answers 0 when it ran its time and 1 when it was
    /// interrupted
    /// (https://dev.mysql.com/doc/refman/8.4/en/miscellaneous-functions.html#function_sleep).
    @Test func reloadingFiveTimesLeavesTheUsersStatementRunning() async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await ProcessMonitorScenario.reloadFiveTimesWhileAStatementRuns(
            try #require(TestServer.mysql), driver: .mysql, sleep: "SELECT SLEEP(5)",
            finished: { $0 == [[.int(0)]] }
        )
    }

    /// The other client holds its statement through the text protocol.
    /// `execute(_:)` sends a prepared one, and mysql-nio 1.10.0 asserts in
    /// `MySQLQueryCommand.deinit` that the statement was closed. Its handler
    /// releases the command without closing the statement when the server
    /// ends the connection first, as KILL does, so in a debug build the
    /// assertion stops the whole test process (observed on MySQL 8.4.13,
    /// with and without TLS). No upstream issue covers this case. Go back to
    /// `execute(_:)` once a mysql-nio release no longer asserts for a
    /// statement whose connection closed.
    @Test func anotherSessionIsEndedAndTheAppsOwnIsRefused() async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await ProcessMonitorScenario.endAnotherSessionAndRefuseOwn(
            try #require(TestServer.mysql), driver: .mysql,
            connect: { try await MySQLDriver().connect($0) },
            hold: { connection, sleep in
                _ = try await #require(connection as? MySQLDriverConnection).queryAll(sleep)
            },
            sleep: "SELECT SLEEP(60)", ownSleep: "SELECT SLEEP(3)",
            killStatement: { "KILL \($0.text)" }
        )
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers, the reason `SQLServerConformanceTests`
/// runs its tests one at a time.
@Suite("Process monitor on SQL Server", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct ProcessMonitorSQLServerTests {
    private static func config(_ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: .sqlserver, name: "processes", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
    }

    /// The name given at connect is the `program_name` the server lists,
    /// which is how a session of the app's helper process is recognised,
    /// and the connection knows the session id the server lists it under.
    @Test func programNameCarriesTheApplicationName() async throws {
        let server = try #require(TestServer.sqlServer)
        let own = "SELECT program_name, CAST(session_id AS int) FROM sys.dm_exec_sessions WHERE session_id = @@SPID"

        let named = try await SQLServerDriver().connect(
            Self.config(server).withApplicationName(OwnServerSessions.mcpApplicationName)
        )
        var failure: (any Error)?
        do {
            let row = try #require(try await ProcessMonitorScenario.rows(named.execute(own)).first)
            #expect(row.first == .text(OwnServerSessions.mcpApplicationName))
            let listed = try #require(row.last?.displayString)
            #expect(try ProcessMonitorScenario.sessionID(of: named).text == listed)
        } catch {
            failure = error
        }
        await named.close()
        #expect((named as? any ServerSessionIdentifying)?.serverSessionID == nil)

        let plain = try await SQLServerDriver().connect(Self.config(server))
        do {
            let row = try #require(try await ProcessMonitorScenario.rows(plain.execute(own)).first)
            #expect(row.first == .text("BerryDB"))
        } catch {
            failure = failure ?? error
        }
        await plain.close()
        if let failure { throw failure }
    }

    /// The list runs on the monitor connection, shows a request of the
    /// app's main connection as its own, and reads its start and the
    /// session's login time.
    @Test func theListMarksTheAppsOwnRequest() async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let setup = try await ProcessMonitorScenario.open(try #require(TestServer.sqlServer), driver: .sqlserver)
        var failure: (any Error)?
        do {
            let mainID = try ProcessMonitorScenario.sessionID(of: setup.session.connection)
            let session = setup.session
            let longBatch = "WAITFOR DELAY '00:00:04' -- " + String(repeating: "a", count: 10_000)
            let waiting = Task {
                try await ProcessMonitorScenario.rows(
                    QueryService.execute(longBatch, on: session, autoLimit: nil)
                )
            }
            let listing = try await ProcessMonitorScenario.listing(of: setup) { listing in
                listing.sessions.contains { $0.id == mainID }
            }
            let main = try #require(listing.sessions.first { $0.id == mainID })
            #expect(main.ownRole == .main)
            #expect(main.application == "BerryDB")
            #expect(main.query == String(longBatch.prefix(4000)) + "…")
            #expect(main.key.start?.isEmpty == false)
            let start = try #require(main.statementStartedAt)
            #expect(abs(start.timeIntervalSinceNow) < 300, "statement start read as \(start)")
            let monitor = try await setup.pool.connection(for: setup.session)
            let program = try await ProcessMonitorScenario.rows(
                monitor.execute("SELECT program_name FROM sys.dm_exec_sessions WHERE session_id = @@SPID")
            )
            #expect(program == [[.text("BerryDB monitor")]])
            // The request runs to its end while the list is read.
            #expect(try await waiting.value.isEmpty)
        } catch {
            failure = error
        }
        await setup.close()
        if let failure { throw failure }
    }

    /// Another session's uncommitted DDL keeps its locks on the catalog's
    /// rows, and by default SQL Server waits for a lock without limit
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-lock-timeout-transact-sql).
    /// The reads are those of a harvest. In a database of its own, so that no
    /// other test's reads wait for these locks.
    @Test func aCatalogReadGivesUpOnALockedTable() async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let database = "berry_lock_\(UUID().uuidString.prefix(8))"
        let admin = try await SQLServerDriver().connect(Self.config(server))
        var failure: (any Error)?
        do {
            _ = try await ProcessMonitorScenario.rows(admin.execute("CREATE DATABASE \(database)"))
            try await Self.readALockedTable(Self.config(server).withDatabase(database))
        } catch {
            failure = error
        }
        _ = try? await ProcessMonitorScenario.rows(
            admin.execute("ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE")
        )
        _ = try? await ProcessMonitorScenario.rows(admin.execute("DROP DATABASE IF EXISTS \(database)"))
        await admin.close()
        if let failure { throw failure }
    }

    private static func readALockedTable(_ config: ConnectionConfig) async throws {
        let table = TableRef(database: "dbo", name: "held")
        let manager = ConnectionManager(), catalog = MetadataConnections(), monitor = MetadataConnections(purpose: .monitor)
        let session = try await manager.open(config)
        let holder = try await SQLServerDriver().connect(config)
        var failure: (any Error)?
        do {
            for statement in ["CREATE TABLE dbo.held (id int)", "BEGIN TRANSACTION", "ALTER TABLE dbo.held ADD note int"] {
                _ = try await ProcessMonitorScenario.rows(holder.execute(statement))
            }
            let introspector = try await catalog.connection(for: session).introspector
            // Lets the reads through when nothing bounds them: the driver
            // cannot end a call that waits.
            let release = Task {
                try await Task.sleep(nanoseconds: 40_000_000_000)
                _ = try await ProcessMonitorScenario.rows(holder.execute("ROLLBACK"))
            }
            // The session list meets the lock at the same time, through a
            // list of its own that reads the held table.
            let watched = Session(
                id: UUID(), profileID: nil, isProduction: false, config: config, connection: session.connection,
                capabilities: session.capabilities, dialect: TestSQLDialect(processList: "SELECT id FROM dbo.held"),
                driverDisplayName: "SQL Server", tunnel: nil, recordHistory: false
            )
            async let listed: DriverError? = {
                do { _ = try await ServerActivityMonitor(connections: monitor).listing(for: watched) } catch { return error as? DriverError }
                return nil
            }()
            let started = ContinuousClock.now
            var refusal: (any Error)?
            do {
                _ = try await introspector.schemaVersionToken(scope: .allUserSchemas)
                _ = try await introspector.objectSummaries(scope: .allUserSchemas)
                _ = try await introspector.tableDetails([table])
            } catch {
                refusal = error
            }
            let waited = ContinuousClock.now - started
            let unlisted = await listed
            release.cancel()
            _ = await release.result

            let error = try #require(refusal, "the reads ended after \(waited), with the lock gone")
            // The message of error 1222 on a login whose language is English.
            #expect(error.localizedDescription.contains("Lock request time out period exceeded"), "\(error)")
            #expect(waited > .seconds(14) && waited < .seconds(35), "\(waited)")
            #expect(unlisted?.localizedDescription.contains("Lock request time out period exceeded") == true, "\(String(describing: unlisted))")

            // The next pass opens another connection and reads the table.
            _ = try await ProcessMonitorScenario.rows(holder.execute("ROLLBACK"))
            await catalog.discard(sessionID: session.id)
            let details = try await catalog.connection(for: session).introspector.tableDetails([table])
            #expect(details.first?.columns.map(\.name) == ["id"])
        } catch {
            failure = error
        }
        await holder.close()
        await catalog.closeAll()
        await monitor.closeAll()
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
