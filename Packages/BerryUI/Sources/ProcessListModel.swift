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

    typealias Load = @MainActor () async throws -> ServerActivityListing
    typealias Send = @MainActor (SessionAction, SessionSnapshot, ServerActivityListing) async throws -> SessionActionOutcome
    typealias Pause = @Sendable (Duration) async throws -> Void

    private(set) var state: State = .loading
    private(set) var listing: ServerActivityListing?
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
    private(set) var blocking = BlockingTree()
    /// When the list was read that first showed nobody blocked any more.
    private(set) var clearedAt: Date?
    private(set) var entriesByID: [ServerSessionID: SessionEntry] = [:]
    /// The selected session, as it was last listed, when the server lists it
    /// no more.
    private(set) var ended: SessionEntry?

    @ObservationIgnored private var entries: [SessionEntry] = []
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

    init(
        activity: ActivitySQL?, load: @escaping Load, send: @escaping Send,
        pause: @escaping Pause = { try await Task.sleep(for: $0) }
    ) {
        self.activity = activity
        self.load = load
        self.send = send
        self.pause = pause
    }

    var sessions: [SessionSnapshot] { listing?.sessions ?? [] }

    var selected: SessionEntry? {
        guard let selection else { return nil }
        return ended ?? entries.first { $0.session.key == selection }
    }

    /// True when the list on show could not be read again.
    var isStale: Bool {
        if case .failed = state { return listing != nil }
        return false
    }

    func showAll() {
        var all = options
        all.scope = .all
        all.hidesOwn = false
        all.search = ""
        options = all
    }

    private func arrange() {
        arrangement = SessionArrangement(entries, keeping: selection, ended: ended, options: options)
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

    /// A quiet read leaves a list that is on show in use while it runs: the
    /// looks that follow an action come every few seconds, and the list and
    /// its buttons would go grey and back with each.
    private func reload(quietly: Bool) {
        guard loadTask == nil else { return }
        if !quietly || state != .loaded { state = .loading }
        loadTask = Task {
            do {
                let listing = try await load()
                let (listed, tree) = await Self.entries(of: listing)
                // Read here and not before the waits, during which another
                // session can be selected.
                let before = selected
                let hadBlocked = blocking.blockedCount > 0
                entries = listed
                blocking = tree
                entriesByID = Dictionary(listed.map { ($0.session.id, $0) }) { first, _ in first }
                if tree.blockedCount > 0 { clearedAt = nil } else if hadBlocked { clearedAt = listing.readAt }
                self.listing = listing
                let isListed = entries.contains { $0.session.key == selection }
                ended = isListed ? nil : ended ?? before
                arrange()
                state = .loaded
            } catch {
                state = .failed(error.localizedDescription)
            }
            loadTask = nil
        }
    }

    /// Away from the main thread: taking the passwords out of thousands of
    /// statements takes longer than a frame.
    private nonisolated static func entries(of listing: ServerActivityListing) async -> ([SessionEntry], BlockingTree) {
        await Task.detached {
            (
                listing.sessions.map { SessionEntry($0, access: listing.access) },
                listing.lockWaits.map { BlockingTree(sessions: listing.sessions, waits: $0, access: listing.access) } ?? BlockingTree()
            )
        }.value
    }

    /// Reload and Try Again. The outcome of an earlier action describes the
    /// list as it was, so it goes when the user asks for the list again.
    /// The reload after a refused action is not this one: its message says
    /// why the list was read again.
    func reloadOnRequest() {
        actionError = nil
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

    /// Stops the looks at the list, for a tab that is hidden or closed.
    func close() {
        views = 0
        for looks in followers.values { looks.cancel() }
        followers = [:]
    }

    /// In front, the list is read again and the looks go on.
    func appear() {
        views += 1
        reload()
        for key in followed.keys where followers[key] == nil {
            followers[key] = Task { await self.look(at: key) }
        }
    }

    /// Waits for the looks that run now, for a caller that needs their
    /// result.
    func waitUntilFollowed() async {
        for looks in Array(followers.values) { await looks.value }
    }

    /// What Escape and a click on Close do. Escape empties a search first,
    /// as it does in a search field, and the tab stays then.
    func closes(onEscape: Bool) -> Bool {
        guard onEscape, options.scope != .blocking, !options.search.isEmpty else { return true }
        options.search = ""
        return false
    }

    // MARK: Actions

    /// The same request is never sent to a session twice, however long the
    /// first one takes, and none to a session the server lists no more.
    func canSend(_ action: SessionAction, to session: SessionSnapshot) -> Bool {
        guard state == .loaded, !progress.values.contains(.sending), ProcessListText.canAct(on: session),
              session.missingPrivilege == nil, ended?.session.key != session.key else { return false }
        if action == .cancelStatement, activity?.cancel == nil || !session.runsStatement { return false }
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
        guard canSend(action, to: session), let listing else { return }
        let earlier = progress[session.key]
        progress[session.key] = .sending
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
            actionError = Self.message(for: error)
            if error == .sessionChanged { reload() }
        } catch {
            progress[session.key] = earlier
            actionError = error.localizedDescription
        }
    }

    /// The waits between two looks at the list: a few seconds closely, then
    /// up to ten minutes, since a large transaction takes long to undo. No
    /// look follows the one before or the action at once: MySQL answers
    /// reads that follow each other closely with the same list, in which a
    /// session that was just ended is missing, see
    /// `MySQLDialect.processListSQL()`.
    private static let pauses: [Duration] = [.milliseconds(500), .seconds(1), .seconds(1), .seconds(2)]
        + Array(repeating: .seconds(5), count: 120)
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
        while let following = followed[key], following.looks < Self.pauses.count {
            let wait = Self.pauses[following.looks]
            do { try await pause(wait) } catch { return }
            if Task.isCancelled { return }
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
                of: following.action, on: following.session, now: sessions.first { $0.key == key },
                isLate: waited > Self.shortWait
            )
            if progress[key]?.isFinal == true { break }
        }
        followed[key] = nil
        followers[key] = nil
    }

    /// Only the server's list says that a session ended or stopped its
    /// statement; that it took the request does not.
    static func progress(
        of action: SessionAction, on session: SessionSnapshot, now: SessionSnapshot?, isLate: Bool
    ) -> SessionActionProgress {
        guard let now else { return .ended }
        if now.state == .undoing { return .undoing(now.progress?.fraction) }
        if action == .cancelStatement, !now.runsStatement || !session.describesSameActivity(as: now) { return .cancelled }
        return isLate ? .still(action) : .underWay(action)
    }

    static func message(for error: SessionActionError) -> String {
        switch error {
        case .ownSession:
            L("This session belongs to BerryDB and cannot be ended here.")
        case .serverProcess:
            L("This is a process of the server itself and cannot be ended here.")
        case .unsupported:
            L("Cannot terminate this session")
        case .sessionChanged:
            L("The session ended or changed since the list was loaded, so nothing was sent. The list was reloaded.")
        case .outcomeUnknown:
            L("The connection dropped before the server answered, so it is not known whether this was carried out. Reload the list to see.")
        }
    }
}
