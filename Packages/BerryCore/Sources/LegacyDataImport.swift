import BerryAppGroup
import Foundation
import os

/// Offers, and carries out, the import of a data folder that an earlier,
/// unsandboxed version left in the home folder.
///
/// macOS moves `Application Support/BerryDB` into the container on the
/// sandboxed app's first launch only when the container does not exist yet
/// (deploy/container-migration.plist). A container the App Store agent
/// created at install time, before that launch, was observed on macOS 27.2
/// to leave the folder where it was. `DataDirectoryMigration` then finds
/// nothing, and the app starts with an empty store. The sandbox reaches the
/// folder only once the user chooses it in an open panel.
///
/// The state lives in the group container as small files, beside the data
/// they concern, so it survives exactly as long as that data does.
public enum LegacyDataImport {
    /// Written when the migration found nothing in a sandboxed launch.
    static let offerMarkerName = ".legacy-import-offered"
    /// Written when the offer is first shown. The automatic offer appears
    /// once per install: a new install, which has no earlier version to
    /// import from, must not be asked on every launch.
    static let offerShownMarkerName = ".legacy-import-offer-shown"
    /// An app-scope security-scoped bookmark of the chosen folder, waiting
    /// for the next launch to import it before the store opens.
    static let requestFileName = ".legacy-import-request"
    /// How many launches have failed to import the requested folder.
    static let failureCountFileName = ".legacy-import-failures"

    /// Launches that try one request before it is dropped. A failure that
    /// repeats three times, such as a disk too full for the copies, is not
    /// going to clear without the user, and retrying it on every launch
    /// would delay each one by a full copy attempt.
    static let maximumAttempts = 3

    private static let log = Logger(subsystem: "dev.berrydb", category: "data-directory")

    /// What decides whether the window offers the import.
    public struct OfferState: Equatable, Sendable {
        /// The process runs in the App Sandbox and has the group container.
        public var sandboxed: Bool
        /// The data folder is the group container: the migration finished.
        public var migrated: Bool
        /// The migration found nothing to copy in some launch.
        public var offerRecorded: Bool
        /// The automatic offer has been shown in this install.
        public var alreadyOffered: Bool
        /// A folder has been chosen and waits for the next launch.
        public var requestPending: Bool
        /// The store opened, so `profileCount` is known.
        public var storeOpened: Bool
        public var profileCount: Int

        public init(
            sandboxed: Bool, migrated: Bool, offerRecorded: Bool, alreadyOffered: Bool, requestPending: Bool,
            storeOpened: Bool, profileCount: Int
        ) {
            self.sandboxed = sandboxed
            self.migrated = migrated
            self.offerRecorded = offerRecorded
            self.alreadyOffered = alreadyOffered
            self.requestPending = requestPending
            self.storeOpened = storeOpened
            self.profileCount = profileCount
        }
    }

    public enum Offer: Equatable, Sendable {
        case none
        /// Ask for the earlier version's folder.
        case chooseFolder
        /// A folder was chosen but has not been imported yet, for example
        /// because another instance was still running at launch. Without
        /// saying so the window would show the empty store and nothing else.
        case requestWaiting
    }

    /// What the window shows when it appears.
    ///
    /// A store with no connection profiles is offered the import even
    /// without the offer marker: builds before this one wrote the migration
    /// marker and recorded nothing else, so their users have only an empty
    /// store to show for it. The sandbox cannot look for the old folder, so
    /// a user who never had an earlier version is asked as well, once; the
    /// File menu reaches the import after that.
    public static func offer(_ state: OfferState) -> Offer {
        guard state.sandboxed, state.migrated else { return .none }
        if state.requestPending { return .requestWaiting }
        guard state.storeOpened, !state.alreadyOffered else { return .none }
        return state.offerRecorded || state.profileCount == 0 ? .chooseFolder : .none
    }

    /// Whether a launch has an import to carry out or finish, so the check
    /// for other running instances is made only then.
    public static func hasPendingWork(in folder: URL) -> Bool {
        exists(requestFileName, in: folder) || exists(DataDirectoryMigration.importInProgressMarkerName, in: folder)
    }

