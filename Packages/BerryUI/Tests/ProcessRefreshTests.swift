import AppKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// A server and a clock that stand still until the test moves them.
@MainActor
private final class Watched {
    var sessions = [ProcessListStateTests.session(1), ProcessListStateTests.session(2)]
    var failure: (any Error)?
    var outcome = SessionActionOutcome.sent
    /// Called while the confirmation of an action is open.
    var onAsk: () async -> Void = {}
    /// How long the server takes for a read.
    var readTime: Duration = .zero
    /// Called while a read is under way.
    var onRead: () -> Void = {}
    private(set) var reads = 0
    /// How many of them followed the list on show.
    private(set) var refreshes = 0
    private(set) var sent = 0
    /// What the model waited for between two reads.
    private(set) var waits: [Duration] = []
    private(set) var chosen: [RefreshInterval] = []
    private var time = ContinuousClock.now
    private var date = Date(timeIntervalSince1970: 1_766_400_000)
    /// The waits that run now, as a timer would.
    private var timers: [Int: CheckedContinuation<Void, any Error>] = [:]
    var runningTimers: Int { timers.count }

    func model(interval: RefreshInterval = .fiveSeconds, activity: ActivitySQL? = PostgresDialect().activity) -> ProcessListModel {
        ProcessListModel(
            activity: activity, interval: interval, load: { try self.read(following: $0) },
            send: { _, _, _ in
                self.sent += 1
                await self.onAsk()
                return self.outcome
            },
            pause: { try await self.pause($0) }, clock: { MainActor.assumeIsolated { self.time } },
            onIntervalChange: { self.chosen.append($0) }
        )
    }

    /// A model whose view is on screen and that has read its first list.
    func watchedModel(
        interval: RefreshInterval = .fiveSeconds, activity: ActivitySQL? = PostgresDialect().activity
    ) async -> ProcessListModel {
        let model = self.model(interval: interval, activity: activity)
        model.appear()
        await model.waitForLoad()
        return model
    }

    private func read(following earlier: ServerActivityListing?) throws -> ServerActivityListing {
        reads += 1
        if earlier != nil { refreshes += 1 }
        time += readTime
        onRead()
        if let failure { throw failure }
        return ServerActivityListing(sessions: sessions, access: ActivityAccess(login: "alice"), readAt: date, connectionID: UUID())
    }

    /// Ends when its time has passed or, like `Task.sleep`, when it is
    /// cancelled.
    private func pause(_ wait: Duration) async throws {
        try Task.checkCancellation()
        waits.append(wait)
        let number = waits.count
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                self.timers[number] = continuation
                if Task.isCancelled { self.cancel(number) }
            }
        } onCancel: {
            // At once where it can be, so that a wait that is over is never
            // taken for the one that runs.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.cancel(number) }
            } else {
                Task { @MainActor in self.cancel(number) }
            }
        }
    }

    private func cancel(_ number: Int) {
        if let timer = timers.removeValue(forKey: number) { timer.resume(throwing: CancellationError()) }
    }

    /// False, with an issue, when `isThere` never came. Counted in turns and
    /// not in time: each lets the others work, however busy the machine is.
    private func reaches(_ what: String, _ isThere: () -> Bool) async -> Bool {
        for _ in 0..<20_000 where !Task.isCancelled {
            if isThere() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("never happened: \(what)")
        return false
    }

    /// Lets what was started or cancelled come to its next wait, which takes
    /// a few turns of the main actor. In a run of the whole module each turn
    /// waits for those of thousands of other tests, so they are kept few.
    func settle() async {
        for _ in 0..<10 { await Task.yield() }
    }

    /// Returns once the action went to the server. By then the list has given
    /// up the wait it was in.
    func untilSent() async { _ = await reaches("the action", { sent > 0 }) }

    func pass(_ duration: Duration) {
        time += duration
        date += duration.seconds
    }

    /// Lets the time of the wait pass, and returns once the list was read.
    func refresh(_ model: ProcessListModel) async {
        let before = reads
        guard await reaches("a wait before the next read", { timers[waits.count] != nil }) else { return }
        #expect(timers.count == 1)
        pass(waits.last ?? .zero)
        if let timer = timers.removeValue(forKey: waits.count) { timer.resume() }
        guard await reaches("the next read", { reads > before }) else { return }
        await model.waitForLoad()
        guard await reaches("the wait after the read", { !model.isRefreshWaiting || timers[waits.count] != nil }) else { return }
        #expect(reads == before + 1)
    }
}

