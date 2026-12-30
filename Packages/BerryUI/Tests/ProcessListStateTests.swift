import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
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

/// What the model's reads and actions were asked for, and what they answer.
@MainActor
private final class Server {
    var loads = 0
    var loadFailure: (any Error)?
    var cancelledLoads = 0
    var hold: Hold?
    var sessions: [SessionSnapshot] = [ProcessListStateTests.session(4242)]
    /// Lists to answer with one after the other, before `sessions`.
    var next: [[SessionSnapshot]] = []
    var sent: [SessionAction] = []
    var outcome: Result<SessionActionOutcome, any Error> = .success(.sent)
    var access = ActivityAccess(login: "alice")
    var waits: LockWaits?
    var readAt: Date?
    var pauses = 0
    /// How long the model waited before each of its reads after the first.
    var waitsBeforeReads: [Int: Duration] = [:]
    var activity: ActivitySQL? = PostgresDialect().activity
    /// Called at the start of each read, and of each wait with its number.
    var onLoad: () -> Void = {}
    var onPause: (Int) -> Void = { _ in }

    func load() async throws -> ServerActivityListing {
        loads += 1
        onLoad()
        await hold?.pass()
        if Task.isCancelled { cancelledLoads += 1 }
        if let loadFailure { throw loadFailure }
        if !next.isEmpty { sessions = next.removeFirst() }
        return ServerActivityListing(
            sessions: sessions, access: access, lockWaits: waits, readAt: readAt ?? Date(), connectionID: UUID()
        )
    }

    func model(interval: RefreshInterval = .off) -> ProcessListModel {
        ProcessListModel(
            activity: activity, interval: interval,
            load: { _ in try await self.load() },
            send: { action, _, _ in
                self.sent.append(action)
                return try self.outcome.get()
            },
            pause: { await self.pause($0) }
        )
    }

    private func pause(_ wait: Duration) {
        pauses += 1
        waitsBeforeReads[loads + 1, default: .zero] += wait
        onPause(pauses)
    }

    /// A model whose view is on screen and that has read its first list.
    func loadedModel() async -> ProcessListModel {
        let model = model()
        model.appear()
        await model.waitForLoad()
        return model
    }
}

@MainActor
@Suite("Process list state")
struct ProcessListStateTests {
    nonisolated static func session(
        _ pid: Int64, state: String = "active", query: String = "SELECT pg_sleep(600)", start: String = "1766400000.25",
        progress: Double? = nil, missing: String? = nil, role: OwnSessionRole? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(pid), start: start),
            user: "alice", database: "shop", clientAddress: "10.0.0.5", application: "psql",
            state: SessionActivityState(rawState: state), rawState: state, query: query,
            statementAge: .seconds(42), transactionAge: .seconds(90),
            progress: ActivityProgress(percent: progress), missingPrivilege: missing, ownRole: role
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

    // MARK: Following an action

    /// That the server took the request does not end a session. Only its
    /// list without the session does.
    @Test func endedIsSaidOnceTheServerListsTheSessionNoMore() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        let undoing = Self.session(4242, state: "rollback", progress: 40)
        server.next = [[target], [undoing], []]

        await model.send(.endSession, to: target)

