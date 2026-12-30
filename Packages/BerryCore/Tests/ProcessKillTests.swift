import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import Testing

@testable import BerryCore

/// Listing a server's sessions and ending one, against a scripted server:
/// the list answers from a queue, so a test can make the second read differ
/// from the first, as a server does when a session ends or runs something
/// else while the confirmation is open.
@Suite("Process kill", .timeLimit(.minutes(5)))
struct ProcessKillTests {
    private static let columns = [
        "pid", "user", "db", "state", "query", "seconds", "application", "client", "session_start",
        "statement_start", "lock_wait",
    ]

    /// One listed session. `sessionStart` is nil for an engine whose list
    /// has no such column, `statementStart` for a session that ran nothing
    /// yet.
    private static func row(
        pid: Int64 = 4242, user: String = "alice", database: String = "shop",
        query: String = "SELECT pg_sleep(600)", sessionStart: String? = "1766400000.25",
        statementStart: Double? = 1_766_400_100, state: String = "active", waits: Bool = false
    ) -> [BerryValue] {
        [
            .int(pid), .text(user), .text(database), .text(state), .text(query), .int(30), .text("psql"),
            .text("10.0.0.5"), sessionStart.map { .text($0) } ?? .null, statementStart.map { .double($0) } ?? .null,
            .int(waits ? 1 : 0),
        ]
    }

    /// A session whose monitor connection answers from `script`, and whose
    /// own connection records what reaches it.
    private struct Fixture {
        let session: Session
        let script: MonitorScript
        let main: MonitorScript
        let pool: MetadataConnections
        let monitor: ServerActivityMonitor
        let ownSessions: OwnServerSessions
    }

