import BerryAppGroup
import Darwin
import Foundation
import os

/// Copies the app's data from `Application Support/BerryDB` into the
/// application group container, once, before anything opens the store.
///
/// Nothing is removed from the legacy folder and none of its data changes,
/// so an older version opened after a downgrade still finds its data, as it
/// was at the time of the migration, unless a sandboxed build has since had
/// macOS move that folder into its container (`DataDirectory.legacy()`).
///
/// Every item is copied under a temporary name in the target and renamed
/// into place only when complete, so a crash leaves either the whole item or
/// none of it. `DataDirectory.migrationMarkerName` is written last; until it
/// exists `DataDirectory.current()` keeps answering the legacy folder, and
/// the next launch resumes the copy.
public enum DataDirectoryMigration {
    public enum Outcome: Equatable, Sendable {
        /// The target is the legacy folder itself.
        case sameFolder
        /// An earlier launch finished the migration.
        case alreadyMigrated
        /// The legacy folder holds no data: a new install.
        case nothingToMigrate
        /// The data was copied. The items named in `movedAside` were already
        /// in the target when the migration began; each was renamed to
        /// `.<name>.pre-migration` and replaced by the legacy copy, which is
        /// the data the app has been using.
        case migrated(movedAside: [String])
    }

    public static let storeFileName = "store.sqlite"

    public enum MigrationError: Error, Equatable {
        /// `.migrating-from-legacy` exists but cannot be read.
        case unreadablePlan
    }

    private static let log = Logger(subsystem: "dev.berrydb", category: "data-directory")

    /// Everything the app keeps in its data folder. The MCP relay's socket
    /// and settings are not listed: they are in the group container already.
    static let itemNames = ["known_hosts", "license.blob", "mcp-audit.jsonl", "skills", "backups", storeFileName]

    /// SQLite's files beside a store. They belong to the store file and move
    /// with it: a log left beside a different store would be replayed into
    /// it.
    private static let storeSidecarSuffixes = ["-wal", "-shm", "-journal"]

    /// Present while a migration is under way; holds a `Plan`.
    static let inProgressMarkerName = ".migrating-from-legacy"

    /// Held with `flock` for the whole migration, so a second instance of
    /// the app launched at the same moment waits instead of removing the
    /// first one's temporary copies. The file stays once created: removing
    /// it would let a third process lock a new file while the second still
    /// holds the old one.
    public static let lockFileName = ".migration.lock"

    /// What the first attempt found in the target, kept for every later
    /// attempt until the migration finishes. Recorded before anything moves,
    /// because a resumed run cannot tell a copy it made from what was there
    /// before.
    struct Plan: Codable, Equatable {
        /// Items in both folders, with the name each is moved aside to.
        var movedAside: [String: String]
        /// Items only the target held. They are not legacy data and stay.
        var kept: [String]
    }

    /// Copies whatever `legacy` holds into `target`, unless that has been
    /// done already.
    ///
    /// A resumed run copies every item again, because until the migration
    /// finishes the app works on the legacy folder: a copy an interrupted run
    /// made may be out of date, and an item deleted from the legacy folder
    /// since is removed from the target rather than brought back.
    ///
    /// - Parameter copyStore: copies a SQLite store from its first argument
    ///   to a new file at its second, including the rows still in the
    ///   store's write-ahead log, and leaves no `-wal` or `-shm` file beside
    ///   the copy. The app passes `BerryStore.copyStore(from:to:)`.
    public static func runIfNeeded(
        legacy: URL, target: URL, copyStore: (URL, URL) throws -> Void
    ) throws -> Outcome {
        if legacy.standardizedFileURL.resolvingSymlinksInPath() == target.standardizedFileURL.resolvingSymlinksInPath() {
            return .sameFolder
        }
        let marker = target.appendingPathComponent(DataDirectory.migrationMarkerName)
        if FileManager.default.fileExists(atPath: marker.path) { return .alreadyMigrated }

        try createOwnerOnlyFolder(target)
        return try withExclusiveLock(target.appendingPathComponent(lockFileName)) {
            // Another instance may have finished while this one waited. Once
            // the marker exists, that instance may have the store open, so
            // nothing in the target is touched.
            if FileManager.default.fileExists(atPath: marker.path) { return .alreadyMigrated }
            return try migrate(legacy: legacy, target: target, marker: marker, copyStore: copyStore)
        }
    }