@MainActor
@Suite("Process refresh", .timeLimit(.minutes(5)))
struct ProcessRefreshTests {
    private static func session(_ pid: Int64, _ query: String = "SELECT 1") -> SessionSnapshot {
        ProcessListStateTests.session(pid, query: query)
    }

    private static func pids(_ model: ProcessListModel) -> [String] {
        model.arrangement.groups.flatMap(\.entries).map(\.session.id.text)
    }

    @Test func aNewSessionAppearsAfterOneIntervalAndTheSelectedOneKeepsItsPlace() async {
        let server = Watched()
        server.sessions = [Self.session(1), Self.session(2), Self.session(3)]
        let model = await server.watchedModel()
        model.selection = Self.session(2).key
        #expect(Self.pids(model) == ["1", "2", "3"])

        // One that sorts before the others, by the server's order.
        server.sessions = [Self.session(9), Self.session(1), Self.session(2), Self.session(3)]
        await server.refresh(model)

        // The second is the one that runs now.
        #expect(server.waits == [.seconds(5), .seconds(5)] && server.runningTimers == 1)
        #expect(server.reads == 2 && server.refreshes == 1)
        #expect(Self.pids(model) == ["9", "2", "1", "3"])
        #expect(model.selection == Self.session(2).key && model.state == .loaded)
        #expect(model.isRefreshWaiting)

        // Reload puts it where it belongs.
        model.reloadOnRequest()
        await model.waitForLoad()
        #expect(Self.pids(model) == ["9", "1", "2", "3"])
        #expect(server.refreshes == 1)
    }

    /// Nobody sees the list, so nobody reads it.
    @Test func nothingIsReadWhileTheListIsOutOfSight() async throws {
        let server = Watched()
        let model = await server.watchedModel()
        for isTab in [true, false] {
            let reads = server.reads
            if isTab { model.disappear() } else { model.isAway = true }
            #expect(!model.isRefreshWaiting)
            server.pass(.seconds(60))
            #expect(server.reads == reads)
            if isTab {
                model.appear()
                await model.waitForLoad()
            } else {
                model.isAway = false
                await server.refresh(model)
                #expect(server.waits.contains(.zero))
            }
            #expect(server.reads == reads + 1)
            #expect(model.isRefreshWaiting)
            // The chart shows that nothing was read meanwhile.
            #expect(model.history.moments.last?.followsGap == true)
            await server.refresh(model)
            #expect(model.history.moments.last?.followsGap == false)
        }
        // Closed, and shown again behind a window that is in the Dock.
        model.isAway = true
        model.disappear()
        let reads = server.reads
        model.appear()
        await model.waitForLoad()
        #expect(server.reads == reads && !model.isRefreshWaiting)
    }

    @Test func aPausedListStaysAsItIs() async {
        let server = Watched()
        let model = await server.watchedModel()
        model.pauseRefreshing(true)
        #expect(!model.isRefreshWaiting)
        // Coming back to the tab does not take away what is being read.
        model.disappear()
        model.appear()
        await model.waitForLoad()
        #expect(server.reads == 1)
        // Reload does, once.
        model.reloadOnRequest()
        await model.waitForLoad()
        #expect(server.reads == 2 && !model.isRefreshWaiting)

        model.pauseRefreshing(false)
        await server.refresh(model)
        #expect(server.reads == 3)
    }

    /// The next read waits until the slow one is over, and then for nine
    /// times as long as that took.
    @Test func aSlowServerIsAskedLessOften() async {
        let server = Watched()
        server.readTime = .milliseconds(100)
        let model = await server.watchedModel()
        await server.refresh(model)
        server.readTime = .seconds(4)
        await server.refresh(model)
        server.readTime = .zero
        await server.refresh(model)
        #expect(server.waits == [.milliseconds(4900), .milliseconds(4900), .seconds(36), .seconds(5)])
        #expect(server.reads == 4)
    }

