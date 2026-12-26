import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// How far an action on a session is, as the server's list shows it.
enum SessionActionProgress: Equatable {
    /// From the click until the server took the request.
    case sending
    case underWay(SessionAction)
    /// The session, or its statement, is still there after a short wait.
    case still(SessionAction)
    /// The server is taking back what the session changed, up to 1.
    case undoing(Double?)
    case cancelled
    case ended
    case unknown

    var isFinal: Bool { self == .cancelled || self == .ended || self == .unknown }
}

/// What the Processes view shows: the server's sessions, or why they could
/// not be read, and what became of an action on one.
@MainActor
@Observable
final class ProcessListModel {
    enum State: Equatable {
        case loading
        case loaded
        case failed(String)
    }

    /// Reads the list. A refresh hands over the one it follows, see
    /// `ServerActivityMonitor.listing(for:following:)`.
    typealias Load = @MainActor (_ earlier: ServerActivityListing?) async throws -> ServerActivityListing
    typealias Send = @MainActor (SessionAction, SessionSnapshot, ServerActivityListing) async throws -> SessionActionOutcome
    typealias Pause = @Sendable (Duration) async throws -> Void
    typealias OpenPlan = @MainActor (SessionSnapshot, ServerActivityListing) -> SessionPlan?

    /// A list with what is made of it, away from the main thread.
    struct Reading: Sendable {
        let listing: ServerActivityListing
        let entries: [SessionEntry]
        let entriesByID: [ServerSessionID: SessionEntry]
        let blocking: BlockingTree

        /// Taking the passwords out of thousands of statements takes longer
        /// than a frame.
        init(_ listing: ServerActivityListing) {
            self.listing = listing
            entries = listing.sessions.map { SessionEntry($0, access: listing.access) }
            entriesByID = Dictionary(entries.map { ($0.session.id, $0) }) { first, _ in first }
            blocking = listing.lockWaits.map {
                BlockingTree(sessions: listing.sessions, waits: $0, access: listing.access)
            } ?? BlockingTree()
        }
    }

    /// An earlier moment on show in place of the present.
    struct Past {
        let moment: SessionHistory.Moment
        /// Nil when only the counts of that moment are left.
        let reading: Reading?
    }

    private(set) var state: State = .loading
    /// What was read last.
    private var now: Reading?
    private(set) var past: Past?
    /// The list on show.
    var listing: ServerActivityListing? { past == nil ? now?.listing : past?.reading?.listing }
    /// Why the last action sent nothing or failed.
    private(set) var actionError: String?
    private(set) var progress: [ServerSessionKey: SessionActionProgress] = [:]

    var options = SessionArrangement.Options() {
        didSet { if options != oldValue { arrange() } }
    }
    var selection: ServerSessionKey? {
        didSet {
            guard selection != oldValue, let left = oldValue else { return }
            // The session that was kept in the list for being selected.
            if ended?.session.key == left { ended = nil }
            arrange()
        }
    }
    private(set) var arrangement = SessionArrangement()
    var blocking: BlockingTree { shown?.blocking ?? BlockingTree() }
    /// When the list was read that first showed nobody blocked any more.
    private(set) var clearedAt: Date?
    var entriesByID: [ServerSessionID: SessionEntry] { shown?.entriesByID ?? [:] }
    /// The selected session, as it was last listed, when the server lists it
    /// no more.
    private(set) var ended: SessionEntry?

    /// On show in place of the list.
    private(set) var plan: SessionPlan?

    private(set) var history = SessionHistory()
    private(set) var interval: RefreshInterval
    private(set) var isPaused = false
    /// The reads that failed one after the other.
    private(set) var failures = 0
    static let failureLimit = 3
    /// Nobody can see the window: nothing is read then.
    var isAway = false {
        didSet {
            guard isAway != oldValue else { return }
            if isAway { stopReading() } else if views > 0 { comeBack() }
        }
    }

