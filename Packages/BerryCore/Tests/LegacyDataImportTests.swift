import BerryAppGroup
@testable import BerryCore
import Foundation
import Synchronization
import Testing

/// Folders are throwaway ones under the temporary directory. The bookmark
/// is stood in for by the folder's path, since a security-scoped bookmark
/// needs a signed, sandboxed process.
@Suite("Import of an earlier version's data folder")
struct LegacyDataImportTests {
    private static func state(
        sandboxed: Bool = true, migrated: Bool = true, offerRecorded: Bool = false, alreadyOffered: Bool = false,
        requestPending: Bool = false, storeOpened: Bool = true, profileCount: Int = 0
    ) -> LegacyDataImport.OfferState {
        LegacyDataImport.OfferState(
            sandboxed: sandboxed, migrated: migrated, offerRecorded: offerRecorded, alreadyOffered: alreadyOffered,
            requestPending: requestPending, storeOpened: storeOpened, profileCount: profileCount
        )
    }

    // MARK: Offer decision

    @Test func aRecordedOfferIsShown() {
        #expect(LegacyDataImport.offer(Self.state(offerRecorded: true, profileCount: 3)) == .chooseFolder)
    }

    /// Builds before the offer marker existed left only the migration
    /// marker and an empty store.
    @Test func anEmptyMigratedStoreIsOfferedTheImportWithoutTheMarker() {
        #expect(LegacyDataImport.offer(Self.state()) == .chooseFolder)
        #expect(LegacyDataImport.offer(Self.state(profileCount: 1)) == .none)
    }

    @Test func noOfferOutsideTheSandbox() {
        #expect(LegacyDataImport.offer(Self.state(sandboxed: false, offerRecorded: true)) == .none)
    }

    /// Before the migration finishes the app still runs on the old folder.
    @Test func noOfferBeforeTheMigrationFinished() {
        #expect(LegacyDataImport.offer(Self.state(migrated: false, offerRecorded: true)) == .none)
    }

    /// The automatic offer appears once per install, whichever button
    /// closed it, so a new install is not asked again on every launch.
    @Test func theOfferAppearsOncePerInstall() {
        #expect(LegacyDataImport.offer(Self.state(offerRecorded: true, alreadyOffered: true)) == .none)
        #expect(LegacyDataImport.offer(Self.state(alreadyOffered: true)) == .none)
    }

    /// A chosen folder that a launch did not import, because another
    /// instance was running or the attempt failed, is reported instead of
    /// leaving the window on an empty store.
    @Test func aWaitingRequestIsReported() {
        #expect(LegacyDataImport.offer(Self.state(offerRecorded: true, requestPending: true)) == .requestWaiting)
        #expect(LegacyDataImport.offer(Self.state(alreadyOffered: true, requestPending: true, profileCount: 2)) == .requestWaiting)
        #expect(LegacyDataImport.offer(Self.state(sandboxed: false, requestPending: true)) == .none)
    }

    /// A store that did not open has an unknown number of profiles, and the
    /// window already reports the failure.
    @Test func noOfferWhenTheStoreDidNotOpen() {
        #expect(LegacyDataImport.offer(Self.state(offerRecorded: true, storeOpened: false)) == .none)
    }

    // MARK: Requests

    private final class Folders {
        let root: URL
        let source: URL
        let target: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-legacy-import-\(UUID().uuidString)", isDirectory: true)
            source = root.appendingPathComponent("BerryDB", isDirectory: true)
            target = root.appendingPathComponent("Group Container", isDirectory: true)
            for folder in [source, target] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data().write(to: target.appendingPathComponent(DataDirectory.migrationMarkerName))
            try Data("group store".utf8).write(to: target.appendingPathComponent("store.sqlite"))
            try Data("store".utf8).write(to: source.appendingPathComponent("store.sqlite"))
            LegacyDataImport.recordOffer(in: target)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var bookmark: Data { Data(source.path.utf8) }

        func text(_ name: String) -> String? {
            (try? Data(contentsOf: target.appendingPathComponent(name))).map { String(decoding: $0, as: UTF8.self) }
        }

        func state() -> LegacyDataImport.OfferState {
            LegacyDataImport.offerState(in: target, storeOpened: true, profileCount: 0)
        }
    }

    private struct Unavailable: Error {}

    private static func alone() -> Bool { false }

    /// The stores here are text; the real check is tested in the migration
    /// tests.
    private static func noCheck(_: URL) throws {}

    private static func byteCopy(_ source: URL, _ destination: URL) throws {
        try Data(contentsOf: source).write(to: destination)
    }

    private static func open(_ bookmark: Data) -> (folder: URL, stopAccess: () -> Void) {
        (URL(fileURLWithPath: String(decoding: bookmark, as: UTF8.self)), {})
    }