    /// Half a minute for one read does not keep the list from being read for
    /// five, and the menu tells how often it is.
    @Test func aVerySlowServerIsAskedAfterAMinuteAtTheLatest() async {
        let server = Watched()
        // Opening the connection says nothing about the server.
        server.readTime = .seconds(30)
        let model = await server.watchedModel()
        #expect(model.slowedTo == nil)
        await server.refresh(model)
        await server.settle()
        #expect(server.waits == [.zero, ProcessListModel.longestRest])
        #expect(model.slowedTo == 90)
        #expect(ActivityChart(model: model, isLow: false).rhythm(isShort: false) == L("Slowed to every \(90) seconds"))
        server.readTime = .milliseconds(10)
        await server.refresh(model)
        #expect(model.slowedTo == nil)
        #expect(ActivityChart(model: model, isLow: false).rhythm(isShort: false) == RefreshInterval.fiveSeconds.title)
    }

    /// The Mac goes to sleep during a read, and its answer comes hours later.
    @Test func theListIsReadAgainAtOnceAfterASleepDuringARead() async {
        let server = Watched()
        let model = await server.watchedModel()
        server.onRead = {
            model.isAway = true
            server.pass(.seconds(3_600))
            model.isAway = false
        }
        await server.refresh(model)
        server.onRead = {}
        await server.settle()
        #expect(server.reads == 2 && server.waits.last == .zero)
        #expect(model.slowedTo == nil)
        await server.refresh(model)
        await server.settle()
        #expect(server.reads == 3 && server.waits.last == .seconds(5))
    }

    /// A window comes into sight many times a minute.
    @Test func comingBackSoonBringsNoReadBeforeItsTime() async {
        let server = Watched()
        let model = await server.watchedModel()
        for _ in 0..<5 {
            model.isAway = true
            server.pass(.milliseconds(500))
            model.isAway = false
        }
        await server.settle()
        #expect(server.reads == 1 && server.runningTimers == 1)
        #expect(server.waits.last == .milliseconds(2_500))
        // Refreshing by itself is off, and stays so.
        model.refresh(every: .off)
        model.isAway = true
        server.pass(.seconds(3_600))
        model.isAway = false
        await server.settle()
        #expect(server.reads == 1)
    }

    @Test func thePauseIsWrittenWhereTheIntervalIs() async {
        let model = await Watched().watchedModel()
        let chart = ActivityChart(model: model, isLow: false)
        model.pauseRefreshing(true)
        #expect(chart.rhythm(isShort: false) == L("Paused") && chart.rhythm(isShort: true) == L("Paused"))
        model.pauseRefreshing(false)
        #expect(chart.rhythm(isShort: true) == L("\(5) s"))
    }

    /// The first looks after an action come soon, since the person waits for
    /// them. A session that takes long to end is not watched more often than
    /// the list is.
    @Test func aSlowServerIsLookedAtLessOftenAfterAnAction() async throws {
        let server = Watched()
        server.readTime = .seconds(4)
        let model = await server.watchedModel()
        let sending = Task { await model.send(.cancelStatement, to: ProcessListStateTests.session(1)) }
        await server.untilSent()
        for _ in 0..<5 { await server.refresh(model) }
        let looks: [Duration] = [.milliseconds(500), .seconds(1), .seconds(1), .seconds(2), .seconds(36)]
        #expect(Array(server.waits.dropFirst().prefix(5)) == looks)
        #expect(server.sent == 1 && server.reads == 6)
        model.close()
        await sending.value
    }

    /// Neither does an action make a list that costs more be read more often.
    @Test func sqlServerIsLookedAtEveryTenSecondsAfterAnAction() async {
        let server = Watched()
        let model = await server.watchedModel(interval: .off, activity: SQLServerDialect().activity)
        let sending = Task { await model.send(.endSession, to: ProcessListStateTests.session(1)) }
        await server.untilSent()
        for _ in 0..<5 { await server.refresh(model) }
        #expect(server.waits.prefix(5) == [.milliseconds(500), .seconds(1), .seconds(1), .seconds(2), .seconds(10)])
        model.close()
        await sending.value
    }

