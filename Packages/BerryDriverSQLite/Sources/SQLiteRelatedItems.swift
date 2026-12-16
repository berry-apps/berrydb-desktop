import Foundation
import Security
import Synchronization

/// Gives a sandboxed app access to the files SQLite keeps next to a
/// database: `<database>-wal` and `<database>-shm` in WAL mode, and
/// `<database>-journal` in rollback mode (https://www.sqlite.org/tempfiles.html).
/// The open panel or a security-scoped bookmark grants access to the database
/// file alone, so without this SQLite fails to create or open those files and
/// every write, and every read of a WAL database, fails.
///
/// The App Sandbox extends access to a file related to one the app may open
/// when the app's Info.plist declares the related type with
/// `NSIsRelatedItemType` (scripts/make_app.sh writes those entries), a file
/// presenter names the related file as its `presentedItemURL` and the opened
/// file as its `primaryPresentedItemURL`, and a file coordinator made with
/// that presenter accesses the related file
/// (https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox,
/// "Use related file access to work with groups of files"). Registering the
/// presenter alone was not enough on macOS 27.2: in a sandboxed test app,
/// SQLite failed to create `-journal`, `-wal` and `-shm` until a coordinated
/// read had gone through each presenter, after which both journal modes
/// wrote, with the database opened through a security-scoped bookmark. So
/// each presenter is registered and then claimed with that read, before
/// SQLite opens the database.
final class SQLiteRelatedItems: Sendable {
    /// The suffixes SQLite appends to the database's own name.
    static let suffixes = ["-wal", "-shm", "-journal"]

    /// The system calls, replaceable so the registration order can be tested
    /// without a sandbox, and the queues they run on.
    ///
    /// Registering a presenter that has a `primaryPresentedItemURL` makes
    /// Foundation request a related-item sandbox extension with a
    /// synchronous XPC call on its serial file coordination queue, in a
    /// sandboxed process or not. On macOS 27.2 that call sometimes never
    /// returned while several presenters were registered, claimed and
    /// removed at once, and every later file coordination call in the
    /// process then blocked behind it (sampled in sandboxed and unsandboxed
    /// processes). With eight threads each opening, writing and closing
    /// their own database 100 times, every unsandboxed run hung; one
    /// registration at a time cut that to 1 of 48 runs unsandboxed and 3 of
    /// 90 sandboxed, so serializing alone does not rule it out.
    ///
    /// So no caller calls file coordination itself: registration runs on
    /// `queue`, removal on `removals`, and the caller waits only until
    /// `deadline`. Past it, coordination counts as stalled: SQLite opens
    /// without the claim, which in the sandbox fails with an ordinary error
    /// rather than freezing the app, later registrations are skipped, and
    /// removals are queued behind the stalled registration without waiting.
    /// In 50 sandboxed runs of the workload above, 1 reached the deadline;
    /// with removal on `queue` as well, 14 did. No stalled call returned
    /// within any run, so a stalled process keeps no side-file access for
    /// databases it opens later until it is relaunched. Work that does return
    /// still clears the stall.
    final class Registrar: Sendable {
        let add: @Sendable (NSFilePresenter) -> Void
        let claim: @Sendable (NSFilePresenter) -> Void
        let remove: @Sendable (NSFilePresenter) -> Void
        let deadline: DispatchTimeInterval
        private let queue = DispatchQueue(label: "dev.berrydb.sqlite.related-items")
        private let stalled = Atomic(false)
        private let removals = DispatchQueue(label: "dev.berrydb.sqlite.related-items.removals")

        init(
            add: @escaping @Sendable (NSFilePresenter) -> Void,
            claim: @escaping @Sendable (NSFilePresenter) -> Void,
            remove: @escaping @Sendable (NSFilePresenter) -> Void,
            deadline: DispatchTimeInterval = .seconds(10)
        ) {
            self.add = add
            self.claim = claim
            self.remove = remove
            self.deadline = deadline
        }

        static let system = Registrar(
            add: { NSFileCoordinator.addFilePresenter($0) },
            claim: { presenter in
                guard let url = presenter.presentedItemURL else { return }
                var error: NSError?
                NSFileCoordinator(filePresenter: presenter)
                    .coordinate(readingItemAt: url, options: [], error: &error) { _ in }
            },
            remove: { NSFileCoordinator.removeFilePresenter($0) })

        /// The system registrar in a sandboxed process, nil otherwise. A
        /// process outside the sandbox reaches the side files without any
        /// extension, so skipping registration there costs nothing and keeps
        /// tools and test runs clear of the stall described above.
        static let sandboxed: Registrar? = isSandboxed ? system : nil

        private static var isSandboxed: Bool {
            guard let task = SecTaskCreateFromSelf(nil) else { return false }
            let value = SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil)
            return (value as? Bool) == true
        }

        /// Registers and claims each presenter in turn, unless coordination
        /// is stalled.
        func register(_ presenters: [Presenter]) {
            guard !stalled.load(ordering: .acquiring) else { return }
            run(on: queue) {
                for presenter in presenters {
                    self.add(presenter)
                    self.claim(presenter)
                }
            }
        }

        /// Removes the presenters, without waiting while coordination is
        /// stalled. A stalled removal is queued behind the stalled
        /// registration, so if that ever returns, no presenter it adds is
        /// left registered after its connection closed.
        func unregister(_ presenters: [Presenter]) {
            if stalled.load(ordering: .acquiring) {
                queue.async { presenters.forEach(self.remove) }
            } else {
                run(on: removals) { presenters.forEach(self.remove) }
            }
        }

        /// Runs `work` on `target` and waits for it until the deadline.
        /// `settled` is set by whichever side gets there first, so work that
        /// finishes just after the deadline still clears the stall it caused.
        private func run(on target: DispatchQueue, _ work: @escaping @Sendable () -> Void) {
            let settled = Settled()
            let finished = DispatchSemaphore(value: 0)
            target.async {
                work()
                settled.done.withLock { $0 = true }
                self.stalled.store(false, ordering: .releasing)
                finished.signal()
            }
            guard finished.wait(timeout: .now() + deadline) == .timedOut else { return }
            settled.done.withLock { done in
                if !done { stalled.store(true, ordering: .releasing) }
            }
        }

        private final class Settled: Sendable {
            let done = Mutex(false)
        }
    }

    final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        let primaryPresentedItemURL: URL?
        let presentedItemURL: URL?
        /// No presenter callback is implemented, so nothing runs on it.
        let presentedItemOperationQueue = OperationQueue()

        init(database: URL, suffix: String) {
            primaryPresentedItemURL = database
            presentedItemURL = URL(fileURLWithPath: database.path + suffix)
        }
    }

    let presenters: [Presenter]
    private let registrar: Registrar
    private let removed = Mutex(false)

    /// Nil for a database with no file of its own (an empty path or
    /// `:memory:`), which has no side files either.
    init?(databasePath: String, registrar: Registrar) {
        guard !databasePath.isEmpty, databasePath != ":memory:" else { return nil }
        let database = URL(fileURLWithPath: databasePath)
        presenters = Self.suffixes.map { Presenter(database: database, suffix: $0) }
        self.registrar = registrar
        registrar.register(presenters)
    }

    /// Unregisters the presenters. Safe to call more than once.
    func remove() {
        let first = removed.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return }
        registrar.unregister(presenters)
    }
}
