import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Lets a test keep a read of the session list running.
private actor Hold {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func pass() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// What the model's reads and kills were asked for, and what they answer.
@MainActor
private final class Server {
    var loads = 0
    var loadFailure: (any Error)?
    var cancelledLoads = 0
    var hold: Hold?
    var sessions: [SessionSnapshot] = [ProcessListStateTests.session(4242)]
    var terminated: [ServerSessionID] = []
    var termination: Result<SessionTerminationOutcome, any Error> = .success(.terminated)

    func load() async throws -> ServerActivityListing {
        loads += 1
        await hold?.pass()
        if Task.isCancelled { cancelledLoads += 1 }
        if let loadFailure { throw loadFailure }
        return ServerActivityListing(sessions: sessions, connectionID: UUID())
    }

    func model() -> ProcessListModel {
        ProcessListModel(
            load: { try await self.load() },
            terminate: { session, _ in
                self.terminated.append(session.id)
                return try self.termination.get()
            }
        )
    }
}

@MainActor
@Suite("Process list state")
struct ProcessListStateTests {
    nonisolated static func session(
        _ pid: Int64, state: String = "active", query: String = "SELECT pg_sleep(600)", role: OwnSessionRole? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(pid), start: "1766400000.25"),
            user: "alice", database: "shop", clientAddress: "10.0.0.5", application: "psql",
            state: SessionActivityState(rawState: state), rawState: state, query: query,
            statementAge: .seconds(42), transactionAge: .seconds(90), ownRole: role
        )
    }

    /// A server that refuses the list, for a missing privilege or a
    /// timeout, must not look like a server with nothing running.
    @Test func failedLoadShowsErrorNotEmpty() async {
        let server = Server()
        server.loadFailure = DriverError.queryFailed(message: "permission denied for view pg_stat_activity", code: nil)
        let model = server.model()

        model.reload()
        await model.waitForLoad()

        guard case .failed(let message) = model.state else {
            Issue.record("a failed read left the state \(model.state)")
            return
        }
        #expect(message.contains("permission denied for view pg_stat_activity"))
        #expect(model.sessions.isEmpty)

        // Trying again reads again, and a read that works replaces the error.
        server.loadFailure = nil
        model.reload()
        await model.waitForLoad()
        #expect(model.state == .loaded)
        #expect(model.sessions.map(\.id) == [ServerSessionID(4242)])
        #expect(server.loads == 2)
    }

    /// Reload pressed while a read runs neither cancels that read nor
    /// starts another.
    @Test func reloadWhileRunningDoesNotCancel() async {
        let server = Server()
        let hold = Hold()
        server.hold = hold
        let model = server.model()

        model.reload()
        for _ in 0..<5 {
            await Task.yield()
            model.reload()
        }
        #expect(model.state == .loading)
        await hold.open()
        await model.waitForLoad()

        #expect(server.loads == 1)
        #expect(server.cancelledLoads == 0)
        #expect(model.state == .loaded)
        #expect(model.sessions.map(\.id) == [ServerSessionID(4242)])

        // Once the read is done, Reload reads again.
        model.reload()
        await model.waitForLoad()
        #expect(server.loads == 2)
    }

    @Test func endingASessionReloadsTheList() async {
        let server = Server()
        let model = server.model()
        model.reload()
        await model.waitForLoad()
        let target = model.sessions[0]
        server.sessions = []

        await model.end(target)
        await model.waitForLoad()

        #expect(server.terminated == [ServerSessionID(4242)])
        #expect(model.terminationError == nil)
        #expect(model.terminating == nil)
        #expect(server.loads == 2)
        #expect(model.state == .loaded)
        #expect(model.sessions.isEmpty)
    }

    @Test func aDeclinedConfirmationChangesNothing() async {
        let server = Server()
        server.termination = .success(.declined)
        let model = server.model()
        model.reload()
        await model.waitForLoad()

        await model.end(model.sessions[0])
        await model.waitForLoad()

        #expect(model.terminationError == nil)
        #expect(server.loads == 1)
    }

    /// A kill that fails, or that was held back because the session changed,
    /// says so; the second also reads the list again.
    @Test func aFailedKillShowsItsError() async {
        let server = Server()
        server.termination = .failure(DriverError.queryFailed(message: "must be a superuser to terminate", code: nil))
        let model = server.model()
        model.reload()
        await model.waitForLoad()

        await model.end(model.sessions[0])
        await model.waitForLoad()
        #expect(model.terminationError?.contains("must be a superuser to terminate") == true)
        #expect(model.state == .loaded)
        #expect(server.loads == 1)

        server.termination = .failure(SessionTerminationError.sessionChanged)
        await model.end(model.sessions[0])
        await model.waitForLoad()
        #expect(model.terminationError == ProcessListModel.message(for: .sessionChanged))
        #expect(server.loads == 2)
    }

    /// Reload and Try Again drop the outcome of an earlier kill, which
    /// describes the list as it was.
    @Test func aReloadTheUserAsksForDropsAnEarlierKillError() async {
        let server = Server()
        server.termination = .failure(DriverError.queryFailed(message: "must be a superuser to terminate", code: nil))
        let model = server.model()
        model.reload()
        await model.waitForLoad()
        await model.end(model.sessions[0])
        #expect(model.terminationError != nil)

        model.reloadOnRequest()
        await model.waitForLoad()

        #expect(model.terminationError == nil)
        #expect(server.loads == 2)
        #expect(model.state == .loaded)
    }

    /// A server lists another session's statement as it was typed. The row,
    /// its tooltip and the confirmation show it without the password.
    @Test(arguments: ["active", "idle"])
    func aListedStatementShowsNoPassword(state: String) {
        let listed = Self.session(1, state: state, query: "CREATE ROLE app PASSWORD 'hunter2'")

        #expect(ProcessListText.statement(of: listed) == "CREATE ROLE app PASSWORD '\(SQLSecretRedactor.mask)'")
        let details = ProcessListText.details(of: listed)
        #expect(details.contains { $0.contains("CREATE ROLE app") })
        #expect(details.allSatisfy { !$0.contains("hunter2") })
    }

    /// Kill is off for a session a connection of this process holds, and
    /// stays on for one known only by the name it gave the server.
    @Test func ownSessionsAreLabelledAndOnlyThisProcessesAreProtected() {
        #expect(ProcessListText.canEnd(Self.session(1)))
        for role in [OwnSessionRole.main, .metadata, .monitor, .plan, .diagram, .aiReadOnly, .privilegeCheck, .mcpRelay] {
            #expect(!ProcessListText.canEnd(Self.session(1, role: role)), "\(role)")
            #expect(ProcessListText.label(for: role).hasPrefix("BerryDB"))
        }
        #expect(ProcessListText.canEnd(Self.session(1, role: .mcpHelper)))
        #expect(Set([OwnSessionRole.main, .metadata, .monitor, .plan, .diagram, .aiReadOnly, .privilegeCheck, .mcpRelay, .mcpHelper]
            .map(ProcessListText.label(for:))).count == 9)
    }

    /// The check opens by profile, so a workspace on the same profile lists
    /// it beside its own main connection.
    @Test func thePrivilegeCheckHasItsOwnLabel() {
        #expect(ProcessListText.label(for: .privilegeCheck) == L("BerryDB (privilege check)"))
        #expect(ProcessListText.label(for: .privilegeCheck) != ProcessListText.label(for: .main))
    }

    /// The confirmation names the session it ends: who it is, where it
    /// connects from, what it runs and for how long.
    @Test func theConfirmationNamesTheSession() {
        let running = ProcessListText.details(of: Self.session(4242)).joined(separator: "\n")
        for part in ["4242", "alice", "shop", "10.0.0.5", "psql", "SELECT pg_sleep(600)", "42", "90"] {
            #expect(running.contains(part), "\(part) missing from: \(running)")
        }

        let idle = ProcessListText.details(of: Self.session(7, state: "idle", query: "COMMIT"))
        #expect(idle.last?.contains("COMMIT") == true)
        #expect(idle.last != ProcessListText.details(of: Self.session(7, query: "COMMIT")).last)

        let long = ProcessListText.details(of: Self.session(7, query: String(repeating: "x", count: 500) + "\nSELECT 2"))
        #expect(long.allSatisfy { !$0.contains("\n") })
        #expect(long.last.map { $0.count < 260 } == true)
    }

    @Test func everyStringOfTheViewHasAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Processes",
            "About this list",
            "BerryDB's own sessions are marked and cannot be ended here. Behind a connection pooler in transaction mode a session's process ID can change between statements, so one of BerryDB's own sessions may appear unmarked. Ending any session asks for confirmation first.",
            "Reload",
            "Could not load the server's sessions",
            "Try Again",
            "Loading…",
            "No other sessions",
            "Sessions of other connections to this server appear here",
            "PID",
            "User",
            "DB",
            "State",
            "Query",
            "Sec",
            "Kill",
            "%lld processes",
            "Close",
            "BerryDB (main connection)",
            "BerryDB (metadata)",
            "BerryDB (monitor)",
            "BerryDB (query plans)",
            "BerryDB (AI, read-only)",
            "BerryDB (privilege check)",
            "BerryDB (MCP)",
            "BerryDB MCP helper, by application name",
            "Session %@: user “%@”, database “%@”",
            "Client: %@",
            "Application: %@",
            "Transaction open for %lld s",
            "Idle",
            "Idle. Last statement: %@",
            "Running for %lld s: %@",
            "Statement: %@",
            "This session belongs to BerryDB and cannot be ended here.",
            "Cannot terminate this session",
            "The session ended or changed since the list was loaded, so nothing was sent. The list was reloaded.",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "vi.lproj has no entry for \(key)")
        }
    }
}