    /// A list that is not refreshed has no timer that runs, whatever stopped
    /// it, and time that passes brings no read.
    @Test(arguments: Stop.allCases)
    func aListThatIsNotRefreshedHasNoTimer(stop: Stop) async {
        let server = Watched()
        let model = await server.watchedModel()
        await server.settle()
        #expect(server.runningTimers == 1)
        switch stop {
        case .paused: model.pauseRefreshing(true)
        case .hidden: model.disappear()
        case .away: model.isAway = true
        case .closed: model.close()
        case .off: model.refresh(every: .off)
        case .failed:
            server.failure = DriverError.connectionLost("reset by peer")
            for _ in 0..<ProcessListModel.failureLimit { await server.refresh(model) }
        }
        await server.settle()
        #expect(server.runningTimers == 0 && !model.isRefreshWaiting)
        let (reads, waits) = (server.reads, server.waits.count)
        server.pass(.seconds(3_600))
        await server.settle()
        #expect(server.reads == reads && server.waits.count == waits)
    }

    enum Stop: CaseIterable { case paused, hidden, away, closed, off, failed }

    /// Stopped while the server still answers: the end of that read starts
    /// no wait.
    @Test func aReadThatEndsAfterTheListWasHiddenStartsNoTimer() async {
        let server = Watched()
        let model = server.model()
        model.appear()
        model.disappear()
        await model.waitForLoad()
        await server.settle()
        #expect(server.reads == 1 && server.runningTimers == 0)
    }

    /// However often the list is paused, hidden and shown again, one timer
    /// runs, and no read comes without a whole interval before it.
    @Test func oneTimerRunsAndEachReadHasAWaitBeforeIt() async {
        let server = Watched()
        let model = await server.watchedModel()
        for _ in 0..<20 {
            model.pauseRefreshing(true)
            model.pauseRefreshing(false)
        }
        await server.settle()
        #expect(server.runningTimers == 1 && server.reads == 1)
        let before = server.waits.count
        for _ in 0..<5 { await server.refresh(model) }
        #expect(server.reads == 6 && server.runningTimers == 1)
        #expect(server.waits.dropFirst(before) == ArraySlice(Array(repeating: Duration.seconds(5), count: 5)))
    }

    @Test func refreshingStopsAfterFailuresAndGoesOnWhenAsked() async {
        let server = Watched()
        let model = await server.watchedModel()
        server.failure = DriverError.connectionLost("reset by peer")
        for number in 1...ProcessListModel.failureLimit {
            await server.refresh(model)
            #expect(model.failures == number)
            #expect(model.isStale && model.listing != nil)
            #expect(model.hasStopped == (number == ProcessListModel.failureLimit))
        }
        // A network that comes back after half a minute is waited for.
        #expect(server.waits.suffix(3) == [.seconds(5), .seconds(10), .seconds(40)])
        #expect(!model.isRefreshWaiting)
        #expect(ActivityChart(model: model, isLow: false).rhythm(isShort: false) == L("Stopped"))
        #expect(!model.canSend(.endSession, to: model.sessions[0]))

        server.failure = nil
        model.reloadOnRequest()
        await model.waitForLoad()
        #expect(!model.hasStopped && !model.isStale && model.failures == 0)
        #expect(model.isRefreshWaiting)

        // One that worked in between starts the count again.
        server.failure = DriverError.connectionLost("reset by peer")
        await server.refresh(model)
        server.failure = nil
        await server.refresh(model)
        #expect(model.failures == 0 && model.state == .loaded)

        // So does coming back, after a sleep for example.
        server.failure = DriverError.connectionLost("reset by peer")
        for _ in 1..<ProcessListModel.failureLimit { await server.refresh(model) }
        model.isAway = true
        model.isAway = false
        #expect(model.failures == 0 && model.isRefreshWaiting)
    }

    // MARK: Acting

    /// The list stands still while its confirmation is open, and the looks
    /// that follow the action are what refreshes it afterwards.
    @Test func nothingIsReadWhileAQuestionIsOpen() async {
        let server = Watched()
        server.outcome = .declined
        let model = await server.watchedModel()
        server.onAsk = {
            #expect(!model.isRefreshWaiting)
            model.pauseRefreshing(false)
            await server.settle()
            #expect(!model.isRefreshWaiting && server.runningTimers == 0)
        }
        await model.send(.endSession, to: model.sessions[0])
        #expect(server.sent == 1 && server.reads == 1)
        #expect(model.isRefreshWaiting)
    }