    private static func fixture(
        driver: DriverID = .postgres, production: Bool = false, lists: [[[BerryValue]]],
        bounds: Bool = false, purpose: SideConnectionPurpose = .monitor, login: String = "monitor"
    ) async -> Fixture {
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
        let script = MonitorScript(
            listStatement: dialect.processListSQL() ?? "", columns: columns, lists: lists, bounds: bounds,
            accessStatement: dialect.activity?.access, login: login
        )
        let main = MonitorScript(listStatement: "", columns: [], lists: [], bounds: false)
        let name = UUID().uuidString
        await MonitorScriptRegistry.shared.register(script, for: name)
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: production,
            config: ConnectionConfig(driver: driver, name: name, database: "shop"),
            connection: MonitorScriptedConnection(script: main),
            capabilities: Capabilities(explain: true, processList: true), dialect: dialect,
            driverDisplayName: "Scripted", tunnel: nil, recordHistory: true
        )
        let ownSessions = OwnServerSessions()
        let pool = MetadataConnections(purpose: purpose, ownSessions: ownSessions) { _ in MonitorScriptedDriver.self }
        // Only the tests of a limit set a short one.
        var monitor = ServerActivityMonitor(connections: pool, ownSessions: ownSessions)
        monitor.lockWaitBound = .seconds(600)
        monitor.listBound = .seconds(600)
        monitor.planBound = .seconds(600)
        monitor.lockWaitLife = 600
        return Fixture(
            session: session, script: script, main: main, pool: pool, monitor: monitor, ownSessions: ownSessions
        )
    }

    private static func kills(_ statements: [String]) -> [String] {
        statements.filter {
            $0.hasPrefix("SELECT pg_terminate_backend") || $0.hasPrefix("SELECT pg_cancel_backend") || $0.hasPrefix("KILL")
        }
    }

    // MARK: The confirmation

    @Test func productionKillRequiresTypedPID() async throws {
        let fixture = await Self.fixture(production: true, lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)

        // A wrong number sends nothing.
        let mistyped = RecordingPrompter(.type("4243"))
        let refused = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: mistyped
        )
        #expect(refused == .declined)
        #expect(Self.kills(await fixture.script.executed).isEmpty)
        #expect(mistyped.prompts.count == 1)

        // Neither does a declined dialog, or no dialog at all.
        let declined = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: RecordingPrompter(.decline)
        )
        #expect(declined == .declined)
        let unasked = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: nil)
        #expect(unasked == .declined)
        #expect(Self.kills(await fixture.script.executed).isEmpty)

        // The session's own number sends the statement once, after one
        // dialog that names the session and the statement that ends it.
        let typed = RecordingPrompter(.typeExpectedName)
        let outcome = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: typed)
        #expect(outcome == .sent)
        #expect(Self.kills(await fixture.script.executed) == ["SELECT pg_terminate_backend(4242)"])
        #expect(typed.prompts.count == 1)
        let prompt = try #require(typed.prompts.first)
        #expect(prompt.level == .typedConfirm(objectName: "4242", reason: .terminateSession))
        #expect(prompt.isProduction)
        #expect(prompt.session == target)
        #expect(prompt.session?.user == "alice")
        #expect(prompt.session?.database == "shop")
        #expect(prompt.session?.query == "SELECT pg_sleep(600)")
        #expect(prompt.session?.statementAge == .seconds(30))
        #expect(prompt.operations.map(\.display) == ["SELECT pg_terminate_backend(4242)"])
        // Nothing of this ran on the user's own connection.
        #expect(await fixture.main.executed.isEmpty)
    }

    @Test func killOffProductionAsksOnceWithoutTyping() async throws {
        let fixture = await Self.fixture(driver: .mysql, lists: [[Self.row(pid: 7, sessionStart: nil)]])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)
        let prompter = RecordingPrompter(.type(nil))

        let outcome = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: prompter)

        #expect(outcome == .sent)
        #expect(prompter.prompts.map(\.level) == [.confirm(.terminateSession)])
        #expect(prompter.prompts.first?.session == target)
        #expect(Self.kills(await fixture.script.executed) == ["KILL 7"])
    }

    // MARK: The read before the kill

    /// What ending the first listed session does when the list answers
    /// `first` when it is shown and `second` when it is read again.
    private static func attempt(
        driver: DriverID = .postgres, first: [[BerryValue]], second: [[BerryValue]]
    ) async throws -> (outcome: Result<SessionActionOutcome, SessionActionError>, kills: [String], prompts: Int) {
        let fixture = await fixture(driver: driver, lists: [first, second])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)
        let prompter = RecordingPrompter(.typeExpectedName)
        let outcome: Result<SessionActionOutcome, SessionActionError>
        do {
            outcome = .success(
                try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: prompter)
            )
        } catch let error as SessionActionError {
            outcome = .failure(error)
        }
        return (outcome, kills(await fixture.script.executed), prompter.prompts.count)
    }

    @Test func killRefusedWhenSessionStartChanged() async throws {
        // The pid was given to a session that began later.
        let reused = try await Self.attempt(first: [Self.row()], second: [Self.row(sessionStart: "1766400555.75")])
        #expect(reused.outcome == .failure(.sessionChanged))
        #expect(reused.kills.isEmpty)
        #expect(reused.prompts == 1)

        // The same session began another statement, even with the same text.
        let restarted = try await Self.attempt(
            first: [Self.row()], second: [Self.row(statementStart: 1_766_400_160)]
        )
        #expect(restarted.outcome == .failure(.sessionChanged))
        #expect(restarted.kills.isEmpty)

        let otherStatement = try await Self.attempt(
            first: [Self.row()], second: [Self.row(query: "UPDATE accounts SET balance = 0")]
        )
        #expect(otherStatement.outcome == .failure(.sessionChanged))
        #expect(otherStatement.kills.isEmpty)

        let otherUser = try await Self.attempt(first: [Self.row()], second: [Self.row(user: "bob")])
        #expect(otherUser.outcome == .failure(.sessionChanged))
        #expect(otherUser.kills.isEmpty)

        let gone = try await Self.attempt(first: [Self.row()], second: [Self.row(pid: 9)])
        #expect(gone.outcome == .failure(.sessionChanged))
        #expect(gone.kills.isEmpty)

        let unchanged = try await Self.attempt(first: [Self.row()], second: [Self.row()])
        #expect(unchanged.outcome == .success(.sent))
        #expect(unchanged.kills == ["SELECT pg_terminate_backend(4242)"])
    }

    /// PostgreSQL tells a login without pg_read_all_stats neither when
    /// another role's session began nor when its statement did, see
    /// `PostgresDialect.processListSQL()`. The number,
    /// the user and the database are then all there is to compare, and a
    /// later session can have all three. One of the two times is enough:
    /// MySQL's list has no session start, and a session that ran nothing yet
    /// has no statement start.
    @Test func aSessionThatCannotBeToldFromALaterOneIsNotActedOn() async throws {
        let concealed = Self.row(query: "<insufficient privilege>", sessionStart: nil, statementStart: nil, state: "")
        let untold = try await Self.attempt(first: [concealed], second: [concealed])
        #expect(untold.outcome == .failure(.sessionChanged))
        #expect(untold.kills.isEmpty)

        let quiet = Self.row(query: "", statementStart: nil, state: "idle")
        let told = try await Self.attempt(first: [quiet], second: [quiet])
        #expect(told.outcome == .success(.sent))
        #expect(told.kills == ["SELECT pg_terminate_backend(4242)"])
    }

    /// MySQL reports a statement's age in whole seconds, so the start
    /// computed from it moves by up to a second while the statement runs
    /// on. A statement that began since the list was shown starts later by
    /// at least the time the confirmation was open.
    @Test func mysqlKillAllowsARunningStatementAndRefusesANewOne() async throws {
        func row(_ start: Double) -> [BerryValue] {
            Self.row(pid: 7, query: "SELECT SLEEP(600)", sessionStart: nil, statementStart: start)
        }

        let running = try await Self.attempt(driver: .mysql, first: [row(1_766_400_100)], second: [row(1_766_400_101)])
        #expect(running.outcome == .success(.sent))
        #expect(running.kills == ["KILL 7"])

        let reset = try await Self.attempt(driver: .mysql, first: [row(1_766_400_100)], second: [row(1_766_400_130)])
        #expect(reset.outcome == .failure(.sessionChanged))
        #expect(reset.kills.isEmpty)
    }

    /// A list read through a monitor connection that is gone may name
    /// sessions of a server that has restarted since.
    @Test func killRefusedWhenTheMonitorConnectionWasReplaced() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)
        await fixture.pool.discard(sessionID: fixture.session.id)
        let prompter = RecordingPrompter(.typeExpectedName)

        await #expect(throws: SessionActionError.sessionChanged) {
            _ = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: prompter)
        }
        #expect(prompter.prompts.isEmpty)
        #expect(Self.kills(await fixture.script.executed).isEmpty)
    }

    @Test func aSessionOfThisProcessIsNeverEnded() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let listed = try #require(listing.sessions.first)
        let own = SessionSnapshot(
            key: listed.key, user: listed.user, database: listed.database, state: listed.state,
            rawState: listed.rawState, query: listed.query, ownRole: .main
        )
        let prompter = RecordingPrompter(.typeExpectedName)

        await #expect(throws: SessionActionError.ownSession) {
            _ = try await fixture.monitor.send(.endSession, to: own, listedIn: listing, on: fixture.session, presenter: prompter)
        }
        #expect(prompter.prompts.isEmpty)
        #expect(Self.kills(await fixture.script.executed).isEmpty)
    }

    /// The catalog and the monitor pool register the connection they open,
    /// each under its own role, so a list can mark its session.
    @Test func aSideConnectionRegistersItsSession() async throws {
        let monitor = await Self.fixture(lists: [])
        defer { Task { await monitor.pool.closeAll() } }
        _ = try await monitor.pool.connection(for: monitor.session)
        #expect(
            await monitor.ownSessions.roles(sessionID: monitor.session.id, profileID: nil)
                == [MonitorScriptedConnection.sessionID: .monitor]
        )

        let catalog = await Self.fixture(lists: [], purpose: .metadata)
        defer { Task { await catalog.pool.closeAll() } }
        _ = try await catalog.pool.connection(for: catalog.session)
        #expect(
            await catalog.ownSessions.roles(sessionID: catalog.session.id, profileID: nil)
                == [MonitorScriptedConnection.sessionID: .metadata]
        )
    }

    /// A session a registered connection holds is marked when it is listed
    /// and is never ended, also when the app came to hold it only while the
    /// confirmation was open.
    @Test func aSessionTheAppHoldsIsMarkedAndNeverEnded() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let before = try await fixture.monitor.listing(for: fixture.session)
        let unmarked = try #require(before.sessions.first)
        #expect(unmarked.ownRole == nil)

        let held = HeldSession(4242)
        await fixture.ownSessions.register(held, role: .aiReadOnly, sessionID: fixture.session.id, profileID: nil)

        // Listed before the app held it: the confirmation is shown, and the
        // read after it finds the session to be the app's own.
        let asked = RecordingPrompter(.typeExpectedName)
        await #expect(throws: SessionActionError.ownSession) {
            _ = try await fixture.monitor.send(.endSession, to: unmarked, listedIn: before, on: fixture.session, presenter: asked)
        }
        #expect(asked.prompts.count == 1)
        #expect(Self.kills(await fixture.script.executed).isEmpty)

        let after = try await fixture.monitor.listing(for: fixture.session)
        let marked = try #require(after.sessions.first)
        #expect(marked.ownRole == .aiReadOnly)
        let unasked = RecordingPrompter(.typeExpectedName)
        await #expect(throws: SessionActionError.ownSession) {
            _ = try await fixture.monitor.send(.endSession, to: marked, listedIn: after, on: fixture.session, presenter: unasked)
        }
        #expect(unasked.prompts.isEmpty)
        #expect(Self.kills(await fixture.script.executed).isEmpty)
        // The registry keeps no connection alive, so this test does.
        #expect(held.serverSessionID == ServerSessionID(4242))
    }

    /// `pg_terminate_backend` answers false when the pid names no backend.
    @Test func aKillTheServerDidNotCarryOutIsReported() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        await fixture.script.answerKill(with: .bool(false))
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)

        await #expect(throws: SessionActionError.sessionChanged) {
            _ = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: RecordingPrompter(.typeExpectedName)
            )
        }
    }

    // MARK: Cancelling a statement

    private static func cancel(
        _ driver: DriverID = .postgres, production: Bool = false, lists: [[[BerryValue]]], login: String = "monitor",
        prompter: RecordingPrompter?
    ) async throws -> (outcome: Result<SessionActionOutcome, SessionActionError>, sent: [String]) {
        let fixture = await fixture(driver: driver, production: production, lists: lists, login: login)
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let target = try #require(listing.sessions.first)
        let outcome: Result<SessionActionOutcome, SessionActionError>
        do {
            outcome = .success(
                try await fixture.monitor.send(
                    .cancelStatement, to: target, listedIn: listing, on: fixture.session, presenter: prompter
                )
            )
        } catch let error as SessionActionError {
            outcome = .failure(error)
        }
        return (outcome, kills(await fixture.script.executed))
    }

    /// Every cancel is asked about once, also of a session under the same
    /// login: an application and the people who look after it often share
    /// one. On production the session's number is typed.
    @Test func cancellingSendsOneStatementAndAsksFirst() async throws {
        let others = RecordingPrompter(.type(nil))
        let cancelled = try await Self.cancel(lists: [[Self.row()]], prompter: others)
        #expect(cancelled.outcome == .success(.sent))
        #expect(cancelled.sent == ["SELECT pg_cancel_backend(4242)"])
        #expect(others.prompts.map(\.level) == [.confirm(.terminateSession)])
        #expect(others.prompts.first?.sessionAction == .cancelStatement)

        let row = Self.row(pid: 7, sessionStart: nil)
        let sameLogin = RecordingPrompter(.type(nil))
        let asked = try await Self.cancel(.mysql, lists: [[row]], login: "alice", prompter: sameLogin)
        #expect(asked.sent == ["KILL QUERY 7"])
        #expect(sameLogin.prompts.map(\.level) == [.confirm(.terminateSession)])
        let declined = try await Self.cancel(.mysql, lists: [[row]], login: "alice", prompter: RecordingPrompter(.decline))
        #expect(declined.outcome == .success(.declined))
        #expect(declined.sent.isEmpty)

        let mistyped = RecordingPrompter(.type("8"))
        let refused = try await Self.cancel(.mysql, production: true, lists: [[row]], login: "alice", prompter: mistyped)
        #expect(refused.outcome == .success(.declined))
        #expect(refused.sent.isEmpty)
        #expect(mistyped.prompts.map(\.level) == [.typedConfirm(objectName: "7", reason: .terminateSession)])
        let typed = try await Self.cancel(
            .mysql, production: true, lists: [[row]], login: "alice", prompter: RecordingPrompter(.typeExpectedName)
        )
        #expect(typed.sent == ["KILL QUERY 7"])
    }

    /// The session went idle or on to another statement while the
    /// confirmation was open: a cancel now would hit nothing, or the wrong
    /// statement.
    @Test(arguments: [("SELECT pg_sleep(600)", "idle in transaction"), ("UPDATE accounts SET balance = 0", "active")])
    func cancelRefusedOnceTheStatementIsOver(query: String, state: String) async throws {
        let result = try await Self.cancel(
            lists: [[Self.row()], [Self.row(query: query, state: state)]], prompter: RecordingPrompter(.typeExpectedName)
        )
        #expect(result.outcome == .failure(.sessionChanged))
        #expect(result.sent.isEmpty)
    }

    @Test func anIdleSessionHasNothingToCancel() async throws {
        let prompter = RecordingPrompter(.typeExpectedName)
        let result = try await Self.cancel(lists: [[Self.row(state: "idle")]], prompter: prompter)
        #expect(result.outcome == .failure(.sessionChanged))
        #expect(result.sent.isEmpty)
        #expect(prompter.prompts.isEmpty)
    }

    @Test func sqlServerCanOnlyEndASession() throws {
        let provider = DialectActivityProvider(dialect: SQLServerDialect())
        let session = SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(52), start: nil), user: "", database: "", state: .active, rawState: "", query: ""
        )
        #expect(provider.statement(for: .cancelStatement, on: session) == nil)
        #expect(provider.statement(for: .endSession, on: session) == "KILL 52")
    }

    @Test(arguments: [SessionAction.cancelStatement, .endSession])
    func aProcessOfTheServerIsLeftAlone(action: SessionAction) async throws {
        let fixture = await Self.fixture(lists: [[Self.row(state: "background")]])
        defer { Task { await fixture.pool.closeAll() } }
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let prompter = RecordingPrompter(.typeExpectedName)
        await #expect(throws: SessionActionError.serverProcess) {
            _ = try await fixture.monitor.send(
                action, to: #require(listing.sessions.first), listedIn: listing, on: fixture.session, presenter: prompter
            )
        }
        #expect(prompter.prompts.isEmpty)
        #expect(Self.kills(await fixture.script.executed).isEmpty)
    }

    /// A connection that drops after the statement was sent leaves open
    /// whether the server carried it out. An answer of the server does not.
    @Test func aLostAnswerIsUnknownAndNothingIsSentAgain() async throws {
        let stopped: DriverError = .queryFailed(message: "timeout", code: nil, fields: {
            var fields = ServerErrorFields()
            fields.isStop = true
            return fields
        }())
        let expected: [(DriverError, SessionActionError?)] = [
            (.connectionLost("reset by peer"), .outcomeUnknown), (.notConnected, .outcomeUnknown), (stopped, .outcomeUnknown),
            (.queryFailed(message: "Unknown thread id: 4242", code: 1094), .sessionChanged),
            (.queryFailed(message: "must be a superuser", code: nil), nil),
        ]
        for (failure, wanted) in expected {
            let fixture = await Self.fixture(lists: [[Self.row()]])
            await fixture.script.failKill(with: failure)
            let listing = try await fixture.monitor.listing(for: fixture.session)
            let target = try #require(listing.sessions.first)
            do {
                _ = try await fixture.monitor.send(
                    .endSession, to: target, listedIn: listing, on: fixture.session, presenter: RecordingPrompter(.typeExpectedName)
                )
                Issue.record("\(failure) was taken for success")
            } catch let error as SessionActionError {
                #expect(error == wanted, "\(failure)")
            } catch {
                #expect(wanted == nil && error.localizedDescription.contains("superuser"), "\(failure): \(error)")
            }
            #expect(Self.kills(await fixture.script.executed).count == 1)
            await fixture.pool.closeAll()
        }
    }

    // MARK: Errors and history

    @Test func aListTheServerRefusesIsAnErrorNotAnEmptyList() async throws {
        let fixture = await Self.fixture(lists: [])
        defer { Task { await fixture.pool.closeAll() } }
        await fixture.script.failList(with: DriverError.queryFailed(message: "permission denied for view", code: nil))

        await #expect(throws: DriverError.self) {
            _ = try await fixture.monitor.listing(for: fixture.session)
        }
    }

    /// The person stopped nothing, so the server's own words are shown.
    @Test func aListPastALimitSaysSo() async throws {
        let fixture = await Self.fixture(lists: [])
        defer { Task { await fixture.pool.closeAll() } }
        var fields = ServerErrorFields()
        fields.isStop = true
        await fixture.script.failList(with: DriverError.queryFailed(message: "statement timeout", code: nil, fields: fields))

        let error = await #expect(throws: DriverError.self) { _ = try await fixture.monitor.listing(for: fixture.session) }
        #expect(error?.isCancellation == false)
        #expect(error?.localizedDescription.contains("statement timeout") == true)
    }

    /// `RecordedHistory` runs the work again when a suite of another target
    /// replaced the process-wide sink meanwhile, so the ended sessions are
    /// counted per run.
    @Test func listAndKillAreNotRecordedInHistory() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }

        let recorded = try await RecordedHistory.statements(of: fixture.session) {
            let ended = Self.kills(await fixture.script.executed).count
            let listing = try await fixture.monitor.listing(for: fixture.session)
            let target = try #require(listing.sessions.first)
            let outcome = try await fixture.monitor.send(.endSession, to: target, listedIn: listing, on: fixture.session, presenter: RecordingPrompter(.typeExpectedName)
            )
            #expect(outcome == .sent)
            #expect(Self.kills(await fixture.script.executed).count == ended + 1)
        }

        #expect(recorded.map(\.sql) == [])
    }

    // MARK: Who blocks whom

    private static let lockWaitStatements = PostgresDialect().activity?.lockWaits.flatMap(\.statements) ?? []

    /// The servers gather it from their lock tables, so it is not asked for
    /// a list in which nobody waits, nor by the check before an action.
    @Test func whoBlocksWhomIsAskedOnlyWhileASessionWaits() async throws {
        #expect(Self.lockWaitStatements.count == 2)
        let calm = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await calm.pool.closeAll() } }
        #expect(try await calm.monitor.listing(for: calm.session).lockWaits == nil)
        #expect(await calm.script.executed.filter { Self.lockWaitStatements.contains($0) }.isEmpty)

        let jammed = await Self.fixture(lists: [[Self.row(waits: true)]])
        defer { Task { await jammed.pool.closeAll() } }
        let listing = try await jammed.monitor.listing(for: jammed.session)
        #expect(listing.lockWaits == LockWaits())
        let target = try #require(listing.sessions.first)
        _ = try await jammed.monitor.send(
            .endSession, to: target, listedIn: listing, on: jammed.session, presenter: RecordingPrompter(.typeExpectedName)
        )
        let sent = await jammed.script.executed
        #expect(sent.filter { Self.lockWaitStatements.contains($0) } == [Self.lockWaitStatements[0]])
        #expect(Self.kills(sent).count == 1)
    }

    /// A refresh every few seconds asks for the list and nothing that it was
    /// told a moment ago: who the login is, and who waits for whom while the
    /// same sessions wait.
    @Test func aRefreshAsksForNoMoreThanTheList() async throws {
        let blocked = Self.row(waits: true)
        let jammed = await Self.fixture(lists: [[blocked], [blocked], [blocked, Self.row(pid: 4711, waits: true)]])
        defer { Task { await jammed.pool.closeAll() } }
        let progress = Set(PostgresDialect().activity?.progress ?? [])
        func sent() async -> [String] { await jammed.script.executed.filter { !progress.contains($0) } }

        let first = try await jammed.monitor.listing(for: jammed.session)
        let before = await sent().count
        let second = try await jammed.monitor.listing(for: jammed.session, following: first)
        #expect(await sent().count == before + 1)
        #expect(second.access == first.access)
        #expect(second.lockWaits == first.lockWaits)

        // Another session waits, so the server is asked who for.
        let third = try await jammed.monitor.listing(for: jammed.session, following: second)
        #expect(await sent().count == before + 3)
        #expect(third.sessions.count == 2)
        // Reload asks for everything again.
        _ = try await jammed.monitor.listing(for: jammed.session)
        #expect(await sent().count == before + 6)
    }

    /// The list is shown without it, and says that it was not read.
    @Test func aServerThatTakesTooLongToSayWhoBlocksWhomIsNotWaitedFor() async throws {
        let jammed = await Self.fixture(lists: [[Self.row(waits: true)]])
        defer { Task { await jammed.pool.closeAll() } }
        await jammed.script.hold(Self.lockWaitStatements.first)
        var monitor = jammed.monitor
        monitor.lockWaitBound = .milliseconds(50)

        let listing = try await monitor.listing(for: jammed.session)

        #expect(listing.lockWaits == LockWaits(isRead: false))
        #expect(listing.sessions.map(\.waitsForLock) == [true])
    }

    /// The next statement goes over the same connection, so the late one is
    /// given up and not left behind.
    @Test func aStatementWithALimitOfItsOwnHasNoAnswerWhenItIsLate() async throws {
        let fixture = await Self.fixture(lists: [])
        defer { Task { await fixture.pool.closeAll() } }
        await fixture.script.answer("SELECT 1", with: .success(.int(1)))
        await fixture.script.hold("SELECT 2")
        let connection = try await fixture.pool.connection(for: fixture.session)
        let querying = MonitorQuerying(session: fixture.session, connection: connection)

        let late = try await querying.rows("SELECT 2", within: .milliseconds(50))
        let inTime = try await querying.rows("SELECT 1", within: .seconds(600))

        #expect(late == nil)
        #expect(inTime?.rows == [[.int(1)]])
    }

    /// A connection can break without either end being told.
    @Test func aServerThatNeverAnswersIsNotWaitedForForever() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        await fixture.script.hold(PostgresDialect().processListSQL())
        var monitor = fixture.monitor
        monitor.listBound = .milliseconds(50)
        let error = await #expect(throws: DriverError.self) { _ = try await monitor.listing(for: fixture.session) }
        guard case .connectionLost? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        // The next list opens another connection.
        #expect(await fixture.pool.cachedSessionCount == 0)
    }

    /// A proxy can accept a connection and never answer on it.
    @Test func aConnectionThatDoesNotOpenIsGivenUpAndClosedWhenItComes() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let wait = AsyncStream<Void>.makeStream()
        await fixture.script.holdConnects(until: wait.stream)
        var monitor = fixture.monitor
        monitor.listBound = .milliseconds(50)
        let error = await #expect(throws: DriverError.self) { _ = try await monitor.listing(for: fixture.session) }
        guard case .connectionLost? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(await fixture.pool.cachedSessionCount == 0)

        wait.continuation.finish()
        for _ in 0..<15_000 {
            if await fixture.script.closes > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await fixture.script.closes == 1)
        #expect(try await fixture.monitor.listing(for: fixture.session).sessions.count == 1)
        #expect(await fixture.script.configs.count == 2)
    }

    /// The old read still asks its connection whether it is alive when the
    /// session has another one.
    @Test func aReadGivenUpLeavesTheNextConnectionAlone() async throws {
        let fixture = await Self.fixture(lists: [[Self.row()]])
        defer { Task { await fixture.pool.closeAll() } }
        let wait = AsyncStream<Void>.makeStream()
        await fixture.script.failList(with: DriverError.connectionLost("gone"))
        await fixture.script.holdPings(until: wait.stream)
        let old = Task { try await fixture.monitor.listing(for: fixture.session) }
        for _ in 0..<15_000 {
            if await fixture.script.pings > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await fixture.script.pings == 1)

        await fixture.pool.abandon(sessionID: fixture.session.id)
        let next = try await fixture.pool.connection(for: fixture.session)
        wait.continuation.finish()
        await #expect(throws: DriverError.self) { _ = try await old.value }
        #expect(await fixture.pool.cachedSessionCount == 1)
        #expect(try await fixture.pool.connection(for: fixture.session).id == next.id)
    }

    // MARK: Plans

    private static func plan(_ fixture: Fixture, in monitor: ServerActivityMonitor? = nil) async throws -> RunningPlan {
        let listing = try await fixture.monitor.listing(for: fixture.session)
        let router = PlanRouter.unhurried()
        defer { Task { await router.closeAll() } }
        return try await (monitor ?? fixture.monitor).plan(
            of: try #require(listing.sessions.first), listedIn: listing, on: fixture.session, through: router
        )
    }

    private static func fails(with expected: RunningPlanError, _ fixture: Fixture, in monitor: ServerActivityMonitor? = nil) async {
        await #expect(throws: expected) { _ = try await plan(fixture, in: monitor) }
        await fixture.pool.closeAll()
    }

    private static let running = row(pid: 7, query: "SELECT SLEEP(600)", sessionStart: nil)
    private static let explain = "EXPLAIN FORMAT=JSON FOR CONNECTION 7"

    /// The server's own plan of the session, read on the monitor connection
    /// between two looks at the session, and kept out of the history.
    @Test func thePlanInUseIsReadBesideTheUsersStatements() async throws {
        let fixture = await Self.fixture(driver: .mysql, lists: [[Self.running]])
        await fixture.script.answer(Self.explain, with: .success(.text("{}")))
        defer { Task { await fixture.pool.closeAll() } }
        let recorded = try await RecordedHistory.statements(of: fixture.session) {
            let asked = await fixture.script.executed.filter { $0 == Self.explain }.count
            let plan = try await Self.plan(fixture)
            #expect(plan.kind == .inUse)
            #expect(plan.raw.format == .mysqlJSON)
            #expect(plan.raw.rows == [[.text("{}")]])
            #expect(await fixture.script.executed.filter { $0 == Self.explain }.count == asked + 1)
        }
        #expect(recorded.map(\.sql) == [])
        // The statement that looks after the history alone.
        #expect(await Set(fixture.main.executed) == ["SELECT 1"])
    }

    /// The server gives the plan of whatever the session runs by then, so a
    /// plan that comes when the statement is over is not shown.
    @Test func aStatementThatEndedMeanwhileHasFinished() async throws {
        let next = Self.row(pid: 7, query: "SELECT 2", sessionStart: nil, statementStart: 1_766_400_200)
        for lists in [[[Self.running], [next]], [[Self.running], [Self.running], [next]], [[Self.running], [Self.running], []]] {
            let fixture = await Self.fixture(driver: .mysql, lists: lists)
            await fixture.script.answer(Self.explain, with: .success(.text("{}")))
            await Self.fails(with: .finished, fixture)
        }
        // The error the server gives then does not say so.
        let refused = await Self.fixture(driver: .mysql, lists: [[Self.running], [Self.running], [next]])
        await refused.script.answer(Self.explain, with: .failure(.queryFailed(message: "not supported", code: 3012)))
        await Self.fails(with: .finished, refused)
    }

    private static let refusals: [(Int32, RunningPlanError)] = [
        (1227, .missingPrivilege("PROCESS")), (1045, .missingPrivilege("PROCESS")), (3012, .noPlan), (1933, .noPlan),
        (1064, .tooOld),
    ]

    @Test(arguments: refusals)
    func whyTheServerGivesNoPlan(code: Int32, expected: RunningPlanError) async throws {
        let fixture = await Self.fixture(driver: .mysql, lists: [[Self.running]])
        await fixture.script.answer(Self.explain, with: .failure(.queryFailed(message: "refused", code: code)))
        await Self.fails(with: expected, fixture)
    }

    /// PostgreSQL's SQLSTATE is the `code` of the fields.
    @Test(arguments: [("42P01", true), ("42883", true), ("42601", false), (nil, false)])
    func whichErrorsAreOfAnUnknownName(code: String?, expected: Bool) {
        var fields = ServerErrorFields()
        fields.code = code
        let error = DriverError.queryFailed(message: "refused", code: nil, fields: fields)
        #expect(ServerActivityMonitor.unknownName(in: error) == (expected ? "refused" : nil))
        #expect(ServerActivityMonitor.unknownName(in: DriverError.cancelled) == nil)
    }

    @Test func aPlanThatTakesTooLongIsNotWaitedFor() async throws {
        let fixture = await Self.fixture(driver: .mysql, lists: [[Self.running]])
        await fixture.script.hold(Self.explain)
        var monitor = fixture.monitor
        monitor.planBound = .milliseconds(50)
        await Self.fails(with: .tookTooLong, fixture, in: monitor)
    }

    /// PostgreSQL lists a statement up to a length, and plans one with
    /// placeholders only from version 12 on. Nothing is planned otherwise.
    @Test(arguments: [
        ("SELECT * FROM orders WHERE id = 1", 0, 1, RunningPlanError.cutOff),
        ("SELECT * FROM orders WHERE id = $1", 1, 0, .lacksValues),
    ])
    func whatCannotBeEstimated(query: String, isWhole: Int64, plansPlaceholders: Int64, expected: RunningPlanError) async throws {
        let fixture = await Self.fixture(lists: [[Self.row(query: query)]])
        guard case .estimate(let check, _)? = PostgresDialect().activity?.plan else { throw DriverError.notConnected }
        await fixture.script.answer(
            try #require(check("4242")), columns: ["is_whole", "plans_placeholders"],
            with: .success([.int(isWhole), .int(plansPlaceholders)])
        )
        await Self.fails(with: expected, fixture)
        #expect(await !fixture.script.executed.contains { $0.contains("EXPLAIN") })
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT 1", true), (.postgres, "  /* app */ (select 1)", true), (.postgres, "update t set a = $1", true),
        (.postgres, "WITH a AS (SELECT 1) SELECT * FROM a;", true), (.postgres, "SELECT 1; SELECT 2", false),
        (.postgres, "CREATE INDEX i ON t (a)", false), (.postgres, "CREATE TABLE a AS SELECT 1", false), (.postgres, "VACUUM", false),
        (.postgres, "EXPLAIN ANALYZE SELECT 1", false), (.postgres, "<insufficient privilege>", false), (.postgres, "", false),
        (.mysql, "REPLACE INTO t VALUES (1)", true), (.mysql, "ALTER TABLE t ADD a int", false),
        (.sqlserver, "SELECT 1", true), (.sqlserver, "SET @a = (SELECT 1)", true), (.sqlserver, "ALTER TABLE t ADD a int", false),
        (.sqlserver, "BEGIN TRAN; ALTER TABLE t ADD a int", true), (.sqlserver, "CREATE OR ALTER PROCEDURE p AS SELECT 1", true),
        (.sqlserver, "CREATE FUNCTION f() RETURNS int AS BEGIN RETURN 1 END", true),
    ])
    func whichStatementsMayHaveAPlan(driver: DriverID, query: String, expected: Bool) throws {
        let dialect: any SQLDialect = switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        default: SQLServerDialect()
        }
        let source = try #require(dialect.activity?.plan)
        func mayHavePlan(_ state: SessionActivityState) -> Bool {
            let session = SessionSnapshot(
                key: ServerSessionKey(id: ServerSessionID(1), start: "1"), user: "a", database: "d", state: state,
                rawState: "", query: query
            )
            return ServerActivityMonitor.mayHavePlan(session, from: source, driver: driver)
        }
        #expect(mayHavePlan(.active) == expected)
        #expect(!mayHavePlan(.idle))
    }

    // MARK: The monitor connection

    /// PostgreSQL bounds a statement on its own only inside a catalog read
    /// scope, which the monitor's statements never open, so the monitor's
    /// session gets `statement_timeout`. The catalog connection keeps
    /// reading in scopes and gets no session setting.
    @Test func monitorStatementHasTimeout() async throws {
        let postgres = await Self.fixture(lists: [[Self.row()]], bounds: true)
        defer { Task { await postgres.pool.closeAll() } }
        _ = try await postgres.monitor.listing(for: postgres.session)
        let sent = await postgres.script.executed
        #expect(sent.first == "SET statement_timeout = '15000ms'")
        // The timeout, who the login is, the list, and how far its long statement is.
        #expect(sent.count == 4)
        #expect(await postgres.pool.timeoutApplied(sessionID: postgres.session.id))
        #expect(await postgres.script.configs.map(\.applicationName) == ["BerryDB monitor"])

        let catalog = await Self.fixture(lists: [], bounds: true, purpose: .metadata)
        defer { Task { await catalog.pool.closeAll() } }
        _ = try await catalog.pool.connection(for: catalog.session)
        #expect(await catalog.script.executed.isEmpty)
        #expect(await catalog.script.bounds == [.seconds(15)])
        #expect(await catalog.script.configs.map(\.applicationName) == ["BerryDB metadata"])

        // MySQL and MariaDB bound each statement, the monitor's included.
        let mysql = await Self.fixture(driver: .mysql, lists: [[Self.row(pid: 7, sessionStart: nil)]], bounds: true)
        defer { Task { await mysql.pool.closeAll() } }
        _ = try await mysql.monitor.listing(for: mysql.session)
        #expect(await mysql.script.bounds == [.seconds(15)])
        #expect(await mysql.script.executed.count == 3)

        // An older MySQL server falls back to the session setting.
        let older = await Self.fixture(driver: .mysql, lists: [[Self.row(pid: 7, sessionStart: nil)]])
        defer { Task { await older.pool.closeAll() } }
        _ = try await older.monitor.listing(for: older.session)
        #expect(await older.script.executed.first == "SET SESSION max_execution_time = 15000")
    }
}