    @ObservationIgnored private var refresher: Task<Void, Never>?
    @ObservationIgnored private var pastTask: Task<Void, Never>?
    /// When the last read began, and when the next one may at the earliest.
    @ObservationIgnored private var nextRefresh: ContinuousClock.Instant?
    /// How long the server is left alone after the last read. One that took
    /// long gets nine times as long, so that watching it keeps it busy for a
    /// tenth of the time, up to `longestRest`.
    @ObservationIgnored private var rest: Duration = .zero
    static let longestRest: Duration = .seconds(60)
    /// The seconds between two reads while they are more than the chosen
    /// interval.
    private(set) var slowedTo: Int?
    /// The time of a read tells how busy the server is, unless the Mac slept
    /// meanwhile.
    @ObservationIgnored private var isMeasured = true
    /// Something kept the list from being read since the last time.
    @ObservationIgnored private var isInterrupted = false
    @ObservationIgnored private let clock: () -> ContinuousClock.Instant
    @ObservationIgnored private let onIntervalChange: (RefreshInterval) -> Void

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The actions whose result the list has yet to show, and the looks
    /// at the list that run for them.
    @ObservationIgnored private var followed: [ServerSessionKey: Following] = [:]
    @ObservationIgnored private var followers: [ServerSessionKey: Task<Void, Never>] = [:]
    /// How many views show the model. None does while another tab is in
    /// front; two do for a moment when the tab moves to another pane, whose
    /// view can appear before the first one is gone.
    @ObservationIgnored private var views = 0
    @ObservationIgnored private let load: Load
    @ObservationIgnored private let send: Send
    @ObservationIgnored private let pause: Pause
    @ObservationIgnored let activity: ActivitySQL?
    /// The server lists the operations it runs, and no sessions.
    let listsOperations: Bool
    @ObservationIgnored private let driver: DriverID?
    @ObservationIgnored private let openPlan: OpenPlan?

    init(
        activity: ActivitySQL?, listsOperations: Bool = false, driver: DriverID? = nil, interval: RefreshInterval = .off,
        load: @escaping Load, send: @escaping Send, openPlan: OpenPlan? = nil,
        pause: @escaping Pause = { try await Task.sleep(for: $0) }, clock: @escaping () -> ContinuousClock.Instant = { .now },
        onIntervalChange: @escaping (RefreshInterval) -> Void = { _ in }
    ) {
        self.activity = activity
        self.listsOperations = listsOperations
        self.driver = driver
        self.openPlan = openPlan
        let floor = activity?.refreshFloor ?? .zero
        self.interval = interval == .off || interval.duration >= floor
            ? interval : RefreshInterval.allCases.first { $0 != .off && $0.duration >= floor } ?? .thirtySeconds
        self.clock = clock
        self.onIntervalChange = onIntervalChange
        self.load = load
        self.send = send
        self.pause = pause
    }

    private var shown: Reading? { past == nil ? now : past?.reading }

    var sessions: [SessionSnapshot] { listing?.sessions ?? [] }

    var selected: SessionEntry? {
        guard let selection else { return nil }
        return ended ?? shown?.entries.first { $0.session.key == selection }
    }

    /// True when the list on show could not be read again.
    var isStale: Bool {
        if case .failed = state { return past == nil && now != nil }
        return false
    }

    /// Selects a session for a link to it. The list keeps the selected one,
    /// whatever else it hides.
    func select(_ key: ServerSessionKey) {
        selection = key
        arrange()
    }

    func showAll() {
        var all = options
        all.scope = .all
        all.hidesOwn = false
        all.search = ""
        options = all
    }

    private func arrange(after earlier: SessionArrangement? = nil) {
        arrangement = SessionArrangement(
            shown?.entries ?? [], keeping: selection, ended: ended, options: options, after: earlier
        )
    }