    public static func requestPending(in folder: URL) -> Bool {
        exists(requestFileName, in: folder)
    }

    /// The group container when this process can import into it: sandboxed
    /// and entitled to the group. Nil in tests and in `swift run`, which
    /// read the home folder directly and have nothing to import.
    public static func folder() -> URL? {
        guard AppGroup.isSandboxed() else { return nil }
        return AppGroup.containerURL()
    }

    public static func offerState(in folder: URL, storeOpened: Bool, profileCount: Int) -> OfferState {
        OfferState(
            sandboxed: true,
            migrated: exists(DataDirectory.migrationMarkerName, in: folder),
            offerRecorded: exists(offerMarkerName, in: folder),
            alreadyOffered: exists(offerShownMarkerName, in: folder),
            requestPending: exists(requestFileName, in: folder),
            storeOpened: storeOpened,
            profileCount: profileCount
        )
    }

    public static func recordOffer(in folder: URL) {
        write(Data(), named: offerMarkerName, in: folder)
    }

    /// Called when the automatic offer is presented rather than when it is
    /// closed, so that a quit or a crash with the sheet open does not bring
    /// it back either.
    public static func markOffered(in folder: URL) {
        write(Data(), named: offerShownMarkerName, in: folder)
    }

    /// Saves the chosen folder for the next launch, replacing any earlier
    /// request and its failures.
    public static func saveRequest(bookmark: Data, in folder: URL) throws {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(failureCountFileName))
        let url = folder.appendingPathComponent(requestFileName)
        try bookmark.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func cancelRequest(in folder: URL) {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(requestFileName))
    }

    /// Whether the last requested import failed, so the offer can say so.
    public static func lastImportFailed(in folder: URL) -> Bool {
        failureCount(in: folder) > 0
    }

    public enum RequestOutcome: Equatable, Sendable {
        case noRequest
        case imported(movedAside: [String])
        /// Another instance of the app is running and may have the store
        /// open; the request waits for a later launch, and no failure is
        /// counted.
        case deferred
        /// The request stays for the next launch.
        case willRetry(attempt: Int)
        /// The request was dropped.
        case abandoned
    }

    /// Imports the requested folder, if any. Runs before anything opens
    /// the store.
    ///
    /// Everything happens under `DataDirectoryMigration`'s lock. A second
    /// instance launched meanwhile waits there, so it opens the store only
    /// after the import is over, and then finds the request gone instead of
    /// importing again and moving the first instance's open store aside.
    /// Other instances are looked for only once the lock is held: one that
    /// is running may have the store open, and nothing moves under it.
    ///
    /// An import that stopped part-way is finished first, from its copies,
    /// whether or not the request can still be read. On failure the data
    /// the app has been using stays in use. A request whose folder cannot
    /// be opened or no longer holds a store is dropped at once, since a
    /// retry would find the same; any other failure is retried on the next
    /// launch, up to `maximumAttempts`.
    ///
    /// - Parameters:
    ///   - otherInstanceRunning: whether another process of the app runs.
    ///   - open: resolves the bookmark and starts access to the folder;
    ///     returns the folder and a closure that ends the access.
    ///   - checkStore: see `DataDirectoryMigration.importFolder(_:into:checkStore:copyStore:)`.
    public static func runPendingRequest(
        in target: URL,
        otherInstanceRunning: () -> Bool,
        open: (Data) throws -> (folder: URL, stopAccess: () -> Void),
        checkStore: (URL) throws -> Void,
        copyStore: (URL, URL) throws -> Void
    ) -> RequestOutcome {
        do {
            return try DataDirectoryMigration.withImportLock(in: target) {
                runLocked(
                    in: target, otherInstanceRunning: otherInstanceRunning, open: open, checkStore: checkStore,
                    copyStore: copyStore
                )
            }
        } catch {
            // Only taking the lock can throw here; nothing has moved.
            log.error("The data import could not take its lock: \(error.localizedDescription)")
            return .deferred
        }
    }

    private static func runLocked(
        in target: URL,
        otherInstanceRunning: () -> Bool,
        open: (Data) throws -> (folder: URL, stopAccess: () -> Void),
        checkStore: (URL) throws -> Void,
        copyStore: (URL, URL) throws -> Void
    ) -> RequestOutcome {
        // Read again under the lock: an instance that held it before this
        // one may have finished the import and removed both.
        let bookmark = try? Data(contentsOf: target.appendingPathComponent(requestFileName))
        let unfinished = exists(DataDirectoryMigration.importInProgressMarkerName, in: target)
        guard bookmark != nil || unfinished else { return .noRequest }
        if otherInstanceRunning() {
            log.notice("Another instance of the app is running; the data import waits for a later launch")
            return .deferred
        }

        do {
            if let movedAside = try DataDirectoryMigration.finishImport(in: target) {
                finish(in: target)
                return .imported(movedAside: movedAside)
            }
        } catch {
            return failed(in: target, error: error)
        }
        guard let bookmark else { return .noRequest }

        let source: URL
        let stopAccess: () -> Void
        do {
            (source, stopAccess) = try open(bookmark)
        } catch {
            log.error("The folder chosen for the data import cannot be opened: \(error.localizedDescription)")
            return abandon(in: target)
        }
        defer { stopAccess() }
        do {
            let movedAside = try DataDirectoryMigration.importFolder(
                source, into: target, checkStore: checkStore, copyStore: copyStore
            )
            finish(in: target)
            return .imported(movedAside: movedAside)
        } catch DataDirectoryMigration.ImportError.noStore, DataDirectoryMigration.ImportError.sameFolder {
            log.error("The folder chosen for the data import is not a BerryDB data folder")
            return abandon(in: target)
        } catch {
            return failed(in: target, error: error)
        }
    }

    private static func finish(in target: URL) {
        for name in [requestFileName, offerMarkerName, failureCountFileName] {
            try? FileManager.default.removeItem(at: target.appendingPathComponent(name))
        }
    }

    private static func failed(in target: URL, error: Error) -> RequestOutcome {
        let attempt = failureCount(in: target) + 1
        // The error names file paths, which hold the user name, so it keeps
        // the default redaction.
        log.error("Data import attempt \(attempt, privacy: .public) failed; the current data stays in use: \(error.localizedDescription)")
        guard attempt < maximumAttempts else { return abandon(in: target) }
        write(Data("\(attempt)".utf8), named: failureCountFileName, in: target)
        return .willRetry(attempt: attempt)
    }

    /// Drops the request, removes copies no plan needs, and records the
    /// failure so the sheet says the import did not complete.
    ///
    /// The automatic offer is re-armed only while the count is below the
    /// limit, which is once per request. An unfinished import whose plan
    /// cannot be read or whose renames keep failing stays pending, and
    /// fails again on every launch; re-arming each time would show the
    /// sheet on every launch, and choosing a folder again cannot help while
    /// that plan remains.
    private static func abandon(in target: URL) -> RequestOutcome {
        let rearm = failureCount(in: target) < maximumAttempts
        cancelRequest(in: target)
        DataDirectoryMigration.removeImportLeftovers(in: target)
        write(Data("\(maximumAttempts)".utf8), named: failureCountFileName, in: target)
        if rearm {
            recordOffer(in: target)
            try? FileManager.default.removeItem(at: target.appendingPathComponent(offerShownMarkerName))
        }
        return .abandoned
    }

    private static func failureCount(in folder: URL) -> Int {
        (try? String(contentsOf: folder.appendingPathComponent(failureCountFileName), encoding: .utf8))
            .flatMap { Int($0) } ?? 0
    }

    private static func exists(_ name: String, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }

    /// The state files are hints: one that cannot be written costs at most
    /// an offer shown once more or once less, never data.
    private static func write(_ data: Data, named name: String, in folder: URL) {
        let url = folder.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            log.error("Could not write \(name, privacy: .public): \(error.localizedDescription)")
        }
    }
}