        #expect(server.sent == [.endSession])
        #expect(server.pauses == 3)
        #expect(server.loads == 4)
        #expect(model.progress[target.key] == .ended)
        #expect(model.actionError == nil)
    }

    /// Right after a session was ended, MySQL's `INNODB_TRX` still has its
    /// transaction as running, while the process list has dropped the
    /// session: a list read at once has it in neither place and would say
    /// that it ended. Reads less than 0.15 s apart get that answer again.
    @Test func noLookAtTheListFollowsAnotherAtOnce() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        server.next = [[target], [target], []]

        await model.send(.endSession, to: target)

        #expect(server.loads == 4)
        #expect(server.waitsBeforeReads.count == 3)
        #expect(server.waitsBeforeReads.values.allSatisfy { $0 >= .milliseconds(200) })
    }

    /// The looks that follow an action come every few seconds for minutes.
    /// The list and its buttons stay as they are meanwhile; a reload the
    /// user asks for shows that it runs.
    @Test func theLooksThatFollowAnActionLeaveTheListInUse() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        server.next = [[target], [target], []]
        var states: [ProcessListModel.State] = []
        server.onLoad = { states.append(model.state) }

        await model.send(.endSession, to: target)
        #expect(states == [.loaded, .loaded, .loaded])

        states = []
        model.reloadOnRequest()
        await model.waitForLoad()
        #expect(states == [.loading])
    }

    /// Only the tab in front is on screen. A hidden one reads nothing, and
    /// back in front it goes on where it was: the session that was told to
    /// end is still ending, and is not offered the same again.
    @Test func aHiddenTabStopsLookingAndGoesOnWhenItIsBack() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        server.next = [[target], [target], [target], []]
        server.onPause = { number in if number == 2 { model.disappear() } }

        await model.send(.endSession, to: target)
        #expect(server.loads == 2)
        #expect(model.progress[target.key] == .underWay(.endSession))

        server.onPause = { _ in }
        model.appear()
        #expect(!model.canSend(.endSession, to: target))
        await model.waitUntilFollowed()
        #expect(model.progress[target.key] == .ended)
        #expect(server.sent == [.endSession])
        #expect(server.loads > 2)
    }

    /// A tab that moves to another pane is shown by a new view, which can
    /// appear before the old one is gone. The tab is in front all the
    /// while, and what it follows is followed on.
    @Test func aTabThatMovesToAnotherPaneStaysInView() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        model.appear()
        model.disappear()
        await model.waitForLoad()
        server.next = [[target], [target], []]

        await model.send(.endSession, to: target)

        #expect(model.progress[target.key] == .ended)
    }

    /// Escape empties the search first. With nothing to empty it closes the
    /// tab, as a click on Close always does.
    @Test func escapeEmptiesTheSearchBeforeItClosesTheTab() async {
        let model = await Server().loadedModel()
        model.options.search = "orders"

        #expect(!model.closes(onEscape: true))
        #expect(model.options.search.isEmpty)
        #expect(model.closes(onEscape: true))

        model.options.search = "orders"
        #expect(model.closes(onEscape: false))
        #expect(model.options.search == "orders")
    }

    @Test func eachListSaysHowFarTheActionIs() {
        let shown = Self.session(7)
        func progress(_ action: SessionAction, _ now: SessionSnapshot?, late: Bool = false) -> SessionActionProgress {
            ProcessListModel.progress(of: action, on: shown, now: now, isLate: late)
        }
        #expect(progress(.endSession, shown) == .underWay(.endSession))
        #expect(progress(.endSession, shown, late: true) == .still(.endSession))
        #expect(progress(.endSession, Self.session(7, state: "rollback", progress: 40), late: true) == .undoing(0.4))
        #expect(progress(.endSession, nil) == .ended)
        #expect(progress(.cancelStatement, shown, late: true) == .still(.cancelStatement))
        #expect(progress(.cancelStatement, Self.session(7, state: "idle in transaction")) == .cancelled)
        #expect(progress(.cancelStatement, Self.session(7, query: "SELECT 2")) == .cancelled)
        // The session itself is gone as well.
        #expect(progress(.cancelStatement, nil) == .ended)
        #expect(ProcessListText.label(for: .undoing(0.4)).contains("40"))
    }

    /// The number of an ended session is given to the next one.
    @Test func anotherSessionUnderTheSameNumberIsNotTheEndedOne() async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]
        let later = Self.session(4242, start: "1766400999.5")
        server.next = [[later]]

        await model.send(.endSession, to: target)

        #expect(model.progress[target.key] == .ended)
        #expect(model.progress[later.key] == nil)
        #expect(model.canSend(.endSession, to: later))
    }

    /// The session outlives every look at the list. Nothing is sent again,
    /// by the model or by another click, but a statement that does not stop
    /// can still have its session ended.
    @Test(arguments: [SessionAction.endSession, .cancelStatement])
    func aSessionThatStaysIsStillEndingAndNothingIsSentTwice(action: SessionAction) async {
        let server = Server()
        let model = await server.loadedModel()
        let target = model.sessions[0]

        await model.send(action, to: target)
        #expect(model.progress[target.key] == .still(action))
        #expect(!model.canSend(action, to: target))
        await model.send(action, to: target)

        #expect(server.sent == [action])
        #expect(model.canSend(.endSession, to: target) == (action == .cancelStatement))
    }

    @Test func aConnectionThatDropsLeavesTheResultUnknown() async {
        // While the statement was sent.
        let sending = Server()
        sending.outcome = .failure(SessionActionError.outcomeUnknown)
        let model = await sending.loadedModel()
        await model.send(.endSession, to: model.sessions[0])
        #expect(model.progress.values.first == .unknown)
        #expect(model.actionError == ProcessListModel.message(for: .outcomeUnknown))
        #expect(sending.loads == 1)
        #expect(!model.canSend(.endSession, to: model.sessions[0]))

        // While the session was followed.
        let following = Server()
        let other = await following.loadedModel()
        following.loadFailure = DriverError.connectionLost("reset by peer")
        await other.send(.endSession, to: other.sessions[0])
        #expect(other.progress.values.first == .unknown)
        #expect(following.sent.count == 1)
    }

    @Test func aDeclinedConfirmationChangesNothing() async {
        let server = Server()
        server.outcome = .success(.declined)
        let model = await server.loadedModel()

        await model.send(.endSession, to: model.sessions[0])

        #expect(model.actionError == nil)
        #expect(model.progress.isEmpty)
        #expect(server.loads == 1)
    }

    /// An action that fails, or that was held back because the session
    /// changed, says so; the second also reads the list again.
    @Test func aFailedActionShowsItsError() async {
        let server = Server()
        server.outcome = .failure(DriverError.queryFailed(message: "must be a superuser to terminate", code: nil))
        let model = await server.loadedModel()

        await model.send(.endSession, to: model.sessions[0])
        await model.waitForLoad()
        #expect(model.actionError?.contains("must be a superuser to terminate") == true)
        #expect(model.state == .loaded)
        #expect(model.progress.isEmpty)
        #expect(server.loads == 1)

        server.outcome = .failure(SessionActionError.sessionChanged)
        await model.send(.endSession, to: model.sessions[0])
        await model.waitForLoad()
        #expect(model.actionError == ProcessListModel.message(for: .sessionChanged))
        #expect(server.loads == 2)
    }

    /// Reload and Try Again drop the outcome of an earlier action, which
    /// describes the list as it was.
    @Test func aReloadTheUserAsksForDropsAnEarlierOutcome() async {
        let server = Server()
        server.outcome = .failure(SessionActionError.outcomeUnknown)
        let model = await server.loadedModel()
        await model.send(.endSession, to: model.sessions[0])
        #expect(model.actionError != nil)

        model.reloadOnRequest()
        await model.waitForLoad()

        #expect(model.actionError == nil)
        #expect(model.progress.isEmpty)
        #expect(server.loads == 2)
        #expect(model.state == .loaded)
    }

    // MARK: Keeping the list

    @Test func aFailedReloadKeepsTheLastListWhichCannotBeActedOn() async {
        let server = Server()
        let model = await server.loadedModel()
        let read = model.listing?.readAt
        server.loadFailure = DriverError.connectionLost("reset by peer")

        model.reloadOnRequest()
        await model.waitForLoad()

        #expect(model.isStale)
        #expect(model.listing?.readAt == read)
        #expect(model.arrangement.shownCount == 1)
        for action in [SessionAction.cancelStatement, .endSession] {
            #expect(!model.canSend(action, to: model.sessions[0]))
        }

        server.loadFailure = nil
        model.reloadOnRequest()
        await model.waitForLoad()
        #expect(!model.isStale && model.canSend(.endSession, to: model.sessions[0]))
    }

    /// The selection is kept over a reload, and marked once the session is
    /// gone, until another one is selected.
    @Test func theSelectedSessionStaysSelected() async {
        let server = Server()
        let first = Self.session(1), second = Self.session(2)
        server.sessions = [first, second]
        let model = await server.loadedModel()
        model.selection = first.key
        for next in [[first, second], [second], [second]] {
            server.sessions = next
            model.reload()
            await model.waitForLoad()
            #expect(model.selection == first.key)
            #expect(model.selected?.session == first)
            #expect((model.ended != nil) == !next.contains(first))
        }
        #expect(model.arrangement.groups.flatMap(\.entries).count == 2)
        #expect(!model.canSend(.endSession, to: first))

        model.selection = second.key
        #expect(model.ended == nil)
        #expect(model.arrangement.groups.flatMap(\.entries).map(\.session) == [second])
    }

    /// Another session under the number of the selected one is not it.
    @Test func theNumberAloneIsNotTheSelection() async {
        let server = Server()
        let model = await server.loadedModel()
        model.selection = model.sessions[0].key
        server.sessions = [Self.session(4242, start: "1766400999.5")]
        model.reload()
        await model.waitForLoad()
        #expect(model.ended?.session.key.start == "1766400000.25")
        #expect(model.arrangement.groups.flatMap(\.entries).count == 2)
    }

    @Test func theTimeOfTheReadStandsLastBelowAList() {
        let date = Date(timeIntervalSince1970: 1_797_000_000), time = L("Read at \(ProcessListText.time(date))")
        #expect(ProcessListText.origin(["pg_stat_activity"], readAt: date) == "pg_stat_activity · \(time)")
        #expect(ProcessListText.origin([nil], readAt: date) == time)
    }

    @Test func hiddenSessionsAreCountedAndOneClickBringsThemBack() async {
        let server = Server()
        server.sessions = [Self.session(1), Self.session(2, state: "idle"), Self.session(3, state: "idle", role: .main)]
        let model = await server.loadedModel()
        #expect(ProcessListText.summary(of: model.arrangement).contains(L("\(2) idle")))
        model.options.hidesOwn = true
        model.options.search = "no such text"
        model.showAll()
        #expect(model.arrangement.shownCount == 3)
        #expect(ProcessListText.summary(of: model.arrangement) == ProcessListText.count(3))
    }

    // MARK: Who blocks whom

    private static func waiting(_ pid: Int64) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(pid), start: "1"), user: "alice", database: "shop", state: .waiting,
            rawState: "active", query: "UPDATE orders SET note = 'x'", waitsForLock: true
        )
    }

    /// The view that showed a jam says when it was over, until the next one.
    @Test func aJamThatClearedSaysWhen() async {
        let jam = LockWaits([LockWait(waiter: ServerSessionID(2), blocker: .session(ServerSessionID(4242)))])
        let server = Server()
        let model = await server.loadedModel()
        #expect(model.blocking.blockedCount == 0 && model.clearedAt == nil)

        server.sessions = [Self.session(4242), Self.waiting(2)]
        server.waits = jam
        model.reload()
        await model.waitForLoad()
        #expect(model.blocking.blockedCount == 1)
        #expect(model.blocking.roots.map(\.subject) == [.session(ServerSessionID(4242))])
        #expect(model.entriesByID[ServerSessionID(2)]?.session.waitsForLock == true)
        #expect(model.clearedAt == nil)

        server.sessions = [Self.session(4242)]
        server.waits = nil
        model.reload()
        await model.waitForLoad()
        let cleared = model.clearedAt
        #expect(model.blocking.blockedCount == 0)
        #expect(cleared != nil && cleared == model.listing?.readAt)

        // A later list without a jam keeps the time.
        model.reload()
        await model.waitForLoad()
        #expect(model.clearedAt == cleared)
        #expect(model.listing?.readAt != cleared)

        server.sessions = [Self.session(4242), Self.waiting(2)]
        server.waits = jam
        model.reload()
        await model.waitForLoad()
        #expect(model.clearedAt == nil)
    }

    /// A login that is not shown every session, and a server that gave
    /// only its short list, cannot be told that all is well.
    @Test func anIncompleteListGivesNoAllClear() {
        let whole = ActivityAccess(login: "alice")
        let free = ProcessListText.nobodyBlocked(access: whole, waiting: 0, cleared: nil)
        #expect(free.title == L("No session is blocked") && free.symbol == "checkmark.circle")
        let calm = ProcessListText.nothingNeedsAttention(access: whole)
        #expect(calm.title == L("Nothing needs attention") && calm.symbol == "checkmark.circle")

        for access in [ActivityAccess(missingViewPrivilege: "PROCESS"), ActivityAccess(listFailure: "Unknown column")] {
            let blocked = ProcessListText.nobodyBlocked(access: access, waiting: 0, cleared: Date())
            #expect(blocked.title == L("Blocked sessions may be hidden") && blocked.symbol == "eye.slash")
            let attention = ProcessListText.nothingNeedsAttention(access: access)
            #expect(attention.title == L("None of the listed sessions needs attention") && attention.symbol == "eye.slash")
            #expect(!attention.description.isEmpty)
            if let privilege = access.missingViewPrivilege {
                #expect(blocked.description == L("Without \(privilege) the server hides sessions that wait for a lock, and who blocks them."))
            } else {
                #expect(blocked.description == attention.description)
            }
            // Nor that nobody else is connected.
            let alone = ProcessListText.noOtherSessions(access: access)
            #expect(alone.title == L("No other session is listed") && alone.description == attention.description)
        }
        #expect(ProcessListText.noOtherSessions(access: whole).title == L("No other sessions"))

        // The list has sessions that wait, and the server named nobody
        // they wait for.
        let unnamed = ProcessListText.nobodyBlocked(access: whole, waiting: 2, cleared: nil)
        #expect(unnamed.title == L("The server named no blocker") && unnamed.symbol == "questionmark.circle")
        #expect(unnamed.description != free.description)
    }

    // MARK: What is offered

    /// Without the privilege nothing is sent, and the statement that gives
    /// it is there to copy.
    @Test func aMissingPrivilegeIsNamedAndNothingIsSent() async {
        let server = Server()
        server.sessions = [Self.session(1, missing: "pg_signal_backend"), Self.session(2, missing: "superuser")]
        let model = await server.loadedModel()

        for action in [SessionAction.cancelStatement, .endSession] {
            await model.send(action, to: model.sessions[0])
        }

        #expect(server.sent.isEmpty)
        #expect(ProcessListText.missing("pg_signal_backend").contains("pg_signal_backend"))
        #expect(model.grantStatement(for: "pg_signal_backend") == "GRANT pg_signal_backend TO \"alice\";")
        #expect(model.grantStatement(for: "superuser") == nil)
    }

    @Test func onlyWhatTheEngineAndTheSessionAllowIsOffered() async {
        let server = Server()
        server.sessions = [
            Self.session(1), Self.session(2, state: "idle"), Self.session(3, state: "background"), Self.session(4, role: .main),
        ]
        func offered(_ model: ProcessListModel) -> [[SessionAction]] {
            model.sessions.map { session in [SessionAction.cancelStatement, .endSession].filter { model.canSend($0, to: session) } }
        }
        #expect(await offered(server.loadedModel()) == [[.cancelStatement, .endSession], [.endSession], [], []])
        server.activity = SQLServerDialect().activity
        #expect(await offered(server.loadedModel()) == [[.endSession], [.endSession], [], []])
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

    /// The actions are off for a session a connection of this process holds, and
    /// stay on for one known only by the name it gave the server.
    @Test func ownSessionsAreLabelledAndOnlyThisProcessesAreProtected() {
        #expect(ProcessListText.canAct(on: Self.session(1)))
        for role in [
            OwnSessionRole.main, .metadata, .monitor, .plan, .diagram, .aiReadOnly, .reading, .privilegeCheck, .backup, .mcpRelay,
        ] {
            #expect(!ProcessListText.canAct(on: Self.session(1, role: role)), "\(role)")
            #expect(ProcessListText.label(for: role).hasPrefix("BerryDB"))
        }
        #expect(ProcessListText.canAct(on: Self.session(1, role: .mcpHelper)))
        #expect(Set([
            OwnSessionRole.main, .metadata, .monitor, .plan, .diagram, .aiReadOnly, .reading, .privilegeCheck, .backup, .mcpRelay,
            .mcpHelper,
        ].map(ProcessListText.label(for:))).count == 11)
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
            "State",
            "Cancel Statement",
            "End Session",
            "Keep Running",
            "Copy Statement for the Administrator",
            "Your login lacks %@, so it cannot act on this session.",
            "Sending…",
            "Cancelling",
            "Ending",
            "Still cancelling",
            "Still ending",
            "Undoing changes",
            "Undoing changes, %@",
            "Cancelled",
            "Ended",
            "Result unknown",
            "This is a process of the server itself and cannot be ended here.",
            "The connection dropped before the server answered, so it is not known whether this was carried out. Reload the list to see.",
            "This cancels the statement of another database session. The session stays open.",
            "Its open transaction will be undone. That can take a while, and its locks stay until it is done.",
            "Needs Attention",
            "All Sessions",
            "Search sessions",
            "Group by",
            "No Groups",
            "By %@",
            "Group",
            "Hide BerryDB's Own Sessions",
            "Application",
            "Client",
            "Not reported",
            "Waits for",
            "Running",
            "Transaction",
            "Statement",
            "Database",
            "Sessions",
            "How long the statement has run. Marked after 1 minute.",
            "How long the transaction has been open. Marked when the session sits idle in it for more than 5 minutes.",
            "a lock",
            "Waits for a lock",
            "Hidden by your privileges",
            "Idle in transaction",
            "Waiting",
            "Server process",
            "Unknown",
            "1 session",
            "%lld sessions",
            "%lld idle",
            "%lld of the server's own",
            "%lld of BerryDB",
            "%lld without your privileges",
            "%lld not found by the search",
            "%lld of %@ shown. Hidden: %@",
            "Session %@",
            "running for %@",
            "transaction open for %@",
            "Transaction open for",
            "State as the server names it",
            "Details of session %@",
            "Last statement",
            "Copy Statement",
            "Your login lacks %@, so the server leaves out sessions of others or what they do.",
            "This list is from %@. It could not be read again, so nothing can be done with it: %@",
            "No session matches",
            "Look for a user, an application, a database, a client or a part of the statement.",
            "Nothing needs attention",
            "No session runs a statement, waits for a lock or sits idle in an open transaction.",
            "Show All",
            "Read at %@",
            "Refresh",
            "Off",
            "Every %lld seconds",
            "%lld s",
            "Refresh: off",
            "How often the list is read again. A server that takes long to answer is asked less often.",
            "Pause Refreshing",
            "Go On Refreshing",
            "Sessions over the last minutes",
            "Click a moment to see its list.",
            "%@: %lld running, %lld waiting, %lld idle in transaction",
            "This is the list of %@. Nothing can be done with it.",
            "Back to Now",
            "Refreshing stopped after %lld failed reads. This list is from %@, so nothing can be done with it: %@",
            "Resume",
            "Only the numbers of this moment are left",
            "The oldest lists are let go when they take too much memory.",
            "Show",
            "Copy",
            "Blocking",
            "Blocks",
            "Who blocks whom",
            "Show Who Blocks Whom",
            "1 session is blocked by %lld",
            "%lld sessions are blocked by %lld",
            "%@, listed at its other row",
            "%@, up to %@",
            "a row of %@",
            "a row",
            "the table %@",
            "a table",
            "a lock (%@)",
            "No longer listed",
            "Prepared transaction",
            "Not a session",
            "Deadlock",
            "The session ended, or its lock was passed on, while the list was read.",
            "%@ belongs to no session. It keeps its locks until it is committed or rolled back by its name.",
            "It belongs to no session and keeps its locks until it is committed or rolled back. The server gave no name for it; on MySQL and MariaDB, XA RECOVER lists the names.",
            "These sessions wait for each other. The server usually ends the statement of one of them.",
            "Your login may not see who blocks these sessions.",
            "The server does not say who blocks these sessions.",
            "Level %lld",
            "waits for %@",
            "blocks %@",
            "Your login lacks %@, so the server does not say who blocks whom.",
            "The server did not say who blocks whom. Reload to ask again.",
            "This server does not report who holds a table that others wait to change or to read, so such a wait is listed without its cause.",
            "To have it reported, the owner of the server sets performance_schema=ON and performance-schema-instrument='wait/lock/metadata/sql/mdl=ON' in the server's configuration and restarts the server.",
            "An administrator can turn on wait/lock/metadata/sql/mdl in performance_schema.setup_instruments. The server then reports it for new locks, until it restarts.",
            "No session is blocked",
            "Blocked sessions may be hidden",
            "Without %@ the server hides sessions that wait for a lock, and who blocks them.",
            "Your login may not see who this session belongs to or what it does.",
            "No other session is listed",
            "None of the listed sessions needs attention",
            "The server leaves out sessions or what they do, so this is not the whole picture.",
            "The server named no blocker",
            "1 session was listed as waiting for a lock. The wait may have ended while the list was read.",
            "%lld sessions were listed as waiting for a lock. The waits may have ended while the list was read.",
            "The server did not answer the full list, so open transactions and waits for a row are not known: %@",
            "The last ones were free again when the list was read at %@.",
            "Sessions that wait for a lock appear here, below the one they wait for.",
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

    /// The Processes tab keeps what it shows while it is open, whichever
    /// tab is in front.
    @Test func theProcessesTabKeepsItsStateUntilItCloses() async throws {
        defer { store.remove() }
        let (viewModel, _) = try await openWorkspace()

        viewModel.openTool(.processes)
        let model = try #require(viewModel.processes)
        model.options.search = "orders"
        viewModel.openTool(.history)
        viewModel.openTool(.processes)
        #expect(viewModel.processes === model)

        viewModel.closeTab(id: "tool:processes")
        #expect(viewModel.processes == nil)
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
    private func write(_ name: String, _ model: ProcessListModel, height: CGFloat = 520) async throws {
        try await ViewSnapshot.write(
            "processes-\(name)", size: CGSize(width: 1000, height: height), settle: .milliseconds(400),
            ProcessListView(model: model, onClose: {})
        )
    }

    /// The view of a server that lists `sessions`, after `prepare` set the
    /// model up.
    private func write(
        _ name: String, _ sessions: [SessionSnapshot], access: ActivityAccess = ActivityAccess(login: "alice"),
        waits: LockWaits? = nil, height: CGFloat = 520, prepare: (ProcessListModel) async -> Void = { _ in }
    ) async throws {
        let server = Server()
        server.sessions = sessions
        server.access = access
        server.waits = waits
        let model = await server.loadedModel()
        await prepare(model)
        try await write(name, model, height: height)
    }

    static func session(
        _ pid: Int64, _ state: SessionActivityState, raw: String? = nil, user: String = "shop_app", app: String? = "checkout",
        client: String? = "10.0.4.17", query: String = "UPDATE orders SET status = 'paid' WHERE id = 1042", running: Double? = nil,
        open: Double? = nil, wait: String? = nil, waits: Bool = false, progress: Double? = nil, step: String? = nil,
        missing: String? = nil, role: OwnSessionRole? = nil
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(pid), start: "1"), user: user, database: "shop", clientAddress: client, application: app,
            state: state, rawState: raw ?? "\(state)", query: query, statementAge: running.map { .seconds($0) },
            transactionAge: open.map { .seconds($0) }, wait: wait, waitsForLock: waits,
            progress: ActivityProgress(percent: progress, step: step), missingPrivilege: missing, ownRole: role
        )
    }

    private static let busy: [SessionSnapshot] = [
        session(4201, .idleInTransaction, open: 842),
        session(4202, .waiting, query: "UPDATE orders SET note = 'x'\nWHERE id = 1042", running: 95, open: 96, wait: "Lock: transactionid", waits: true),
        session(
            4203, .active, user: "etl", app: "nightly load", query: "CREATE INDEX CONCURRENTLY orders_by_day ON orders (created_at)",
            running: 372, wait: "IO: DataFileRead", progress: 41, step: "building index: scanning table"
        ),
        session(4204, .active, user: "report", app: "Metabase", query: "SELECT count(*) FROM order_items", running: 3),
        session(4205, .active, user: "alice", app: "BerryDB", query: "SELECT 1", running: 1, role: .main),
        session(4206, .undoing, user: "etl", app: "nightly load", query: "DELETE FROM events", running: 60, open: 61, progress: 30),
    ]
    private static let idle = (0..<281).map { session(Int64(5000 + $0), .idle, query: "SELECT 1") }
    private static let mixed = busy + idle + [session(90, .background, user: "", app: "", client: nil, query: "")]

    @Test func attention() async throws {
        try await write("attention", Self.mixed)
        try await write("details", Self.mixed, height: 640) { $0.selection = Self.mixed[2].key }
        try await write("grouped", Self.mixed) { $0.options.grouping = .application }
        try await write("nothing", Array(Self.mixed.suffix(12)))
        try await write("no-match", Self.mixed) { $0.options.search = "warehouse" }
    }

    /// Before there is a list: none to show, none yet, none to get.
    @Test func withoutAList() async throws {
        let empty = Server()
        empty.sessions = []
        try await write("empty", empty.loadedModel())

        let refusing = Server()
        refusing.loadFailure = DriverError.queryFailed(message: "permission denied for view pg_stat_activity", code: nil)
        try await write("failed", refusing.model())

        let slow = Server()
        let hold = Hold()
        slow.hold = hold
        try await write("loading", slow.model())
        await hold.open()
    }

    @Test func limits() async throws {
        let theirs = Self.session(4201, .idleInTransaction, open: 842, missing: "pg_signal_backend")
        let concealed = Self.session(
            4300, .unknown, raw: "", user: "billing", app: nil, client: nil, query: "<insufficient privilege>", missing: "pg_read_all_stats"
        )
        try await write(
            "privileges", [theirs, concealed], access: ActivityAccess(login: "alice", missingViewPrivilege: "pg_read_all_stats"),
            height: 600
        ) { model in
            model.options.scope = .all
            model.selection = theirs.key
        }
        // What the list does not have, it cannot give the all-clear for.
        let lacking = ActivityAccess(login: "alice", missingViewPrivilege: "PROCESS")
        try await write("empty-limited", [], access: lacking)
        try await write("nothing-limited", Array(Self.mixed.suffix(12)), access: lacking)
        try await writeBlocking("free-limited", [Self.session(4204, .active, running: 2)], LockWaits(), access: lacking)
        let short = ActivityAccess(login: "alice", listFailure: "Unknown column 'trx_started' in 'field list'")
        try await write("short-list", Self.busy, access: short)
    }

    /// The selected session has ended, and then the list cannot be read
    /// again: the view reads it once more when it appears.
    @Test func lost() async throws {
        let server = Server()
        server.sessions = Self.mixed
        let model = await server.loadedModel()
        model.selection = Self.mixed[0].key
        server.sessions = Array(Self.mixed.dropFirst())
        model.reload()
        await model.waitForLoad()
        server.loadFailure = DriverError.connectionLost("reset by peer")
        try await write("lost", model, height: 640)
    }

    /// Ten minutes of a server on which a jam grew and cleared, with a gap
    /// while nobody looked, and one moment of it.
    @Test func overTime() async throws {
        let server = Server()
        let model = server.model()
        let start = Date(timeIntervalSince1970: 1_766_400_000)
        for step in 0..<120 where !(70..<86).contains(step) {
            let waiting = max(0, 12 - abs(step - 45) / 2)
            let running = 6 + (step * 7) % 5
            let open = step > 30 && step < 60 ? 3 : 1
            var sessions: [SessionSnapshot] = []
            for id in 0..<running { sessions.append(Self.session(Int64(100 + id), .active, running: 2)) }
            for id in 0..<waiting {
                sessions.append(Self.session(Int64(200 + id), .waiting, running: 9, wait: "Lock: tuple", waits: true))
            }
            for id in 0..<open { sessions.append(Self.session(Int64(300 + id), .idleInTransaction, open: 80)) }
            server.sessions = sessions
            server.readAt = start.addingTimeInterval(Double(step) * 5)
            if step == 86 { model.close() }
            model.reload()
            await model.waitForLoad()
        }
        model.refresh(every: .fiveSeconds)
        model.pauseRefreshing(true)
        try await write("live", model)
        for width in [320, 480] as [CGFloat] {
            try await ViewSnapshot.write(
                "processes-live-\(Int(width))", size: CGSize(width: width, height: 560), settle: .milliseconds(400),
                ProcessListView(model: model, onClose: {})
            )
        }
        try await write("live-low", model, height: 400)
        model.show(model.history.moments[45])
        await model.waitForPast()
        model.selection = model.sessions.last?.key
        try await write("past", model, height: 640)
        model.show(SessionHistory.Moment(id: -1, readAt: start, counts: .init(), followsGap: false))
        await model.waitForPast()
        try await write("past-numbers", model)

        let failing = Server()
        failing.sessions = Self.mixed
        let stopped = failing.model(interval: .fiveSeconds)
        stopped.appear()
        await stopped.waitForLoad()
        failing.loadFailure = DriverError.connectionLost("reset by peer")
        for _ in 0..<20_000 where !stopped.hasStopped { try await Task.sleep(for: .milliseconds(1)) }
        #expect(stopped.hasStopped)
        try await write("stopped", stopped)
    }

    @Test func manySessions() async throws {
        let many = (0..<5000).map { number -> SessionSnapshot in
            let state: SessionActivityState = number.isMultiple(of: 9) ? .idleInTransaction : .active
            let running = Double(number % 700)
            let open = Double(number % 900)
            return Self.session(Int64(number + 100), state, running: running, open: open)
        }
        try await write("5000", many)
    }

    // MARK: Blocking

    private func writeBlocking(
        _ name: String, _ sessions: [SessionSnapshot], _ waits: LockWaits, access: ActivityAccess = ActivityAccess(login: "alice"),
        height: CGFloat = 460, selecting selected: SessionSnapshot? = nil
    ) async throws {
        try await write(name, sessions, access: access, waits: waits, height: height) { model in
            model.options.scope = .blocking
            model.selection = selected?.key
        }
    }

    private static func waiting(_ pid: Int64, seconds: Double, query: String = "UPDATE orders SET note = 'x' WHERE id = 1042") -> SessionSnapshot {
        session(pid, .waiting, query: query, running: seconds, open: seconds, wait: "Lock: transactionid", waits: true)
    }

    @Test func blocking() async throws {
        let root = Self.session(4201, .idleInTransaction, open: 842)
        let change = Self.waiting(4310, seconds: 200, query: "ALTER TABLE orders ADD COLUMN channel text")
        let first = Self.waiting(4300, seconds: 640)
        let readers = (0..<6).map { number -> SessionSnapshot in
            Self.waiting(Int64(4320 + number), seconds: Double(190 - number * 7), query: "SELECT * FROM orders WHERE id = \(number)")
        }
        func wait(_ waiter: SessionSnapshot, _ blocker: SessionSnapshot, lock: String = "table") -> LockWait {
            LockWait(waiter: waiter.id, blocker: .session(blocker.id), object: "public.orders", lock: lock, age: waiter.statementAge)
        }
        var held = [wait(first, root, lock: "row"), wait(change, root), wait(change, first)]
        held += readers.map { wait($0, change) }
        let jam = LockWaits(held)
        let sessions = [root, first, change] + readers
        try await writeBlocking("jam", sessions, jam, height: 640, selecting: root)
        try await write("jam-notice", sessions + Self.mixed.suffix(40), waits: jam)
        let circle = LockWaits([wait(first, change, lock: "row"), wait(change, first, lock: "row"), wait(readers[0], change)])
        try await writeBlocking("deadlock", [first, change, readers[0]], circle)
        let nightly = LockWait(waiter: first.id, blocker: .prepared("nightly-close"), object: "public.orders", age: .seconds(640))
        try await writeBlocking("prepared", [first], LockWaits([nightly]))
        let lacking = LockWaits([wait(readers[0], first)], missingPrivilege: "SELECT ON performance_schema.*")
        try await writeBlocking("hidden", [first, readers[0]], lacking)
        for missing in TableLockSwitch.allCases {
            let waits = LockWaits(omitsTableLocks: true, tableLockSwitch: missing)
            let access = ActivityAccess(login: "alice", source: "performance_schema.processlist")
            try await writeBlocking("unreported-\(missing.rawValue)", [change], waits, access: access)
        }
        try await writeBlocking("unread", [change], LockWaits(isRead: false))
        try await writeBlocking("free", [Self.session(4204, .active, running: 2)], LockWaits())
        try await writeBlocking("unnamed", [change], LockWaits())
    }

    /// The jam is over when the list is read again.
    @Test func cleared() async throws {
        let root = Self.session(4201, .idleInTransaction, open: 842)
        let waiter = Self.waiting(4300, seconds: 640)
        let server = Server()
        server.sessions = [root, waiter]
        server.waits = LockWaits([LockWait(waiter: waiter.id, blocker: .session(root.id), object: "public.orders")])
        let model = await server.loadedModel()
        model.options.scope = .blocking
        server.sessions = [root]
        server.waits = nil
        model.reload()
        await model.waitForLoad()
        try await write("cleared", model, height: 460)
    }
}
