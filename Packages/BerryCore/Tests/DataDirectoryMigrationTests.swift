import BerryAppGroup
@testable import BerryCore
import Foundation
import SQLite3
import Synchronization
import Testing

/// Every folder here is a throwaway one under the temporary directory; the
/// group container and Application Support are never touched. The store
/// copy is a plain byte copy: the GRDB copy the app passes in is tested in
/// BerryStoreTests.
@Suite("Data directory migration")
struct DataDirectoryMigrationTests {
    private final class Sandbox {
        let root: URL
        let legacy: URL
        let target: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-data-migration-\(UUID().uuidString)", isDirectory: true)
            legacy = root.appendingPathComponent("Application Support/BerryDB", isDirectory: true)
            target = root.appendingPathComponent("Group Container", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// A legacy folder as an existing install leaves it: files 0644 and
        /// folders 0755, the modes the app created them with.
        func populateLegacy() throws {
            try write("store", to: "store.sqlite")
            try write("host ssh-ed25519 AAAA", to: "known_hosts")
            try write("license", to: "license.blob")
            try write("{\"tool\":\"query\"}\n", to: "mcp-audit.jsonl")
            try write("dump", to: "backups/profile-1/2026-01-01.sql")
            try write("{}", to: "backups/profile-1/bundle/manifest.json")
            try write("# skill", to: "skills/review.md")
            for path in try allPaths(in: legacy) {
                let isFolder = (try? legacy.appendingPathComponent(path).resourceValues(forKeys: [.isDirectoryKey]))?
                    .isDirectory == true
                try FileManager.default.setAttributes(
                    [.posixPermissions: isFolder ? 0o755 : 0o644], ofItemAtPath: legacy.appendingPathComponent(path).path
                )
            }
        }

        func write(_ text: String, to path: String, in folder: URL? = nil) throws {
            let url = (folder ?? legacy).appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url)
        }

        func text(_ path: String, in folder: URL) -> String? {
            (try? Data(contentsOf: folder.appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
        }

        /// Every path under `folder`, relative to it, sorted, less the
        /// migration's lock file, which stays once created.
        func allPaths(in folder: URL) throws -> [String] {
            guard let enumerator = FileManager.default.enumerator(atPath: folder.path) else { return [] }
            return enumerator.compactMap { $0 as? String }
                .filter { $0 != DataDirectoryMigration.lockFileName }
                .sorted()
        }

        var marker: URL { target.appendingPathComponent(DataDirectory.migrationMarkerName) }
    }

    private static let legacyPaths = [
        "backups", "backups/profile-1", "backups/profile-1/2026-01-01.sql", "backups/profile-1/bundle",
        "backups/profile-1/bundle/manifest.json", "known_hosts", "license.blob", "mcp-audit.jsonl", "skills",
        "skills/review.md", "store.sqlite",
    ]

    private static let legacyFiles = [
        "backups/profile-1/2026-01-01.sql", "backups/profile-1/bundle/manifest.json", "known_hosts", "license.blob",
        "mcp-audit.jsonl", "skills/review.md", "store.sqlite",
    ]

    /// Copies the store's bytes, standing in for the GRDB backup.
    private static func byteCopy(_ source: URL, _ destination: URL) throws {
        try Data(contentsOf: source).write(to: destination)
    }

    private struct Interrupted: Error {}

    /// Imports under the lock, as `LegacyDataImport.runPendingRequest` does.
    private static func importFolder(
        _ source: URL, into target: URL, checkStore: (URL) throws -> Void, copyStore: (URL, URL) throws -> Void
    ) throws -> [String] {
        try DataDirectoryMigration.withImportLock(in: target) {
            try DataDirectoryMigration.importFolder(source, into: target, checkStore: checkStore, copyStore: copyStore)
        }
    }

    /// Finishes an unfinished import under the lock, as a launch does.
    private static func resumeImport(in target: URL) throws -> [String]? {
        try DataDirectoryMigration.withImportLock(in: target) { try DataDirectoryMigration.finishImport(in: target) }
    }

    /// The stores in these tests are text, not SQLite files; the check the
    /// app runs is tested on real stores below.
    private static func noCheck(_: URL) throws {}

    @Test func migrationCopiesEveryFileAndKeepsLegacy() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        let legacyBefore = try sandbox.allPaths(in: sandbox.legacy)
        var storeDestinations: [URL] = []

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) {
            storeDestinations.append($1)
            try Self.byteCopy($0, $1)
        }