    @Test func withoutARequestNothingHappens() throws {
        let folders = try Folders()

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: Self.open, checkStore: Self.noCheck, copyStore: Self.byteCopy)

        #expect(outcome == .noRequest)
        #expect(folders.text("store.sqlite") == "group store")
    }

    @Test func aRequestIsImportedAndCleared() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        #expect(folders.state().requestPending)
        #expect(LegacyDataImport.hasPendingWork(in: folders.target))
        var accessStopped = false

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: { (Self.open($0).folder, { accessStopped = true }) },
            checkStore: Self.noCheck, copyStore: Self.byteCopy
        )

        #expect(outcome == .imported(movedAside: ["store.sqlite"]))
        #expect(accessStopped)
        #expect(folders.text("store.sqlite") == "store")
        let state = folders.state()
        #expect(!state.requestPending)
        #expect(!state.offerRecorded)
        #expect(!LegacyDataImport.lastImportFailed(in: folders.target))
    }

    /// A failure keeps the request for the next launch, up to the limit,
    /// and never touches the data in use.
    @Test func aFailingImportIsRetriedThenDropped() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        let failingCopy: (URL, URL) throws -> Void = { _, _ in throw Unavailable() }

        var outcomes: [LegacyDataImport.RequestOutcome] = []
        for _ in 0..<LegacyDataImport.maximumAttempts {
            outcomes.append(LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: Self.open, checkStore: Self.noCheck, copyStore: failingCopy))
            #expect(folders.text("store.sqlite") == "group store")
        }

        #expect(outcomes == [.willRetry(attempt: 1), .willRetry(attempt: 2), .abandoned])
        let state = folders.state()
        #expect(!state.requestPending)
        #expect(state.offerRecorded)
        #expect(LegacyDataImport.lastImportFailed(in: folders.target))
        #expect(LegacyDataImport.offer(state) == .chooseFolder)
    }

    /// A folder that cannot be opened again fails the same way every time.
    @Test func anUnopenableFolderIsDroppedAtOnce() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: { _ in throw Unavailable() }, checkStore: Self.noCheck, copyStore: Self.byteCopy
        )

        #expect(outcome == .abandoned)
        #expect(!folders.state().requestPending)
        #expect(LegacyDataImport.lastImportFailed(in: folders.target))
        #expect(folders.text("store.sqlite") == "group store")
        #expect(!LegacyDataImport.hasPendingWork(in: folders.target))
    }

    @Test func aFolderThatLostItsStoreIsDroppedAtOnce() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        try FileManager.default.removeItem(at: folders.source.appendingPathComponent("store.sqlite"))

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: Self.open, checkStore: Self.noCheck, copyStore: Self.byteCopy)

        #expect(outcome == .abandoned)
        #expect(folders.text("store.sqlite") == "group store")
    }

    /// Choosing a folder again after a failure starts a fresh count.
    @Test func aNewRequestClearsEarlierFailures() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        _ = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: { _ in throw Unavailable() }, checkStore: Self.noCheck, copyStore: Self.byteCopy)
        #expect(LegacyDataImport.lastImportFailed(in: folders.target))

        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)

        #expect(!LegacyDataImport.lastImportFailed(in: folders.target))
    }

    @Test func aShownOfferIsRemembered() throws {
        let folders = try Folders()
        #expect(LegacyDataImport.offer(folders.state()) == .chooseFolder)

        LegacyDataImport.markOffered(in: folders.target)

        #expect(folders.state().alreadyOffered)
        #expect(LegacyDataImport.offer(folders.state()) == .none)
    }

    /// A requested import that failed brings the offer back once, to say so.
    @Test func aFailedRequestOffersAgainOnce() throws {
        let folders = try Folders()
        LegacyDataImport.markOffered(in: folders.target)
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)

        _ = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: { _ in throw Unavailable() }, checkStore: Self.noCheck, copyStore: Self.byteCopy)

        #expect(LegacyDataImport.offer(folders.state()) == .chooseFolder)
        LegacyDataImport.markOffered(in: folders.target)
        #expect(LegacyDataImport.offer(folders.state()) == .none)
        #expect(LegacyDataImport.lastImportFailed(in: folders.target))
    }

    /// Tests run unsandboxed, where there is nothing to import.
    @Test func noImportFolderOutsideTheSandbox() {
        #expect(LegacyDataImport.folder() == nil)
    }

    // MARK: Other instances and repeated failures

    /// Two instances launched together, neither yet visible to the other:
    /// the second waits for the first and finds the request gone, instead
    /// of importing again and moving the first one's open store aside.
    @Test func concurrentLaunchesImportOnce() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        final class Results: Sendable {
            let copies = Mutex(0)
            let outcomes = Mutex<[LegacyDataImport.RequestOutcome]>([])
        }
        let results = Results()
        let target = folders.target

        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let outcome = LegacyDataImport.runPendingRequest(
                in: target, otherInstanceRunning: Self.alone, open: Self.open, checkStore: Self.noCheck
            ) { source, destination in
                results.copies.withLock { $0 += 1 }
                // Long enough for the other launch to reach the lock.
                Thread.sleep(forTimeInterval: 0.3)
                try Self.byteCopy(source, destination)
            }
            results.outcomes.withLock { $0.append(outcome) }
        }

        #expect(results.copies.withLock { $0 } == 1)
        #expect(Set(results.outcomes.withLock { $0 }.map { "\($0)" })
            == ["imported(movedAside: [\"store.sqlite\"])", "noRequest"])
        #expect(folders.text("store.sqlite") == "store")
        #expect(folders.text(".store.sqlite.pre-import") == "group store")
        #expect(folders.text(".store.sqlite.pre-import-2") == nil)
    }

    /// Another instance seen once the lock is held may have the store open:
    /// nothing moves, the request waits, and no failure is counted.
    @Test func anotherInstanceDefersTheImport() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        var copies = 0

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: { true }, open: Self.open, checkStore: Self.noCheck
        ) { _, _ in copies += 1 }

        #expect(outcome == .deferred)
        #expect(copies == 0)
        #expect(folders.text("store.sqlite") == "group store")
        #expect(folders.state().requestPending)
        #expect(!LegacyDataImport.lastImportFailed(in: folders.target))
        #expect(LegacyDataImport.offer(folders.state()) == .requestWaiting)
    }

    @Test func anotherInstanceDefersAnUnfinishedImport() throws {
        let folders = try Folders()
        let plan = DataDirectoryMigration.ImportPlan(
            movedAside: ["store.sqlite": ".store.sqlite.pre-import"], imported: ["store.sqlite"]
        )
        try JSONEncoder().encode(plan)
            .write(to: folders.target.appendingPathComponent(DataDirectoryMigration.importInProgressMarkerName))
        let temporary = folders.target.appendingPathComponent(DataDirectoryMigration.importTemporaryName(for: "store.sqlite"))
        try Data("store".utf8).write(to: temporary)

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: { true }, open: Self.open, checkStore: Self.noCheck,
            copyStore: Self.byteCopy
        )

        #expect(outcome == .deferred)
        #expect(folders.text("store.sqlite") == "group store")
        #expect(FileManager.default.fileExists(atPath: temporary.path))
    }

    /// An import that keeps failing after its request was dropped, such as
    /// one whose plan cannot be read, re-arms the offer once, not on every
    /// launch.
    @Test func aPersistentFailureOffersAgainOnlyOnce() throws {
        let folders = try Folders()
        LegacyDataImport.markOffered(in: folders.target)
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        try Data("{\"movedAs".utf8)
            .write(to: folders.target.appendingPathComponent(DataDirectoryMigration.importInProgressMarkerName))

        var offers: [LegacyDataImport.Offer] = []
        for _ in 0..<5 {
            _ = LegacyDataImport.runPendingRequest(
                in: folders.target, otherInstanceRunning: Self.alone, open: Self.open, checkStore: Self.noCheck,
                copyStore: Self.byteCopy
            )
            let offer = LegacyDataImport.offer(folders.state())
            offers.append(offer)
            // The window records the offer as shown when it presents it.
            if offer == .chooseFolder { LegacyDataImport.markOffered(in: folders.target) }
        }

        #expect(offers == [.requestWaiting, .requestWaiting, .chooseFolder, .none, .none])
        #expect(folders.text("store.sqlite") == "group store")
    }

    /// Copies a crash left behind are removed when their request is
    /// dropped; nothing else would, and a copy of the backups can be large.
    @Test func aDroppedRequestRemovesItsTemporaryCopies() throws {
        let folders = try Folders()
        try LegacyDataImport.saveRequest(bookmark: folders.bookmark, in: folders.target)
        for leftover in [
            DataDirectoryMigration.importTemporaryName(for: "backups") + "/a.sql",
            DataDirectoryMigration.importTemporaryName(for: "store.sqlite"), ".store.sqlite.import-source",
            ".store.sqlite.import-source-wal",
        ] {
            let url = folders.target.appendingPathComponent(leftover)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: url)
        }

        let outcome = LegacyDataImport.runPendingRequest(
            in: folders.target, otherInstanceRunning: Self.alone, open: { _ in throw Unavailable() },
            checkStore: Self.noCheck, copyStore: Self.byteCopy
        )

        #expect(outcome == .abandoned)
        let left = try FileManager.default.contentsOfDirectory(atPath: folders.target.path)
        #expect(!left.contains { $0.contains(".importing") || $0.contains("import-source") }, "\(left)")
        #expect(folders.text("store.sqlite") == "group store")
    }
}
