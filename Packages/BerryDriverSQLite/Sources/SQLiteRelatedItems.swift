import Foundation
import os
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
/// each presenter is registered and then claimed with that read before
/// SQLite opens the database, unless file coordination has stalled (see
/// `Registrar`), in which case the database opens without them.
final class SQLiteRelatedItems: Sendable {
    /// The suffixes SQLite appends to the database's own name.
    static let suffixes = ["-wal", "-shm", "-journal"]

    /// The system calls, replaceable so the registration order can be tested
    /// without a sandbox, and the queues they run on.
    ///
    /// This works around a macOS hang, not its cause, which is unknown.
    /// Registering a presenter that has a `primaryPresentedItemURL` makes
    /// Foundation request a related-item sandbox extension with a
    /// synchronous XPC call on its serial file coordination queue, in a
    /// sandboxed process or not. On macOS 27.2 that call sometimes never
    /// returns, and every later file coordination call in the process then
    /// blocks behind it; samples of hung sandboxed and unsandboxed processes
    /// all stopped in `sandboxExtensionForRelatedPath:primaryPath:error:`.
    /// With eight threads each opening, writing and closing their own
    /// database 100 times, every unsandboxed run hung when each thread
    /// called file coordination itself. Running every registration and
    /// removal one at a time still stalled 14 of 50 sandboxed runs, and
    /// registrations one at a time with removals on a queue of their own
    /// stalled 1 of 48 unsandboxed runs and 3 of 90 and 1 of 50 sandboxed
    /// runs. The same presenter churn without SQLite hung in 4 of 5 runs
    /// with two threads calling file coordination at once and in none of 30
    /// with the calls serialized, so something the full workload adds, such
    /// as SQLite I/O on other threads, plays a part. Serializing the calls
    /// does not prevent the hang.
    ///
    /// So the caller never calls file coordination itself and waits for it
    /// only until `deadline`. Past it, that queue counts as stalled and a
    /// fault is logged: SQLite opens without the claim, so a sandboxed write
    /// that needs a side file fails with SQLite's own error, as it did
    /// before the claim was added, instead of the app freezing; later
    /// registrations are skipped instead of joining the hang. No stalled
    /// call returned within any measured run, so a stalled process keeps no
    /// side-file access for databases it opens later until it is relaunched.
    /// Work that does return clears its queue's stall.
    ///
    /// Remove the queues, the deadline and the stall handling once a macOS
    /// release no longer hangs in `sandboxExtensionForRelatedPath` under the
    /// opt-in stress test in SQLiteRelatedItemsTests.
    final class Registrar: Sendable {
        let add: @Sendable (NSFilePresenter) -> Void
        let claim: @Sendable (NSFilePresenter) -> Void
        let remove: @Sendable (NSFilePresenter) -> Void
        let deadline: DispatchTimeInterval
        private let registrations = Lane("registration")
        private let removals = Lane("removal")
        private static let log = Logger(subsystem: "dev.berrydb", category: "sqlite-related-items")

        /// What `register` did, which decides how its presenters are removed.
        enum Outcome: Sendable {
            /// Added and claimed before the caller stopped waiting.
            case completed
            /// The caller stopped waiting; the work may still be queued.
            case timedOut
            /// Never queued, because registration had stalled.
            case skipped
        }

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

        /// Registers and claims each presenter in turn, unless registration
        /// is stalled.
        func register(_ presenters: [Presenter]) -> Outcome {
            guard !registrations.isStalled else { return .skipped }
            let finished = run(on: registrations) {
                for presenter in presenters {
                    self.add(presenter)
                    self.claim(presenter)
                }
            }
            return finished ? .completed : .timedOut
        }

        /// Removes presenters that `register` handled with `outcome`.
        ///
        /// A timed-out registration may not have added its presenters yet,
        /// and removing a presenter that was never added does nothing, so
        /// the add that follows would leave it registered for the rest of
        /// the process. Its removal therefore goes behind it on the
        /// registration queue. A completed registration's removal waits on
        /// its own queue unless either queue has stalled.
        func unregister(_ presenters: [Presenter], after outcome: Outcome) {
            let work: @Sendable () -> Void = { presenters.forEach(self.remove) }
            switch outcome {
            case .skipped:
                return
            case .timedOut:
                registrations.queue.async(execute: work)
            case .completed:
                if registrations.isStalled || removals.isStalled {
                    removals.queue.async(execute: work)
                } else {
                    _ = run(on: removals, work)
                }
            }
        }

        /// Runs `work` on `lane` and waits for it until the deadline,
        /// returning whether it finished in time. Only work on `lane` sets
        /// or clears its stall: a removal that returns says nothing about a
        /// registration still stuck. `settled` is set by whichever side gets
        /// there first, so work that finishes just after the deadline still
        /// clears the stall it caused.
        private func run(on lane: Lane, _ work: @escaping @Sendable () -> Void) -> Bool {
            let settled = Settled()
            let finished = DispatchSemaphore(value: 0)
            lane.queue.async {
                work()
                settled.done.withLock { $0 = true }
                if lane.stalled.exchange(false, ordering: .acquiringAndReleasing) {
                    Self.log.notice("File coordination for \(lane.name, privacy: .public) returned after a stall")
                }
                finished.signal()
            }
            guard finished.wait(timeout: .now() + deadline) == .timedOut else { return true }
            return settled.done.withLock { done in
                if !done, !lane.stalled.exchange(true, ordering: .acquiringAndReleasing) {
                    Self.log.fault("File coordination for \(lane.name, privacy: .public) did not return in time; databases open without side-file presenters until it does")
                }
                return done
            }
        }

        private final class Lane: Sendable {
            let name: String
            let queue: DispatchQueue
            let stalled = Atomic(false)

            init(_ name: String) {
                self.name = name
                queue = DispatchQueue(label: "dev.berrydb.sqlite.related-items.\(name)")
            }

            var isStalled: Bool { stalled.load(ordering: .acquiring) }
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
    private let outcome: Registrar.Outcome
    private let removed = Mutex(false)

    /// Nil for a database with no file of its own (an empty path or
    /// `:memory:`), which has no side files either.
    init?(databasePath: String, registrar: Registrar) {
        guard !databasePath.isEmpty, databasePath != ":memory:" else { return nil }
        let database = URL(fileURLWithPath: databasePath)
        presenters = Self.suffixes.map { Presenter(database: database, suffix: $0) }
        self.registrar = registrar
        outcome = registrar.register(presenters)
    }

    /// Unregisters the presenters. Safe to call more than once.
    func remove() {
        let first = removed.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return }
        registrar.unregister(presenters, after: outcome)
    }
}