    /// Reads the sessions again. A read that is still running is left to
    /// finish and no second one starts: the reads share one connection, so
    /// a second would only wait behind the first, and cancelling the first
    /// cancels a statement on the server. A failed read leaves the last list
    /// in sight, which then cannot be acted on. Without one its error takes
    /// the place of the list, so a server that refused the read does not
    /// look like one with nothing running.
    func reload() {
        reload(quietly: false)
    }

    /// A quiet read leaves what is on show in use while it runs: the reads
    /// of a refresh and the looks that follow an action come every few
    /// seconds, and the list and its buttons would go grey and back with
    /// each. The selected session keeps its place then.
    private func reload(quietly: Bool, following earlier: ServerActivityListing? = nil) {
        guard loadTask == nil else { return }
        if !quietly || now == nil { state = .loading }
        refresher?.cancel()
        refresher = nil
        isMeasured = true
        let began = clock()
        loadTask = Task {
            do {
                let listing = try await load(earlier)
                failures = 0
                setNextRefresh(after: began)
                let (reading, history) = await Self.digest(listing, adding: history, followsGap: endsGap(at: listing.readAt))
                // Read here and not before the waits, during which another
                // session can be selected.
                let before = selected
                let hadBlocked = (now?.blocking.blockedCount ?? 0) > 0
                now = reading
                self.history = history
                isInterrupted = false
                if reading.blocking.blockedCount > 0 { clearedAt = nil } else if hadBlocked { clearedAt = listing.readAt }
                if past == nil {
                    let isListed = reading.entries.contains { $0.session.key == selection }
                    ended = isListed ? nil : ended ?? before
                    arrange(after: quietly ? arrangement : nil)
                }
                state = .loaded
            } catch {
                failures += 1
                setNextRefresh(after: began)
                isInterrupted = true
                state = .failed(error.localizedDescription)
            }
            loadTask = nil
            scheduleRefresh()
        }
    }

    private nonisolated static func digest(
        _ listing: ServerActivityListing, adding history: SessionHistory, followsGap: Bool
    ) async -> (Reading, SessionHistory) {
        await Task.detached {
            var history = history
            history.add(listing, followsGap: followsGap)
            return (Reading(listing), history)
        }.value
    }

    // MARK: Refreshing

    /// The intervals to choose from. An engine whose list costs more has a
    /// longer shortest one.
    var intervals: [RefreshInterval] {
        let floor = activity?.refreshFloor ?? .zero
        return RefreshInterval.allCases.filter { $0 == .off || $0.duration >= floor }
    }

    /// True once refreshing gave up after reads that failed one after the
    /// other.
    var hasStopped: Bool { interval != .off && failures >= Self.failureLimit }

    func refresh(every interval: RefreshInterval) {
        self.interval = interval
        onIntervalChange(interval)
        isInterrupted = true
        nextRefresh = nil
        slowedTo = nil
        scheduleRefresh()
    }

    func pauseRefreshing(_ isPaused: Bool) {
        self.isPaused = isPaused
        isInterrupted = true
        scheduleRefresh()
    }

    /// Nothing refreshes a list nobody sees, nor one the person reads while
    /// a question about it is open. After an action the looks at the list
    /// that follow it are what refreshes it, see `pauses`.
    private var refreshes: Bool {
        guard interval != .off, !isPaused, !hasStopped else { return false }
        return views > 0 && !isAway && !isAsking && followed.isEmpty
    }

    /// From the click on an action until its confirmation is answered and
    /// the server took the request.
    private var isAsking: Bool { progress.values.contains(.sending) }

    /// The next read begins one interval after this one did, or after `rest`.
    /// The first read says little about the server, as it opens the
    /// connection. After a failure the rests grow, so that a network that
    /// takes half a minute to come back does not use up the attempts.
    private func setNextRefresh(after began: ContinuousClock.Instant) {
        let ended = clock()
        rest = isMeasured && now != nil ? min((ended - began) * 9, Self.longestRest) : .zero
        if failures > 0 { rest = max(rest, .seconds(10 * failures * failures)) }
        let next = max(began + interval.duration, ended + rest)
        nextRefresh = next
        let seconds = Int((next - began).seconds.rounded(.up))
        slowedTo = interval != .off && rest > .zero && seconds > interval.rawValue ? seconds : nil
    }