/// The workspace keeps one monitor connection per session and closes it
/// with the session. A temporary store and SQLite file; no Keychain.
///
/// Serialized: every test registers the SQLite driver in the process-wide
/// registry, like the other suites that open an in-process database.
@MainActor
@Suite("Workspace process monitor", .serialized)
struct WorkspaceProcessMonitorTests {
    private let store = TemporaryStoreFile()

    private func openWorkspace() async throws -> (WorkspaceViewModel, Session) {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-monitor-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        await viewModel.openSQLiteFile(at: URL(fileURLWithPath: path))
        return (viewModel, try #require(viewModel.session))
    }

    @Test func theMonitorConnectionClosesWithItsSession() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()

        let monitor = try await viewModel.monitorConnections.connection(for: session)
        #expect(monitor.id != session.connection.id)
        #expect(await viewModel.monitorConnections.cachedSessionCount == 1)

        viewModel.disconnect()
        await viewModel.closingGraphWork?.value

        #expect(await viewModel.monitorConnections.cachedSessionCount == 0)
        await #expect(throws: CancellationError.self) {
            _ = try await viewModel.monitorConnections.connection(for: session)
        }
    }

    @Test func closingTheWorkspaceClosesItsMonitorConnection() async throws {
        defer { store.remove() }
        let (viewModel, session) = try await openWorkspace()
        _ = try await viewModel.monitorConnections.connection(for: session)

        viewModel.closeWorkspace()
        await viewModel.closingGraphWork?.value

        #expect(await viewModel.monitorConnections.cachedSessionCount == 0)
    }

    /// An engine without a session list answers with an error, which the
    /// view shows in place of the list.
    @Test func anEngineWithoutASessionListReportsIt() async throws {
        defer { store.remove() }
        let (viewModel, _) = try await openWorkspace()
        #expect(!viewModel.processListSupported)

        await #expect(throws: DriverError.self) {
            _ = try await viewModel.serverActivity()
        }
    }
}

@MainActor
@Suite("Process list pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ProcessListPictures {
    @Test(arguments: ViewSnapshot.Appearance.allCases)
    func ownSessions(appearance: ViewSnapshot.Appearance) async throws {
        let roles: [OwnSessionRole?] = [.main, .metadata, .diagram, nil]
        let sessions = roles.enumerated().map { ProcessListStateTests.session(Int64(4_201 + $0), query: "SELECT 1", role: $1) }
        try await ViewSnapshot.write(
            ProcessListView(load: { ServerActivityListing(sessions: sessions, connectionID: UUID()) }, terminate: { _, _ in .declined }, onClose: {}),
            named: "processes", size: CGSize(width: 700, height: 420), appearance: appearance
        )
    }
}