    /// The row that was clicked is no longer what the server last said.
    @Test func whatChangedBetweenTheLookAndTheClickIsNotActedOn() async {
        let server = Watched()
        let model = await server.watchedModel()
        let seen = model.sessions[0]
        server.sessions = [Self.session(1, "DELETE FROM orders")]
        await server.refresh(model)

        for action in [SessionAction.cancelStatement, .endSession] {
            await model.send(action, to: seen)
            #expect(model.actionError == ProcessListModel.message(for: .sessionChanged))
        }
        #expect(server.sent == 0)
    }

    // MARK: The past

    @Test func aPastListIsOnlyLookedAt() async throws {
        let server = Watched()
        server.sessions = [Self.session(1), Self.session(7)]
        let model = await server.watchedModel()
        server.sessions = [Self.session(2)]
        await server.refresh(model)
        let first = try #require(model.history.moments.first)

        model.show(first)
        await model.waitForPast()
        #expect(model.sessions.map(\.id.text) == ["1", "7"])
        #expect(model.past?.moment == first && model.listing?.readAt == first.readAt)
        let old = model.sessions[0]
        for action in [SessionAction.cancelStatement, .endSession] {
            #expect(!model.canSend(action, to: old))
            await model.send(action, to: old)
        }
        #expect(server.sent == 0)

        // The present goes on, and does not take the place of the past.
        model.selection = old.key
        server.sessions = [Self.session(3)]
        await server.refresh(model)
        #expect(model.sessions.map(\.id.text) == ["1", "7"])
        #expect(model.selected?.session.key == old.key && model.ended == nil)

        // Escape leaves the past, not the tab. The session that was looked
        // at there is over.
        #expect(!model.closes(onEscape: true))
        #expect(model.past == nil && model.sessions.map(\.id.text) == ["3"])
        #expect(model.ended?.session.key == old.key)
        #expect(!model.canSend(.endSession, to: old))
        #expect(model.closes(onEscape: true))
    }

    @Test func aMomentWhoseListWasLetGoHasItsNumbers() async {
        let server = Watched()
        let model = await server.watchedModel()
        let gone = SessionHistory.Moment(id: -1, readAt: Date(), counts: .init(), followsGap: false)
        model.show(gone)
        await model.waitForPast()
        #expect(model.past?.moment == gone && model.past?.reading == nil)
        #expect(model.listing == nil && model.sessions.isEmpty && model.arrangement.shownCount == 0)
        model.showNow()
        #expect(model.sessions.count == 2)
    }

    // MARK: The choice

    @Test func theIntervalCanBeChosen() async {
        let server = Watched()
        let model = await server.watchedModel()
        #expect(model.intervals == RefreshInterval.allCases)
        model.refresh(every: .off)
        #expect(!model.isRefreshWaiting)
        model.refresh(every: .thirtySeconds)
        #expect(server.chosen == [.off, .thirtySeconds])
        await server.refresh(model)
        await server.refresh(model)
        #expect(server.waits.last == .seconds(30))
        #expect(Set(RefreshInterval.allCases.map(\.title)).count == RefreshInterval.allCases.count)
    }

    /// Its list costs more, so what was chosen on another server is too
    /// often here.
    @Test func sqlServerIsAskedEveryTenSecondsAtTheMost() {
        let model = Watched().model(interval: .twoSeconds, activity: SQLServerDialect().activity)
        #expect(model.interval == .tenSeconds)
        #expect(model.intervals == [.off, .tenSeconds, .thirtySeconds])
        #expect(Watched().model(interval: .off, activity: SQLServerDialect().activity).interval == .off)
    }

    // MARK: The window

    private final class SeenWindow: NSWindow {
        var isSeen = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    @Test func aWindowThatNobodyCanSeeIsOutOfSight() {
        func makeWindow() -> SeenWindow {
            let window = SeenWindow(
                contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true
            )
            window.isReleasedWhenClosed = false
            return window
        }
        let window = makeWindow()
        var reports: [Bool] = []
        let view = WindowSightObserver.ObserverView { reports.append($0) }
        window.contentView = view
        // It is about to open.
        #expect(reports.isEmpty)
        window.isSeen = true
        makeWindow().isSeen = false
        #expect(reports.isEmpty)
        window.isSeen = false
        window.isSeen = true
        #expect(reports == [true, false])
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(reports == [true, false, true, false])
        window.contentView = nil
        window.isSeen = false
        #expect(reports.count == 4)
    }