/// What a scripted connection answers and what it was sent.
private actor MonitorScript {
    private let listStatement: String
    private let columns: [String]
    /// Successive answers to the list statement; the last one repeats.
    private var lists: [[[BerryValue]]]
    private var listFailure: (any Error)?
    private var killAnswer: BerryValue = .bool(true)
    private var killFailure: DriverError?
    /// A statement the server never answers.
    private var held: String?
    /// One row for a statement of a test's own.
    private var answers: [String: (columns: [String], answer: Result<[BerryValue], DriverError>)] = [:]
    private let accessStatement: String?
    private let login: String
    let boundsAnswer: Bool
    private(set) var executed: [String] = []
    private(set) var bounds: [Duration] = []
    private(set) var configs: [ConnectionConfig] = []
    private(set) var pings = 0
    private(set) var closes = 0
    /// No connection comes, and no ping is answered, before these end. The
    /// answer to such a ping is that the connection is dead.
    private var connectsWait: AsyncStream<Void>?
    private var pingsWait: AsyncStream<Void>?

    init(
        listStatement: String, columns: [String], lists: [[[BerryValue]]], bounds: Bool, accessStatement: String? = nil,
        login: String = ""
    ) {
        self.accessStatement = accessStatement
        self.login = login
        self.listStatement = listStatement
        self.columns = columns
        self.lists = lists
        self.boundsAnswer = bounds
    }

    func failList(with error: any Error) { listFailure = error }

    func answerKill(with value: BerryValue) { killAnswer = value }

    func failKill(with error: DriverError) { killFailure = error }

    func hold(_ statement: String?) { held = statement }

    func answer(_ statement: String, columns: [String], with answer: Result<[BerryValue], DriverError>) {
        answers[statement] = (columns, answer)
    }

    func answer(_ statement: String, with answer: Result<BerryValue, DriverError>) {
        answers[statement] = (["answer"], answer.map { [$0] })
    }

    func holdConnects(until end: AsyncStream<Void>) { connectsWait = end }

    func holdPings(until end: AsyncStream<Void>) { pingsWait = end }

    func connected(_ config: ConnectionConfig) async {
        configs.append(config)
        if let connectsWait { for await _ in connectsWait {} }
    }

    func ping() async -> Bool {
        pings += 1
        guard let pingsWait else { return true }
        for await _ in pingsWait {}
        return false
    }

    func closed() { closes += 1 }

    func bound(by timeout: Duration) -> Bool {
        bounds.append(timeout)
        return boundsAnswer
    }

    func run(_ sql: String) async throws -> (columns: [String], rows: [[BerryValue]])? {
        executed.append(sql)
        if sql == held { try await Task.sleep(for: .seconds(600)) }
        if sql == listStatement {
            if let listFailure { throw listFailure }
            guard let answer = lists.first else { return nil }
            if lists.count > 1 { lists.removeFirst() }
            return (columns, answer)
        }
        if let (columns, answer) = answers[sql] { return (columns, [try answer.get()]) }
        if sql == accessStatement { return (["login", "view_needs"], [[.text(login), .null]]) }
        if sql.hasPrefix("SELECT pg_") || sql.hasPrefix("KILL") {
            if let killFailure { throw killFailure }
            return (["answer"], [[killAnswer]])
        }
        return nil
    }
}