    private static func migrate(
        legacy: URL, target: URL, marker: URL, copyStore: (URL, URL) throws -> Void
    ) throws -> Outcome {
        let fileManager = FileManager.default
        let present = itemNames.filter { exists(legacy.appendingPathComponent($0)) }
        let inProgress = target.appendingPathComponent(inProgressMarkerName)

        var plan: Plan
        if exists(inProgress) {
            // Without the plan a resumed run cannot tell the target's own
            // items from the copies an earlier run made, and guessing could
            // delete the user's data. The marker is not written, so the app
            // stays on the legacy folder.
            guard let data = try? Data(contentsOf: inProgress),
                  let recorded = try? JSONDecoder().decode(Plan.self, from: data)
            else {
                log.fault("The data migration's plan cannot be read; the migration stops and the legacy folder stays in use")
                throw MigrationError.unreadablePlan
            }
            plan = recorded
        } else {
            if present.isEmpty {
                try finish(target: target, marker: marker, inProgress: inProgress)
                return .nothingToMigrate
            }
            var movedAside: [String: String] = [:]
            for name in present where itemExists(name, in: target) {
                movedAside[name] = asideName(for: name, in: target)
            }
            let kept = itemNames.filter { !present.contains($0) && itemExists($0, in: target) }
            plan = Plan(movedAside: movedAside, kept: kept)
            try record(plan, at: inProgress, in: target)
        }

        // An item the first run kept because only the target had it may have
        // been created in the legacy folder since, while the app worked
        // there. It is legacy data now, so the target's item is moved aside
        // like any other conflict.
        let nowInLegacy = plan.kept.filter { present.contains($0) }
        if !nowInLegacy.isEmpty {
            for name in nowInLegacy where itemExists(name, in: target) {
                plan.movedAside[name] = asideName(for: name, in: target)
            }
            plan.kept.removeAll { nowInLegacy.contains($0) }
            try record(plan, at: inProgress, in: target)
        }

        for name in itemNames {
            let destination = target.appendingPathComponent(name)
            let temporary = target.appendingPathComponent(temporaryName(for: name))
            let replaced = target.appendingPathComponent(".\(name).replaced")
            // Only this run's own copies live under these names.
            try removeItem(temporary)
            try removeItem(replaced)
            if plan.kept.contains(name) { continue }

            let aside = plan.movedAside[name].map { target.appendingPathComponent($0) }
            if let aside { try completeInterruptedMove(destination, to: aside) }
            // The target's own item, not yet moved aside by an attempt that
            // stopped part-way. The legacy item it conflicted with may be
            // gone since; then nothing replaces it and it stays.
            let ownItemStillInPlace = aside.map { !exists($0) } ?? false

            guard present.contains(name) else {
                if !ownItemStillInPlace { try removeItem(destination) }
                continue
            }
            if let aside, ownItemStillInPlace {
                try moveItem(destination, to: aside)
                log.notice("Moved the group container's \(name, privacy: .public) aside to \(aside.lastPathComponent, privacy: .public); the legacy copy replaces it")
            }

            let source = legacy.appendingPathComponent(name)
            do {
                if name == storeFileName {
                    try copyStore(source, temporary)
                } else {
                    try fileManager.copyItem(at: source, to: temporary)
                }
                try restrictToOwner(temporary)
                try syncTree(temporary)
                // A copy from an interrupted run is moved away rather than
                // renamed over, since a rename cannot replace a folder that
                // has contents. A crash in between leaves the item absent,
                // and the next run copies it again.
                try moveItem(destination, to: replaced)
                try fileManager.moveItem(at: temporary, to: destination)
                try removeItem(replaced)
            } catch {
                try? removeItem(temporary)
                throw error
            }
        }

        try finish(target: target, marker: marker, inProgress: inProgress)
        return .migrated(movedAside: itemNames.filter { name in
            plan.movedAside[name].map { itemExists($0, in: target) } ?? false
        })
    }

    /// Makes everything written so far durable, then writes the marker and
    /// makes that durable too. Each copied file has had `fsync`, which on
    /// macOS can leave its data in the drive's cache. One `F_FULLFSYNC` then
    /// "asks the drive to flush all buffered data to permanent storage"
    /// (fsync(2), macOS 27.2), the copies included, so a power loss cannot
    /// leave a marker that points at missing copies. A second one makes the
    /// marker itself durable.
    private static func finish(target: URL, marker: URL, inProgress: URL) throws {
        try sync(target, full: true)
        try writeOwnerOnly(Data(), to: marker)
        try sync(marker, full: false)
        try sync(target, full: true)
        try? FileManager.default.removeItem(at: inProgress)
    }

    /// Writes the plan and makes it durable before anything it describes
    /// moves: a resumed run relies on it to tell the target's own items
    /// from earlier copies.
    private static func record(_ plan: Plan, at url: URL, in target: URL) throws {
        try writeOwnerOnly(try JSONEncoder().encode(plan), to: url)
        try sync(url, full: false)
        try sync(target, full: true)
    }