    // MARK: The chart

    @Test func theLinesStopWhereNothingWasRead() {
        let gaps = [true, false, false, true, true, false]
        let moments = gaps.enumerated().map { index, gap in
            SessionHistory.Moment(id: index, readAt: Date(timeIntervalSince1970: Double(index) * 60), counts: .init(), followsGap: gap)
        }
        #expect(ActivityChart.runs(of: moments).map { $0.map(\.id) } == [[0, 1, 2], [3], [4, 5]])
        #expect(ActivityChart.runs(of: []).isEmpty)

        let scale = ActivityChart.Scale(moments, size: CGSize(width: 308, height: 40))
        #expect(moments.map(scale.x) == [4, 64, 124, 184, 244, 304])
        #expect(scale.nearest(to: 100, in: moments)?.id == 2)
        #expect(scale.nearest(to: -50, in: moments)?.id == 0)
        #expect(scale.nearest(to: 5, in: []) == nil)
        #expect(scale.start == moments.first?.readAt)

        // In the first minute the plot begins before the first moment, and
        // the time at its left edge says so.
        let early = ActivityChart.Scale(Array(moments.prefix(1)), size: CGSize(width: 308, height: 40))
        #expect(early.x(moments[0]) == 304 && early.start == moments[0].readAt.addingTimeInterval(-60))
    }

    @Test func voiceOverHearsTheNumbersOfAMoment() {
        let sessions = [Self.session(1), Self.session(2), ProcessListStateTests.session(3, state: "idle in transaction")]
        let moment = SessionHistory.Moment(id: 1, readAt: Date(), counts: .init(sessions), followsGap: false)
        let (two, none, one) = (2, 0, 1)
        let time = ProcessListText.time(moment.readAt)
        #expect(ProcessListText.spoken(moment) == L("\(time): \(two) running, \(none) waiting, \(one) idle in transaction"))
    }
}

/// The table itself, whose rows change under the person's eyes.
@MainActor
@Suite("Session outline refresh")
struct SessionOutlineRefreshTests {
    @MainActor
    private final class Shown {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
        let view = NSOutlineView()
        var coordinator: SessionOutlineView.Coordinator?
        var selected: ServerSessionKey?

        init() {
            for column in SessionColumn.ofList { view.addTableColumn(NSTableColumn(identifier: column.identifier)) }
            view.outlineTableColumn = view.tableColumns.first
            view.rowHeight = 24
            scroll.documentView = view
        }

        func show(_ content: SessionOutlineView.Content) {
            let next = SessionOutlineView(
                content: content, progress: [:], ended: nil, order: nil, selection: selected, onSelect: { _ in }, onSort: { _ in },
                menu: { _ in [] }
            )
            if coordinator == nil {
                let made = next.makeCoordinator()
                view.dataSource = made
                view.delegate = made
                coordinator = made
            }
            coordinator?.show(next, in: view)
            scroll.layoutSubtreeIfNeeded()
        }

        func item(_ row: Int) -> SessionOutlineItem? { view.item(atRow: row) as? SessionOutlineItem }
    }

    private static func entries(_ pids: some Sequence<Int64>, query: String = "SELECT 1") -> [SessionEntry] {
        pids.map { SessionEntry(ProcessListStateTests.session($0, query: query)) }
    }

    private static func arranged(
        _ entries: [SessionEntry], selected: ServerSessionKey? = nil, grouping: SessionGrouping? = nil, after earlier: SessionArrangement? = nil
    ) -> SessionArrangement {
        SessionArrangement(entries, keeping: selected, options: .init(grouping: grouping), after: earlier)
    }