private actor MonitorScriptRegistry {
    static let shared = MonitorScriptRegistry()
    private var scripts: [String: MonitorScript] = [:]

    func register(_ script: MonitorScript, for name: String) { scripts[name] = script }
    func script(for name: String) -> MonitorScript? { scripts[name] }
}

/// Built with no arguments, so it finds its script by the configuration's
/// name.
private struct MonitorScriptedDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Scripted"
    static let capabilities = Capabilities(processList: true)
    static let dialect: any SQLDialect = PostgresDialect()
    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let script = await MonitorScriptRegistry.shared.script(for: config.name) else {
            throw DriverError.connectionFailed("No script registered for this configuration")
        }
        await script.connected(config)
        return MonitorScriptedConnection(script: script)
    }
}

/// A connection of the app, as the registry of its sessions knows one: by
/// the session id its server gave it.
private final class HeldSession: ServerSessionIdentifying {
    let serverSessionID: ServerSessionID?

    init(_ number: Int64) { serverSessionID = ServerSessionID(number) }
}

private actor MonitorScriptedConnection: StatementBoundingConnection, ServerSessionIdentifying {
    /// The session id every scripted connection reports. No listed row uses
    /// it, as a server's list leaves out the connection that reads it.
    static let sessionID = ServerSessionID(9001)

    nonisolated let id = UUID()
    nonisolated var serverSessionID: ServerSessionID? { Self.sessionID }
    private let script: MonitorScript

    init(script: MonitorScript) { self.script = script }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        let script = script
        return AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    if let answer = try await script.run(sql) {
                        continuation.yield(.columns(answer.columns.map { ColumnMeta(name: $0, declaredType: "") }))
                        continuation.yield(.rows(answer.rows))
                    }
                    continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: .zero)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { fatalError("the monitor never reads the catalog") }
    func ping() async -> Bool { await script.ping() }
    func close() async { await script.closed() }

    func boundEachStatement(by timeout: Duration) async -> Bool {
        await script.bound(by: timeout)
    }
}