    /// Waits for the next read. There is one wait at a time and none while a
    /// read runs, whose end starts it: reads never pile up.
    private func scheduleRefresh() {
        refresher?.cancel()
        refresher = nil
        guard refreshes, loadTask == nil else { return }
        let wait = nextRefresh.map { max($0 - clock(), .zero) } ?? .zero
        refresher = Task { [weak self, pause] in
            do { try await pause(wait) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.refresher = nil
            guard self.refreshes else { return }
            self.reload(quietly: true, following: self.now?.listing)
        }
    }

    /// Whether the list is going to be read again by itself.
    var isRefreshWaiting: Bool { refresher != nil }

    /// Whether nothing was read for longer than a refresh takes to come
    /// round. A short pause leaves no gap.
    private func endsGap(at time: Date) -> Bool {
        guard isInterrupted || interval == .off || isPaused, let last = history.moments.last else { return false }
        return time.timeIntervalSince(last.readAt) > Double(max(interval.rawValue, 5) * 2)
    }

    // MARK: The past

    /// Shows the list of an earlier moment. The present goes on being read.
    func show(_ moment: SessionHistory.Moment) {
        pastTask?.cancel()
        pastTask = Task {
            let history = history
            let reading = await Task.detached { history.listing(of: moment).map(Reading.init) }.value
            guard !Task.isCancelled else { return }
            past = Past(moment: moment, reading: reading)
            ended = nil
            arrange()
        }
    }

    func showNow() {
        pastTask?.cancel()
        guard past != nil else { return }
        let last = selected
        past = nil
        let isListed = now?.entries.contains { $0.session.key == selection } ?? false
        if !isListed {
            ended = last
            if last == nil { selection = nil }
        }
        arrange()
    }

    /// Waits until the moment asked for last is on show, for a caller that
    /// needs it.
    func waitForPast() async {
        await pastTask?.value
    }

    /// Reload and Try Again. The outcome of an earlier action describes the
    /// list as it was, so it goes when the user asks for the list again.
    /// The reload after a refused action is not this one: its message says
    /// why the list was read again.
    func reloadOnRequest() {
        actionError = nil
        failures = 0
        progress = progress.filter { followed[$0.key] != nil }
        reload()
    }

    /// Waits for the read in flight, for a caller that needs its result.
    func waitForLoad() async {
        await loadTask?.value
    }

    /// Only the tab in front is on screen. One that is hidden reads
    /// nothing, and remembers what it followed.
    func disappear() {
        views = max(views - 1, 0)
        if views == 0 { close() }
    }

    /// Stops the reads, for a tab that is hidden or closed.
    func close() {
        views = 0
        stopReading()
    }

    private func stopReading() {
        isInterrupted = true
        isMeasured = false
        refresher?.cancel()
        refresher = nil
        for looks in followers.values { looks.cancel() }
        followers = [:]
    }

    /// In front, the list is read again and the looks go on.
    func appear() {
        views += 1
        if !isAway { goOnReading() }
    }

    /// A list that was paused, or whose reads failed too often, stays as it
    /// was left.
    private func goOnReading() {
        if now == nil || !isPaused && !hasStopped { reload() }
        goOnFollowing()
    }

    /// The window is in sight again, which it can be many times a minute. The
    /// list is read at once when a read is due by now, as it is after the Mac
    /// slept, and not before. A read that was under way then has its answer
    /// from before, and the next follows it.
    private func comeBack() {
        if !hasStopped { failures = 0 }
        if now == nil { reload() } else { scheduleRefresh() }
        goOnFollowing()
    }

    private func goOnFollowing() {
        for key in followed.keys where followers[key] == nil {
            followers[key] = Task { await self.look(at: key) }
        }
    }

    /// Waits for the looks that run now, for a caller that needs their
    /// result.
    func waitUntilFollowed() async {
        for looks in Array(followers.values) { await looks.value }
    }

    /// What Escape and a click on Close do. Escape leaves the past first,
    /// then empties a search, as it does in a search field, and the tab stays
    /// then.
    func closes(onEscape: Bool) -> Bool {
        if onEscape, plan != nil {
            closePlan()
            return false
        }
        if onEscape, past != nil {
            showNow()
            return false
        }
        guard onEscape, options.scope != .blocking, !options.search.isEmpty else { return true }
        options.search = ""
        return false
    }

    // MARK: Plans

    var showsPlans: Bool { openPlan != nil && activity?.plan != nil }

    /// Whether the plan of what `session` runs can be asked for.
    func canShowPlan(of session: SessionSnapshot) -> Bool {
        guard openPlan != nil, let source = activity?.plan, let driver else { return false }
        guard past == nil, state == .loaded, ended?.session.key != session.key else { return false }
        return ServerActivityMonitor.mayHavePlan(session, from: source, driver: driver)
    }

    func showPlan(of session: SessionSnapshot) {
        guard canShowPlan(of: session), let openPlan, let listing = now?.listing else { return }
        plan?.stop()
        plan = openPlan(session, listing)
    }

    func closePlan() {
        plan?.stop()
        plan = nil
    }

    // MARK: Actions

    var actions: [SessionAction] {
        if listsOperations { return [.cancelStatement] }
        return activity?.cancel == nil ? [.endSession] : [.cancelStatement, .endSession]
    }

    /// Only an engine with sessions says who blocks whom.
    var scopes: [SessionScope] { listsOperations ? [.attention, .all] : SessionScope.allCases }

    /// The same request is never sent to a session twice, however long the
    /// first one takes, and none to a session the server lists no more or
    /// to one of an earlier moment.
    func canSend(_ action: SessionAction, to session: SessionSnapshot) -> Bool {
        guard past == nil, state == .loaded, !progress.values.contains(.sending), ProcessListText.canAct(on: session),
              session.missingPrivilege == nil, ended?.session.key != session.key else { return false }
        guard actions.contains(action), action == .endSession || session.runsStatement else { return false }
        return switch progress[session.key] {
        case nil, .cancelled?: true
        case .underWay(let sent)?, .still(let sent)?: sent != action
        case .sending?, .undoing?, .ended?, .unknown?: false
        }
    }

    /// The statement an administrator runs to give the login what it lacks
    /// to act on `session`.
    func grantStatement(for privilege: String?) -> String? {
        guard let privilege, let login = listing?.access.login else { return nil }
        return activity?.grant(privilege, login)
    }

    /// Asks the server once and then follows the session in the list until
    /// it shows the result.
    func send(_ action: SessionAction, to session: SessionSnapshot) async {
        guard canSend(action, to: session), let listing = now?.listing else { return }
        // The list can have been read again between the look and the click.
        guard let listed = listing.sessions.first(where: { $0.key == session.key }), session.describesSameActivity(as: listed) else {
            actionError = Self.message(for: .sessionChanged, ofOperations: listsOperations)
            return
        }
        let earlier = progress[session.key]
        progress[session.key] = .sending
        // Ends the wait for the next read.
        scheduleRefresh()
        isInterrupted = true
        actionError = nil
        do {
            if try await send(action, session, listing) == .sent {
                progress[session.key] = .underWay(action)
                followed[session.key] = Following(action: action, session: session)
                await follow(session.key)
            } else {
                progress[session.key] = earlier
            }
        } catch let error as SessionActionError {
            progress[session.key] = error == .outcomeUnknown ? .unknown : earlier
            actionError = Self.message(for: error, ofOperations: listsOperations)
            if error == .sessionChanged { reload() }
        } catch {
            progress[session.key] = earlier
            actionError = error.localizedDescription
        }
        scheduleRefresh()
    }

    /// The waits between two looks at the list: a few seconds closely, then
    /// every five for ten minutes, since a large transaction takes long to
    /// undo. No look follows the one before or the action at once: MySQL
    /// answers reads that follow each other closely with the same list, in
    /// which a session that was just ended is missing, see
    /// `MySQLDialect.processListSQL()`.
    private static let closePauses: [Duration] = [.milliseconds(500), .seconds(1), .seconds(1), .seconds(2)]
    private static let laterPause: Duration = .seconds(5)
    private static let longestWatch: Duration = .seconds(600)
    private static let shortWait: Duration = .seconds(4)

    /// An action the list has yet to show the result of.
    private struct Following {
        let action: SessionAction
        let session: SessionSnapshot
        /// The looks taken for it, and the time waited before them.
        var looks = 0
        var waited: Duration = .zero
    }

    /// Starts the looks at session `key`, in place of those that ran for an
    /// earlier action on it, and waits for them. A hidden tab starts none
    /// before it is back in front.
    private func follow(_ key: ServerSessionKey) async {
        followers[key]?.cancel()
        followers[key] = nil
        guard views > 0 else { return }
        let looks = Task { await self.look(at: key) }
        followers[key] = looks
        await looks.value
    }

    /// Looks at the list until it shows what became of the action on
    /// session `key`. Cancelled, it stops and leaves everything as it is:
    /// the tab was hidden, or another action on the session took over.
    private func look(at key: ServerSessionKey) async {
        while let following = followed[key], following.waited < Self.longestWatch {
            let isClose = following.looks < Self.closePauses.count
            let wait = isClose
                ? Self.closePauses[following.looks] : max(Self.laterPause, rest, activity?.refreshFloor ?? .zero)
            do { try await pause(wait) } catch { return }
            if Task.isCancelled { return }
            // A question about another session is open.
            if isAsking { continue }
            let waited = following.waited + wait
            followed[key]?.looks += 1
            followed[key]?.waited = waited
            reload(quietly: true)
            await waitForLoad()
            if Task.isCancelled { return }
            guard state == .loaded else {
                progress[key] = .unknown
                break
            }
            progress[key] = Self.progress(
                of: following.action, on: following.session, now: now?.listing.sessions.first { $0.key == key },
                isLate: waited > Self.shortWait
            )
            if progress[key]?.isFinal == true { break }
        }
        followed[key] = nil
        followers[key] = nil
        scheduleRefresh()
    }

    /// Only the server's list says that a session ended or stopped its
    /// statement; that it took the request does not.
    static func progress(
        of action: SessionAction, on session: SessionSnapshot, now: SessionSnapshot?, isLate: Bool
    ) -> SessionActionProgress {
        let isOperation = session.operation != nil
        guard let now else { return isOperation ? .cancelled : .ended }
        if now.state == .undoing { return .undoing(now.progress?.fraction) }
        // An operation told to stop is there until it reaches a point where
        // it can.
        if isOperation, now.state == .ending { return isLate ? .still(action) : .underWay(action) }
        if action == .cancelStatement, !now.runsStatement || !session.describesSameActivity(as: now) { return .cancelled }
        return isLate ? .still(action) : .underWay(action)
    }

    static func message(for error: SessionActionError, ofOperations: Bool = false) -> String {
        switch error {
        case .ownSession:
            L("This session belongs to BerryDB and cannot be ended here.")
        case .serverProcess:
            L("This is a process of the server itself and cannot be ended here.")
        case .indexBuild:
            L("An index build cannot be stopped here. Dropping the index ends its build.")
        case .sessionChanged where ofOperations:
            L("The operation is no longer running, so nothing was sent. The list was reloaded.")
        case .unsupported:
            L("Cannot terminate this session")
        case .sessionChanged:
            L("The session ended or changed since the list was loaded, so nothing was sent. The list was reloaded.")
        case .outcomeUnknown:
            L("The connection dropped before the server answered, so it is not known whether this was carried out. Reload the list to see.")
        }
    }
}
