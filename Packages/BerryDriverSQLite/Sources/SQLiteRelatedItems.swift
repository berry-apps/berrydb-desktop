import Foundation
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
    /// without a sandbox.
    struct Registrar: Sendable {
        var add: @Sendable (NSFilePresenter) -> Void
        var claim: @Sendable (NSFilePresenter) -> Void
        var remove: @Sendable (NSFilePresenter) -> Void

        static let system = Registrar(
            add: { NSFileCoordinator.addFilePresenter($0) },
            claim: { presenter in
                guard let url = presenter.presentedItemURL else { return }
                var error: NSError?
                NSFileCoordinator(filePresenter: presenter)
                    .coordinate(readingItemAt: url, options: [], error: &error) { _ in }
            },
            remove: { NSFileCoordinator.removeFilePresenter($0) })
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
    init?(databasePath: String, registrar: Registrar = .system) {
        guard !databasePath.isEmpty, databasePath != ":memory:" else { return nil }
        let database = URL(fileURLWithPath: databasePath)
        presenters = Self.suffixes.map { Presenter(database: database, suffix: $0) }
        self.registrar = registrar
        for presenter in presenters {
            registrar.add(presenter)
            registrar.claim(presenter)
        }
    }

    /// Unregisters the presenters. Safe to call more than once.
    func remove() {
        let first = removed.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return }
        presenters.forEach(registrar.remove)
    }
}