    /// The list is scrolled, a row is selected, and other rows come before
    /// it: it is at the same height as before.
    @Test func theSelectedRowStaysWhereItIs() throws {
        let shown = Shown()
        let first = Self.arranged(Self.entries(1...200))
        shown.show(.list(first))
        shown.selected = ProcessListStateTests.session(100).key
        shown.show(.list(Self.arranged(Self.entries(1...200), selected: shown.selected)))
        #expect(shown.view.selectedRow == 99)
        shown.view.scroll(NSPoint(x: 0, y: shown.view.rect(ofRow: 95).minY))
        let clip = shown.scroll.contentView
        let before = shown.view.rect(ofRow: 99).minY - clip.bounds.minY

        // The same rows with other words.
        let changed = Self.arranged(Self.entries(1...200, query: "SELECT 2"), selected: shown.selected, after: first)
        let item = shown.item(99)
        shown.show(.list(changed))
        #expect(shown.item(99) === item && item?.entry?.statement == "SELECT 2")
        #expect(shown.view.selectedRow == 99)
        #expect(shown.view.rect(ofRow: 99).minY - clip.bounds.minY == before)

        // Not held at its place, as after a sort: it moves and the list with it.
        let more = Self.arranged(Self.entries(Array(300...320) + Array(1...200)), selected: shown.selected)
        shown.show(.list(more))
        #expect(shown.view.selectedRow == 120)
        #expect(shown.view.rect(ofRow: 120).minY - clip.bounds.minY == before)
    }

    @Test func aListThatIsReadKeepsItsPlaceWithoutASelection() {
        let shown = Shown()
        shown.show(.list(Self.arranged(Self.entries(1...200))))
        shown.view.scroll(NSPoint(x: 0, y: 1200))
        let place = shown.scroll.contentView.bounds.minY
        shown.show(.list(Self.arranged(Self.entries(5...220))))
        #expect(place > 0 && shown.scroll.contentView.bounds.minY == place)
    }

    /// Other users choose the name of their application and their statement.
    /// Pasted into a spreadsheet, each is one cell and none is a formula.
    @Test func aCopiedRowIsCellsOfText() throws {
        let shown = Shown()
        let session = ProcessListPictures.session(
            7, .active, user: "@etl", app: "\n=HYPERLINK(\"http://x.example\")\t+1\r\nend", query: "-- a\n\tSELECT 1")
        shown.show(.list(Self.arranged([SessionEntry(session)])))
        let text = try #require(shown.coordinator?.text(ofRows: [0]))
        #expect(!text.contains { $0.isNewline })
        let cells = text.components(separatedBy: "\t")
        #expect(cells.count == SessionColumn.ofList.count)
        #expect(cells[2] == "'@etl")
        #expect(cells[3] == "'=HYPERLINK(\"http://x.example\") +1 end")
        #expect(cells.last == "'-- a SELECT 1")
        #expect(shown.coordinator?.text(ofRows: []) == nil)
    }

    /// What the person closed stays closed, in the groups and in the tree.
    @Test func whatIsClosedStaysClosed() throws {
        let groups = Shown()
        groups.show(.list(Self.arranged(Self.entries(1...3), grouping: .user)))
        #expect(groups.view.numberOfRows == 4)
        groups.view.collapseItem(groups.view.item(atRow: 0))
        groups.show(.list(Self.arranged(Self.entries(1...5), grouping: .user)))
        #expect(groups.view.numberOfRows == 1)

        let tree = Shown()
        func jam(_ waiters: [Int64]) -> SessionOutlineView.Content {
            let waits = waiters.map { LockWait(waiter: ServerSessionID($0), blocker: .session(ServerSessionID($0 > 10 ? 2 : 1))) }
            return .blocking(BlockingTree(sessions: [], waits: LockWaits(waits)), [:])
        }
        tree.show(jam([2, 11, 12]))
        #expect(tree.view.numberOfRows == 4)
        tree.view.collapseItem(tree.view.item(atRow: 1))
        #expect(tree.view.numberOfRows == 2)
        // A row that is no session of the list stays selected as well.
        tree.view.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        tree.show(jam([2, 3, 11, 12, 13]))
        #expect(tree.view.numberOfRows == 3)
        let selected = try #require(tree.item(tree.view.selectedRow))
        #expect(selected.id == .blocking(.session(ServerSessionID(2)), under: .session(ServerSessionID(1))))
    }
}