    /// `moveItem` renames a store before its sidecar files. After a crash in
    /// between, the store sits under its aside name while its `-wal` and
    /// `-shm` are still beside the old name; they follow it here, before
    /// anything at the old name is replaced.
    private static func completeInterruptedMove(_ source: URL, to aside: URL) throws {
        guard exists(aside), !exists(source) else { return }
        for suffix in storeSidecarSuffixes {
            let from = URL(fileURLWithPath: source.path + suffix)
            let to = URL(fileURLWithPath: aside.path + suffix)
            if exists(from), !exists(to) { try FileManager.default.moveItem(at: from, to: to) }
        }
    }

    /// The name an item is copied under until it is complete. A leading dot
    /// keeps it out of the Finder.
    static func temporaryName(for name: String) -> String {
        ".\(name).migrating"
    }

    /// `.<name>.pre-migration`, or with a number added when that name is
    /// taken, so nothing already there is overwritten.
    private static func asideName(for name: String, in folder: URL) -> String {
        let base = ".\(name).pre-migration"
        var candidate = base
        var number = 2
        while itemExists(candidate, in: folder) {
            candidate = "\(base)-\(number)"
            number += 1
        }
        return candidate
    }

    /// Whether `url` exists, a dangling symbolic link included, which
    /// `fileExists` would miss.
    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    /// Whether the item, or for a store any of its sidecar files, exists.
    private static func itemExists(_ name: String, in folder: URL) -> Bool {
        let url = folder.appendingPathComponent(name)
        return ([""] + storeSidecarSuffixes).contains { exists(URL(fileURLWithPath: url.path + $0)) }
    }

    /// Moves an item and any SQLite sidecar files beside it.
    private static func moveItem(_ source: URL, to destination: URL) throws {
        for suffix in [""] + storeSidecarSuffixes {
            let from = URL(fileURLWithPath: source.path + suffix)
            if exists(from) {
                try FileManager.default.moveItem(at: from, to: URL(fileURLWithPath: destination.path + suffix))
            }
        }
    }

    /// Removes an item and any SQLite sidecar files beside it.
    private static func removeItem(_ url: URL) throws {
        for suffix in [""] + storeSidecarSuffixes {
            let path = url.path + suffix
            if exists(URL(fileURLWithPath: path)) {
                try FileManager.default.removeItem(atPath: path)
            }
        }
    }

    private static func createOwnerOnlyFolder(_ folder: URL) throws {
        guard !FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    private static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Runs `body` while holding an exclusive `flock` on `lockFile`, waiting
    /// for any other holder. The lock belongs to the open file, so it is
    /// released when the descriptor closes, also when the process dies.
    private static func withExclusiveLock<T>(_ lockFile: URL, _ body: () throws -> T) throws -> T {
        let descriptor = open(lockFile.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    /// `fsync` on one file or folder, and with `full`, `F_FULLFSYNC`, which
    /// also flushes the drive's cache for everything written before it. A
    /// file system without `F_FULLFSYNC` gets `fsync` alone.
    private static func sync(_ url: URL, full: Bool) throws {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        if full, fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        if fsync(descriptor) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// `fsync` on an item and, for a folder, everything inside it. The
    /// drive's cache is flushed once, before the marker is written.
    /// Symbolic links are skipped: opening one would sync its target.
    private static func syncTree(_ root: URL) throws {
        for path in try treePaths(root) {
            let type = try FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            if type != .typeSymbolicLink { try sync(URL(fileURLWithPath: path), full: false) }
        }
    }

    private static func treePaths(_ root: URL) throws -> [String] {
        var paths = [root.path]
        if let enumerator = FileManager.default.enumerator(atPath: root.path) {
            paths += enumerator.compactMap { ($0 as? String).map { root.appendingPathComponent($0).path } }
        }
        return paths
    }

    /// The legacy files were created with the default umask, readable by
    /// every user of the Mac, and a copy keeps that mode. The system creates
    /// the group container with mode 0700 (observed on macOS 27.2), and its
    /// contents are made owner-only too: the store, the license and the
    /// audit log are nobody else's to read. Symbolic links are left alone,
    /// since changing one's mode would change the file it points to.
    private static func restrictToOwner(_ root: URL) throws {
        let fileManager = FileManager.default
        for path in try treePaths(root) {
            let type = try fileManager.attributesOfItem(atPath: path)[.type] as? FileAttributeType
            switch type {
            case .typeDirectory?:
                try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            case .typeSymbolicLink?:
                continue
            default:
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }
}