        #expect(outcome == .migrated(movedAside: []))
        #expect(try sandbox.allPaths(in: sandbox.target) == (Self.legacyPaths + [DataDirectory.migrationMarkerName]).sorted())
        for path in Self.legacyFiles {
            #expect(sandbox.text(path, in: sandbox.target) == sandbox.text(path, in: sandbox.legacy), "\(path)")
        }
        // The store is copied to another name in the target and renamed into
        // place, so a crash cannot leave a partial store.sqlite.
        #expect(storeDestinations.count == 1)
        #expect(storeDestinations.first?.deletingLastPathComponent().standardizedFileURL
            == sandbox.target.standardizedFileURL)
        #expect(storeDestinations.first?.lastPathComponent != DataDirectoryMigration.storeFileName)
        // The legacy folder is what an older build reads after a downgrade.
        #expect(try sandbox.allPaths(in: sandbox.legacy) == legacyBefore)
        #expect(sandbox.text("store.sqlite", in: sandbox.legacy) == "store")
    }

    /// The group container is created with mode 0700, and copies must not
    /// carry the legacy folder's group- and world-readable modes into it.
    @Test func copiesAreReadableByTheOwnerOnly() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()

        _ = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        let paths = try sandbox.allPaths(in: sandbox.target)
        #expect(paths.count == Self.legacyPaths.count + 1)
        for path in paths {
            let url = sandbox.target.appendingPathComponent(path)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
            let isFolder = attributes[.type] as? FileAttributeType == .typeDirectory
            #expect(mode == (isFolder ? 0o700 : 0o600), "\(path) has mode \(String(mode ?? -1, radix: 8))")
        }
    }

    @Test func migrationRunsOnce() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        _ = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)
        try sandbox.write("changed in the group", to: "known_hosts", in: sandbox.target)
        var copies = 0

        let second = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
            copies += 1
        }

        #expect(second == .alreadyMigrated)
        #expect(copies == 0)
        #expect(sandbox.text("known_hosts", in: sandbox.target) == "changed in the group")
    }

    /// "Reset local data" deletes the store in the data folder. The marker
    /// stays, so the next launch starts empty instead of bringing back the
    /// legacy store the reset was meant to discard.
    @Test func aResetStoreIsNotCopiedAgain() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        _ = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)
        try FileManager.default.removeItem(at: sandbox.target.appendingPathComponent("store.sqlite"))

        let again = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(again == .alreadyMigrated)
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite").path))
    }

    /// A store already in the group container, with its write-ahead log,
    /// is moved aside rather than overwritten, and the legacy data the app
    /// has been using wins.
    @Test func existingGroupStoreIsMovedAsideNotOverwritten() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try sandbox.write("group store", to: "store.sqlite", in: sandbox.target)
        try sandbox.write("group log", to: "store.sqlite-wal", in: sandbox.target)
        var copies = 0

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) {
            copies += 1
            try Self.byteCopy($0, $1)
        }

        #expect(outcome == .migrated(movedAside: ["store.sqlite"]))
        #expect(copies == 1)
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
        #expect(sandbox.text(".store.sqlite.pre-migration", in: sandbox.target) == "group store")
        #expect(sandbox.text(".store.sqlite.pre-migration-wal", in: sandbox.target) == "group log")
        // A log left beside the new store would be replayed into it.
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite-wal").path))
        #expect(FileManager.default.fileExists(atPath: sandbox.marker.path))
    }

    @Test func migrationWithNoLegacyDataDoesNothing() throws {
        let sandbox = try Sandbox()
        var copies = 0

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
            copies += 1
        }

        #expect(outcome == .nothingToMigrate)
        #expect(copies == 0)
        // The marker alone: a new install starts in the group container.
        #expect(try sandbox.allPaths(in: sandbox.target) == [DataDirectory.migrationMarkerName])
        #expect(!FileManager.default.fileExists(atPath: sandbox.legacy.path))
    }

    @Test func anEmptyLegacyFolderHasNothingToMigrate() throws {
        let sandbox = try Sandbox()
        try FileManager.default.createDirectory(at: sandbox.legacy, withIntermediateDirectories: true)

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .nothingToMigrate)
        #expect(try sandbox.allPaths(in: sandbox.target) == [DataDirectory.migrationMarkerName])
    }

    @Test func interruptedMigrationResumes() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()

        // A copy that dies part-way, leaving a partial file behind as a
        // crash would.
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, destination in
                try Data("sto".utf8).write(to: destination)
                throw Interrupted()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: sandbox.marker.path))
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite").path))

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        // What the first run copied is its own work, not a conflict.
        #expect(outcome == .migrated(movedAside: []))
        #expect(try sandbox.allPaths(in: sandbox.target) == (Self.legacyPaths + [DataDirectory.migrationMarkerName]).sorted())
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
    }

    /// Between an interrupted run and the next, the app keeps working on
    /// the legacy folder, so what the first run copied may be out of date.
    @Test func aResumedMigrationCopiesTheLatestLegacyData() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                throw Interrupted()
            }
        }
        try sandbox.write("host ssh-ed25519 BBBB", to: "known_hosts")
        try sandbox.write("second dump", to: "backups/profile-1/2026-01-02.sql")

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: []))
        #expect(sandbox.text("known_hosts", in: sandbox.target) == "host ssh-ed25519 BBBB")
        #expect(sandbox.text("backups/profile-1/2026-01-02.sql", in: sandbox.target) == "second dump")
        #expect(try sandbox.allPaths(in: sandbox.target).filter { $0.hasPrefix(".") } == [DataDirectory.migrationMarkerName])
    }

    /// What the target held before the migration began is reported as
    /// moved aside when an interrupted run is resumed.
    @Test func aResumedMigrationReportsWhatWasMovedAside() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try sandbox.write("group hosts", to: "known_hosts", in: sandbox.target)
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                throw Interrupted()
            }
        }

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: ["known_hosts"]))
        #expect(sandbox.text("known_hosts", in: sandbox.target) == "host ssh-ed25519 AAAA")
        #expect(sandbox.text(".known_hosts.pre-migration", in: sandbox.target) == "group hosts")
    }

    /// A legacy item deleted between an interrupted run and the next, for
    /// example by "Reset local data", does not come back from the copy the
    /// first run made.
    @Test func anItemDeletedFromLegacyMidwayIsNotResurrected() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                throw Interrupted()
            }
        }
        #expect(FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("license.blob").path))
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("license.blob"))

        _ = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("license.blob").path))
    }

    /// An item only the group container holds is not legacy data and stays,
    /// across an interrupted run too.
    @Test func groupItemsWithNoLegacyCounterpartStay() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("skills"))
        try sandbox.write("# group skill", to: "skills/group.md", in: sandbox.target)
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                throw Interrupted()
            }
        }

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: []))
        #expect(sandbox.text("skills/group.md", in: sandbox.target) == "# group skill")
    }

    /// The app keeps working on the legacy folder after an interrupted run.
    /// An item it creates there in the meantime is legacy data, and replaces
    /// the group container's own item, which the first run had to keep.
    @Test func aLegacyItemCreatedAfterAnInterruptionReplacesTheGroupOne() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("skills"))
        try sandbox.write("# group skill", to: "skills/group.md", in: sandbox.target)
        #expect(throws: Interrupted.self) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                throw Interrupted()
            }
        }
        try sandbox.write("# new skill", to: "skills/new.md")

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: ["skills"]))
        #expect(sandbox.text("skills/new.md", in: sandbox.target) == "# new skill")
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("skills/group.md").path))
        #expect(sandbox.text(".skills.pre-migration/group.md", in: sandbox.target) == "# group skill")
    }

    /// A crash after the group store was renamed aside but before its log
    /// followed leaves the log beside the store's old name. The next run
    /// moves it after the store instead of discarding it.
    @Test func aStoreMoveInterruptedBeforeItsSidecarsKeepsThem() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        let plan = DataDirectoryMigration.Plan(movedAside: ["store.sqlite": ".store.sqlite.pre-migration"], kept: [])
        try JSONEncoder().encode(plan)
            .write(to: sandbox.target.appendingPathComponent(DataDirectoryMigration.inProgressMarkerName))
        try sandbox.write("group store", to: ".store.sqlite.pre-migration", in: sandbox.target)
        try sandbox.write("group log", to: "store.sqlite-wal", in: sandbox.target)
        try sandbox.write("group index", to: "store.sqlite-shm", in: sandbox.target)

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: ["store.sqlite"]))
        #expect(sandbox.text(".store.sqlite.pre-migration-wal", in: sandbox.target) == "group log")
        #expect(sandbox.text(".store.sqlite.pre-migration-shm", in: sandbox.target) == "group index")
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite-wal").path))
    }

    /// Without its plan a resumed run cannot tell the group container's own
    /// items from its earlier copies, so it stops rather than guess, and the
    /// app stays on the legacy folder.
    @Test func anUnreadablePlanStopsTheMigration() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try Data("{\"movedAs".utf8)
            .write(to: sandbox.target.appendingPathComponent(DataDirectoryMigration.inProgressMarkerName))
        var copies = 0

        #expect(throws: DataDirectoryMigration.MigrationError.unreadablePlan) {
            try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target) { _, _ in
                copies += 1
            }
        }

        #expect(copies == 0)
        #expect(!FileManager.default.fileExists(atPath: sandbox.marker.path))
        #expect(try sandbox.allPaths(in: sandbox.target) == [DataDirectoryMigration.inProgressMarkerName])
    }

    /// Temporary copies left by a crash go, also for an item the legacy
    /// folder no longer has.
    @Test func leftoverTemporaryCopiesAreRemovedForEveryItem() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("license.blob"))
        for leftover in [".license.blob.migrating", ".license.blob.replaced", ".known_hosts.migrating", ".skills.replaced/a.md"] {
            try sandbox.write("partial", to: leftover, in: sandbox.target)
        }

        _ = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(try sandbox.allPaths(in: sandbox.target).filter { $0.hasPrefix(".") } == [DataDirectory.migrationMarkerName])
    }

    /// Two app instances launched together: the second waits for the first
    /// and finds the migration done, instead of removing the first one's
    /// temporary copy or moving its store aside.
    @Test func concurrentRunsMigrateOnce() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        final class Results: Sendable {
            let copies = Mutex(0)
            let outcomes = Mutex<[DataDirectoryMigration.Outcome]>([])
            let errors = Mutex<[String]>([])
        }
        let results = Results()
        let legacy = sandbox.legacy
        let target = sandbox.target

        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            do {
                let outcome = try DataDirectoryMigration.runIfNeeded(legacy: legacy, target: target) { source, destination in
                    results.copies.withLock { $0 += 1 }
                    // Long enough for the other run to reach the store.
                    Thread.sleep(forTimeInterval: 0.3)
                    try Self.byteCopy(source, destination)
                }
                results.outcomes.withLock { $0.append(outcome) }
            } catch {
                results.errors.withLock { $0.append("\(error)") }
            }
        }

        #expect(results.errors.withLock { $0 } == [])
        #expect(results.copies.withLock { $0 } == 1)
        #expect(Set(results.outcomes.withLock { $0 }.map { "\($0)" }) == ["migrated(movedAside: [])", "alreadyMigrated"])
        #expect(try sandbox.allPaths(in: sandbox.target) == (Self.legacyPaths + [DataDirectory.migrationMarkerName]).sorted())
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
    }

    /// A folder is copied under a temporary name and renamed when complete,
    /// so one that a crash stopped part-way is never taken for a whole one.
    @Test func aPartlyCopiedFolderIsCopiedAgain() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        let partial = DataDirectoryMigration.temporaryName(for: "backups")
        try sandbox.write("partial", to: "\(partial)/profile-1/2026-01-01.sql", in: sandbox.target)

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.target, copyStore: Self.byteCopy)

        #expect(outcome == .migrated(movedAside: []))
        #expect(try sandbox.allPaths(in: sandbox.target) == (Self.legacyPaths + [DataDirectory.migrationMarkerName]).sorted())
        #expect(sandbox.text("backups/profile-1/2026-01-01.sql", in: sandbox.target) == "dump")
    }

    @Test func theSameFolderIsNotMigrated() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()

        let outcome = try DataDirectoryMigration.runIfNeeded(legacy: sandbox.legacy, target: sandbox.legacy, copyStore: Self.byteCopy)

        #expect(outcome == .sameFolder)
        #expect(try sandbox.allPaths(in: sandbox.legacy) == Self.legacyPaths)
    }

    // MARK: - Import from a folder the user chose

    /// The group container of a launch that found nothing to migrate: the
    /// marker, a new store with its log, and items the new install created.
    private static func populateNewInstall(_ sandbox: Sandbox) throws {
        try Data().write(to: sandbox.marker)
        try sandbox.write("group store", to: "store.sqlite", in: sandbox.target)
        try sandbox.write("group log", to: "store.sqlite-wal", in: sandbox.target)
        try sandbox.write("group hosts", to: "known_hosts", in: sandbox.target)
    }

    @Test func importMovesTheTargetsItemsAsideAndKeepsTheSource() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try sandbox.write("legacy log", to: "store.sqlite-wal")
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("skills"))
        try Self.populateNewInstall(sandbox)
        try sandbox.write("# group skill", to: "skills/group.md", in: sandbox.target)
        let sourceBefore = try sandbox.allPaths(in: sandbox.legacy)
        var storeSources: [URL] = []

        let movedAside = try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck) { source, destination in
            storeSources.append(source)
            // The backup reads the log as well as the main file.
            #expect(FileManager.default.fileExists(atPath: source.path + "-wal"))
            try Self.byteCopy(source, destination)
        }

        #expect(movedAside == ["known_hosts", "store.sqlite"])
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
        #expect(sandbox.text("known_hosts", in: sandbox.target) == "host ssh-ed25519 AAAA")
        #expect(sandbox.text("backups/profile-1/2026-01-01.sql", in: sandbox.target) == "dump")
        #expect(sandbox.text(".store.sqlite.pre-import", in: sandbox.target) == "group store")
        #expect(sandbox.text(".store.sqlite.pre-import-wal", in: sandbox.target) == "group log")
        #expect(sandbox.text(".known_hosts.pre-import", in: sandbox.target) == "group hosts")
        // The new store must not inherit the old one's log.
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite-wal").path))
        // Only the target has skills: that is the new install's own data.
        #expect(sandbox.text("skills/group.md", in: sandbox.target) == "# group skill")
        #expect(try sandbox.allPaths(in: sandbox.target).filter { $0.hasPrefix(".") && !$0.contains("/") } == [
            ".known_hosts.pre-import", DataDirectory.migrationMarkerName, ".store.sqlite.pre-import",
            ".store.sqlite.pre-import-wal",
        ])
        // The store is backed up from a copy in the target, so SQLite never
        // opens, checkpoints or removes anything in the chosen folder.
        #expect(storeSources.count == 1)
        #expect(storeSources.first?.deletingLastPathComponent().standardizedFileURL == sandbox.target.standardizedFileURL)
        #expect(try sandbox.allPaths(in: sandbox.legacy) == sourceBefore)
        #expect(sandbox.text("store.sqlite", in: sandbox.legacy) == "store")
        #expect(sandbox.text("store.sqlite-wal", in: sandbox.legacy) == "legacy log")
    }

    @Test func importedItemsAreReadableByTheOwnerOnly() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try Self.populateNewInstall(sandbox)

        _ = try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck, copyStore: Self.byteCopy)

        for path in Self.legacyPaths {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: sandbox.target.appendingPathComponent(path).path
            )
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
            let isFolder = attributes[.type] as? FileAttributeType == .typeDirectory
            #expect(mode == (isFolder ? 0o700 : 0o600), "\(path) has mode \(String(mode ?? -1, radix: 8))")
        }
    }

    @Test func aFolderWithoutAStoreIsRejected() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try FileManager.default.removeItem(at: sandbox.legacy.appendingPathComponent("store.sqlite"))
        try Self.populateNewInstall(sandbox)
        let targetBefore = try sandbox.allPaths(in: sandbox.target)

        #expect(throws: DataDirectoryMigration.ImportError.noStore) {
            try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck, copyStore: Self.byteCopy)
        }
        #expect(try sandbox.allPaths(in: sandbox.target) == targetBefore)
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "group store")
    }

    @Test func theTargetCannotBeImportedIntoItself() throws {
        let sandbox = try Sandbox()
        try Self.populateNewInstall(sandbox)

        #expect(throws: DataDirectoryMigration.ImportError.sameFolder) {
            try Self.importFolder(sandbox.target, into: sandbox.target, checkStore: Self.noCheck, copyStore: Self.byteCopy)
        }
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "group store")
    }

    /// Every item is copied before anything in the target moves. A copy
    /// that fails leaves the app's current data exactly as it was, and a
    /// later attempt starts over.
    @Test func aFailedImportLeavesTheTargetUntouched() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try Self.populateNewInstall(sandbox)
        let targetBefore = try sandbox.allPaths(in: sandbox.target)

        #expect(throws: Interrupted.self) {
            try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck) { _, destination in
                try Data("sto".utf8).write(to: destination)
                throw Interrupted()
            }
        }
        #expect(try sandbox.allPaths(in: sandbox.target) == targetBefore)
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "group store")
        #expect(try Self.resumeImport(in: sandbox.target) == nil)

        let movedAside = try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck, copyStore: Self.byteCopy)

        #expect(movedAside == ["known_hosts", "store.sqlite"])
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
    }

    /// A crash during the renames leaves the plan and the remaining copies.
    /// The next launch finishes from those copies alone, without the chosen
    /// folder, whose access may not be available again.
    @Test func anInterruptedImportFinishesWithoutTheSource() throws {
        let sandbox = try Sandbox()
        try Data().write(to: sandbox.marker)
        let plan = DataDirectoryMigration.ImportPlan(
            movedAside: ["known_hosts": ".known_hosts.pre-import", "store.sqlite": ".store.sqlite.pre-import"],
            imported: ["known_hosts", "store.sqlite"]
        )
        try JSONEncoder().encode(plan)
            .write(to: sandbox.target.appendingPathComponent(DataDirectoryMigration.importInProgressMarkerName))
        // known_hosts is done; the store was renamed aside before its log
        // followed, and its copy is still under the temporary name.
        try sandbox.write("group hosts", to: ".known_hosts.pre-import", in: sandbox.target)
        try sandbox.write("host ssh-ed25519 AAAA", to: "known_hosts", in: sandbox.target)
        try sandbox.write("group store", to: ".store.sqlite.pre-import", in: sandbox.target)
        try sandbox.write("group log", to: "store.sqlite-wal", in: sandbox.target)
        try sandbox.write("store", to: DataDirectoryMigration.importTemporaryName(for: "store.sqlite"), in: sandbox.target)

        let movedAside = try Self.resumeImport(in: sandbox.target)

        #expect(movedAside == ["known_hosts", "store.sqlite"])
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
        #expect(sandbox.text("known_hosts", in: sandbox.target) == "host ssh-ed25519 AAAA")
        #expect(sandbox.text(".store.sqlite.pre-import", in: sandbox.target) == "group store")
        #expect(sandbox.text(".store.sqlite.pre-import-wal", in: sandbox.target) == "group log")
        #expect(sandbox.text(".known_hosts.pre-import", in: sandbox.target) == "group hosts")
        #expect(!FileManager.default.fileExists(atPath: sandbox.target.appendingPathComponent("store.sqlite-wal").path))
        #expect(!FileManager.default.fileExists(
            atPath: sandbox.target.appendingPathComponent(DataDirectoryMigration.importInProgressMarkerName).path
        ))
        #expect(try Self.resumeImport(in: sandbox.target) == nil)
    }

    /// If an attempt to finish failed and the app then created a new store,
    /// that store is moved aside too, never deleted.
    @Test func aStoreCreatedBeforeAnImportFinishedIsMovedAsideToo() throws {
        let sandbox = try Sandbox()
        try Data().write(to: sandbox.marker)
        let plan = DataDirectoryMigration.ImportPlan(
            movedAside: ["store.sqlite": ".store.sqlite.pre-import"], imported: ["store.sqlite"]
        )
        try JSONEncoder().encode(plan)
            .write(to: sandbox.target.appendingPathComponent(DataDirectoryMigration.importInProgressMarkerName))
        try sandbox.write("group store", to: ".store.sqlite.pre-import", in: sandbox.target)
        try sandbox.write("store created since", to: "store.sqlite", in: sandbox.target)
        try sandbox.write("store", to: DataDirectoryMigration.importTemporaryName(for: "store.sqlite"), in: sandbox.target)

        _ = try Self.resumeImport(in: sandbox.target)

        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
        #expect(sandbox.text(".store.sqlite.pre-import", in: sandbox.target) == "group store")
        #expect(sandbox.text(".store.sqlite.pre-import-2", in: sandbox.target) == "store created since")
    }

    /// The legacy migration and the import keep separate plans, so neither
    /// mistakes the other's files for its own.
    @Test func anImportDoesNotChangeTheMigrationsOutcome() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try Self.populateNewInstall(sandbox)

        _ = try Self.importFolder(sandbox.legacy, into: sandbox.target, checkStore: Self.noCheck, copyStore: Self.byteCopy)
        let outcome = try DataDirectoryMigration.runIfNeeded(
            legacy: sandbox.root.appendingPathComponent("missing"), target: sandbox.target, copyStore: Self.byteCopy
        )

        #expect(outcome == .alreadyMigrated)
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "store")
    }

    /// A store that SQLite reports as damaged, such as one copied while an
    /// older version was writing to it, does not replace the store in use.
    @Test func aDamagedImportedStoreIsRejected() throws {
        let sandbox = try Sandbox()
        try sandbox.populateLegacy()
        try Self.populateNewInstall(sandbox)
        let targetBefore = try sandbox.allPaths(in: sandbox.target)

        #expect(throws: (any Error).self) {
            try Self.importFolder(
                sandbox.legacy, into: sandbox.target, checkStore: DataDirectoryMigration.quickCheck
            ) { _, destination in
                try Data(repeating: 0x5A, count: 8192).write(to: destination)
            }
        }
        #expect(try sandbox.allPaths(in: sandbox.target) == targetBefore)
        #expect(sandbox.text("store.sqlite", in: sandbox.target) == "group store")
    }

    @Test func aSoundStorePassesTheCheck() throws {
        let sandbox = try Sandbox()
        let store = sandbox.root.appendingPathComponent("sound.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(store.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (1);", nil, nil, nil) == SQLITE_OK)
        // A WAL store without its sidecars, as a clean close leaves it on a
        // SQLite that does not keep them.
        var keepLog: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &keepLog)
        sqlite3_close(db)
        #expect(!FileManager.default.fileExists(atPath: store.path + "-wal"))

        try DataDirectoryMigration.quickCheck(store)

        // The check leaves no sidecar beside the store it opened.
        #expect(!FileManager.default.fileExists(atPath: store.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: store.path + "-shm"))
    }

    /// A file SQLite cannot read as a database is reported apart from a
    /// database the check finds damaged; both fail the import.
    @Test func aFileThatIsNotADatabaseCannotBeChecked() throws {
        let sandbox = try Sandbox()
        let file = sandbox.root.appendingPathComponent("not-a-store.sqlite")
        try Data(repeating: 0x5A, count: 8192).write(to: file)

        #expect(throws: DataDirectoryMigration.ImportError.storeNotCheckable) {
            try DataDirectoryMigration.quickCheck(file)
        }
    }
}
