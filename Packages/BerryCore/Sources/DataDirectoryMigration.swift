import BerryAppGroup
import Darwin
import Foundation
import os
import SQLite3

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
                try copyCompleteItem(name, from: source, to: temporary, copyStore: copyStore)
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

    // MARK: - Import from a folder the user chose

    public enum ImportError: Error, Equatable {
        /// The chosen folder has no `store.sqlite`, so it is not a BerryDB
        /// data folder.
        case noStore
        /// The chosen folder is the target itself.
        case sameFolder
        /// `.importing-from-earlier-version` exists but cannot be read.
        case unreadablePlan
        /// SQLite's `quick_check` did not answer `ok` for the copied store.
        case damagedStore
    }

    /// Present from the moment every item of an import has been copied into
    /// the target until the last one is renamed into place; holds an
    /// `ImportPlan`.
    static let importInProgressMarkerName = ".importing-from-earlier-version"

    /// What an import replaces, recorded once every copy is complete and
    /// before anything in the target moves.
    struct ImportPlan: Codable, Equatable {
        /// Items the target held, with the name each is moved aside to.
        var movedAside: [String: String]
        /// Items copied from the chosen folder.
        var imported: [String]
    }

    static func importTemporaryName(for name: String) -> String {
        ".\(name).importing"
    }

    /// The byte copy of the chosen folder's store and its write-ahead log
    /// that `copyStore` reads from.
    private static let storeSnapshotName = ".store.sqlite.import-source"

    /// Copies a BerryDB data folder the user chose into `target`, which the
    /// app already uses, replacing the items it holds there.
    ///
    /// A sandboxed build reaches the folder an unsandboxed version left in
    /// the home folder only through an open panel, so this runs when macOS
    /// did not move that folder into the container and `runIfNeeded` found
    /// nothing. It must run before anything opens the store.
    ///
    /// Unlike the migration, the app works on `target` between attempts, so
    /// nothing there moves until every item has been copied under a
    /// temporary name. A failed copy leaves the target as it was. The plan
    /// is then recorded, and `resumeImportIfNeeded` finishes the renames
    /// from the copies alone if this run stops part-way. Items the target
    /// holds that the chosen folder lacks stay, as the migration does.
    ///
    /// Nothing in `source` is written, renamed or removed. The store is not
    /// opened there: when the last connection to a WAL-mode store closes,
    /// SQLite checkpoints the log into the main file and deletes it
    /// (https://www.sqlite.org/wal.html), so the store and its log are first
    /// copied byte for byte into the target, and `copyStore` reads that
    /// copy.
    ///
    /// - Parameter checkStore: throws if the copied store is damaged, before
    ///   anything in the target moves. The app passes `quickCheck`.
    /// - Returns: the items that were in the target, each now renamed to
    ///   `.<name>.pre-import`.
    public static func importFolder(
        _ source: URL, into target: URL, checkStore: (URL) throws -> Void, copyStore: (URL, URL) throws -> Void
    ) throws -> [String] {
        try withImportLock(in: target) {
            try importFolderLocked(source, into: target, checkStore: checkStore, copyStore: copyStore)
        }
    }

    /// Runs `body` holding the lock the migration and every import take, so
    /// that a second instance of the app launched meanwhile waits for an
    /// import to finish before it goes on to open the store.
    public static func withImportLock<T>(in target: URL, _ body: () throws -> T) throws -> T {
        try createOwnerOnlyFolder(target)
        return try withExclusiveLock(target.appendingPathComponent(lockFileName), body)
    }

    /// `importFolder` for a caller that holds the lock already. `flock`
    /// locks belong to an open file, so taking it again on a second
    /// descriptor in the same process would wait forever.
    static func importFolderLocked(
        _ source: URL, into target: URL, checkStore: (URL) throws -> Void, copyStore: (URL, URL) throws -> Void
    ) throws -> [String] {
        if source.standardizedFileURL.resolvingSymlinksInPath() == target.standardizedFileURL.resolvingSymlinksInPath() {
            throw ImportError.sameFolder
        }
        guard exists(source.appendingPathComponent(storeFileName)) else { throw ImportError.noStore }
        // An earlier import that stopped part-way is finished first; its
        // copies are complete and a new set would only replace them.
        if let movedAside = try finishImport(in: target) { return movedAside }
        return try importItems(from: source, into: target, checkStore: checkStore, copyStore: copyStore)
    }

    /// Runs SQLite's `quick_check` on a store and throws unless it answers
    /// `ok`. A byte copy of a store and its log taken while another process
    /// wrote to them can pair a main file and a log from different moments;
    /// the check catches the damage that leaves in the database structure
    /// (https://www.sqlite.org/pragma.html#pragma_quick_check).
    ///
    /// The store is opened read-write with `query_only`, because the system
    /// SQLite refuses a read-only open of a WAL-mode file that has no `-shm`
    /// beside it (observed on macOS 27.2, see `BerryStore.copyStore`). The
    /// system SQLite also keeps a WAL store's `-wal` and `-shm` after the
    /// last connection closes (observed on macOS 27.2); turning
    /// `SQLITE_FCNTL_PERSIST_WAL` off for this connection makes the close
    /// remove them, so the copy is renamed into place without sidecars
    /// (https://www.sqlite.org/c3ref/c_fcntl_begin_atomic_write.html#sqlitefcntlpersistwal).
    public static func quickCheck(_ store: URL) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, "PRAGMA query_only = 1", nil, nil, nil) == SQLITE_OK
        else { throw ImportError.damagedStore }
        var keepLog: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &keepLog)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let answer = sqlite3_column_text(statement, 0),
              String(cString: answer) == "ok"
        else { throw ImportError.damagedStore }
    }

    /// Removes the copies of an import that stopped before its plan was
    /// recorded. They belong to no plan, so nothing would use them, and a
    /// copy of the backups folder can be large. Copies a plan lists are
    /// kept: they are all that can finish it. Call with the lock held.
    static func removeImportLeftovers(in target: URL) {
        guard !exists(target.appendingPathComponent(importInProgressMarkerName)) else { return }
        for name in itemNames { try? removeItem(target.appendingPathComponent(importTemporaryName(for: name))) }
        try? removeItem(target.appendingPathComponent(storeSnapshotName))
    }

    /// Finishes an import that stopped after its plan was recorded. Returns
    /// nil when none is under way. Cheap enough to call on every launch:
    /// one file lookup.
    public static func resumeImportIfNeeded(in target: URL) throws -> [String]? {
        guard exists(target.appendingPathComponent(importInProgressMarkerName)) else { return nil }
        return try withExclusiveLock(target.appendingPathComponent(lockFileName)) {
            try finishImport(in: target)
        }
    }

    private static func importItems(
        from source: URL, into target: URL, checkStore: (URL) throws -> Void, copyStore: (URL, URL) throws -> Void
    ) throws -> [String] {
        let snapshot = target.appendingPathComponent(storeSnapshotName)
        // Copies a crash left behind belong to no plan.
        for name in itemNames { try removeItem(target.appendingPathComponent(importTemporaryName(for: name))) }
        try removeItem(snapshot)

        let present = itemNames.filter { exists(source.appendingPathComponent($0)) }
        do {
            for name in present {
                let temporary = target.appendingPathComponent(importTemporaryName(for: name))
                var from = source.appendingPathComponent(name)
                if name == storeFileName {
                    try copyStoreFiles(from, to: snapshot)
                    from = snapshot
                }
                try copyCompleteItem(name, from: from, to: temporary, copyStore: copyStore)
                if name == storeFileName { try checkStore(temporary) }
            }
            try removeItem(snapshot)
        } catch {
            for name in present { try? removeItem(target.appendingPathComponent(importTemporaryName(for: name))) }
            try? removeItem(snapshot)
            throw error
        }

        var movedAside: [String: String] = [:]
        for name in present where itemExists(name, in: target) {
            movedAside[name] = asideName(for: name, in: target, suffix: "pre-import")
        }
        try record(ImportPlan(movedAside: movedAside, imported: present),
                   at: target.appendingPathComponent(importInProgressMarkerName), in: target)
        return try finishImport(in: target) ?? []
    }

    /// The store file and its write-ahead log, byte for byte. The `-shm`
    /// index is left out: it describes the log as one process last saw it,
    /// and SQLite rebuilds it from the log when it is missing
    /// (https://www.sqlite.org/walformat.html).
    private static func copyStoreFiles(_ store: URL, to destination: URL) throws {
        for suffix in ["", "-wal"] {
            let from = URL(fileURLWithPath: store.path + suffix)
            if exists(from) {
                try FileManager.default.copyItem(at: from, to: URL(fileURLWithPath: destination.path + suffix))
            }
        }
    }

    /// Renames every copy the plan lists into place, moving what is there
    /// aside first, then removes the plan. Call with the lock held.
    static func finishImport(in target: URL) throws -> [String]? {
        let planURL = target.appendingPathComponent(importInProgressMarkerName)
        guard exists(planURL) else { return nil }
        guard let data = try? Data(contentsOf: planURL),
              let plan = try? JSONDecoder().decode(ImportPlan.self, from: data)
        else {
            log.fault("The data import's plan cannot be read; the import stops and the current data stays in use")
            throw ImportError.unreadablePlan
        }

        do {
            try renameIntoPlace(plan, in: target)
        } catch {
            // A rename that failed after a store moved aside but before its
            // log followed would leave the log beside the store's old name,
            // where the store this launch creates would replay it. The logs
            // follow their stores now rather than at the next launch.
            for (name, aside) in plan.movedAside {
                try? completeInterruptedMove(target.appendingPathComponent(name), to: target.appendingPathComponent(aside))
            }
            throw error
        }

        try sync(target, full: true)
        let marker = target.appendingPathComponent(DataDirectory.migrationMarkerName)
        if !exists(marker) {
            try writeOwnerOnly(Data(), to: marker)
            try sync(target, full: true)
        }
        try FileManager.default.removeItem(at: planURL)
        try sync(target, full: true)
        return itemNames.filter { plan.movedAside[$0] != nil }
    }

    private static func renameIntoPlace(_ plan: ImportPlan, in target: URL) throws {
        for name in plan.imported {
            let destination = target.appendingPathComponent(name)
            let temporary = target.appendingPathComponent(importTemporaryName(for: name))
            // Without a copy the item was renamed into place already.
            guard exists(temporary) else { continue }
            if let planned = plan.movedAside[name] {
                try completeInterruptedMove(destination, to: target.appendingPathComponent(planned))
            }
            if itemExists(name, in: target) {
                // An item at the destination while its copy is still waiting
                // is the target's own: either the one the plan names, or one
                // the app created after an attempt to finish failed. Neither
                // is deleted.
                var aside = plan.movedAside[name] ?? asideName(for: name, in: target, suffix: "pre-import")
                if itemExists(aside, in: target) { aside = asideName(for: name, in: target, suffix: "pre-import") }
                try moveItem(destination, to: target.appendingPathComponent(aside))
                log.notice("Moved the group container's \(name, privacy: .public) aside to \(aside, privacy: .public); the imported copy replaces it")
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    /// Copies one item to `temporary`, owner-only and synced, ready to be
    /// renamed into place.
    private static func copyCompleteItem(
        _ name: String, from source: URL, to temporary: URL, copyStore: (URL, URL) throws -> Void
    ) throws {
        if name == storeFileName {
            try copyStore(source, temporary)
        } else {
            try FileManager.default.copyItem(at: source, to: temporary)
        }
        try restrictToOwner(temporary)
        try syncTree(temporary)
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
    private static func record(_ plan: some Encodable, at url: URL, in target: URL) throws {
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

    /// `.<name>.<suffix>`, `pre-migration` unless given, or with a number
    /// added when that name is taken, so nothing already there is
    /// overwritten.
    private static func asideName(for name: String, in folder: URL, suffix: String = "pre-migration") -> String {
        let base = ".\(name).\(suffix)"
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
