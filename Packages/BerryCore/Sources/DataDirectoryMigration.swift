import BerryAppGroup
import Foundation

/// Copies the app's data from `Application Support/BerryDB` into the
/// application group container, once, before anything opens the store.
///
/// Nothing is removed from the legacy folder and none of its data changes,
/// so an older version opened after a downgrade still finds its data, as it
/// was at the time of the migration.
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
        /// The data was copied, except the items named in `kept`, which the
        /// target already held before the migration began and which were
        /// left as they were instead of being overwritten.
        case migrated(kept: [String])
    }

    public static let storeFileName = "store.sqlite"

    /// Everything the app keeps in its data folder. The MCP relay's socket
    /// and settings are not listed: they are in the group container already.
    static let itemNames = ["known_hosts", "license.blob", "mcp-audit.jsonl", "skills", "backups", storeFileName]

    /// Present while a migration is under way. It lists the items the target
    /// held before the first attempt. A resumed run keeps those and copies
    /// every other item again: until the migration finishes the app works on
    /// the legacy folder, so a copy an interrupted run made may be out of
    /// date.
    static let inProgressMarkerName = ".migrating-from-legacy"

    /// Copies whatever `legacy` holds into `target`, unless that has been
    /// done already.
    ///
    /// - Parameter copyStore: copies a SQLite store from its first argument
    ///   to a new file at its second, including the rows still in the
    ///   store's write-ahead log, and leaves no `-wal` or `-shm` file beside
    ///   the copy. The app passes `BerryStore.copyStore(from:to:)`.
    public static func runIfNeeded(
        legacy: URL, target: URL, copyStore: (URL, URL) throws -> Void
    ) throws -> Outcome {
        let fileManager = FileManager.default
        if legacy.standardizedFileURL.resolvingSymlinksInPath() == target.standardizedFileURL.resolvingSymlinksInPath() {
            return .sameFolder
        }
        let marker = target.appendingPathComponent(DataDirectory.migrationMarkerName)
        if fileManager.fileExists(atPath: marker.path) { return .alreadyMigrated }

        try createOwnerOnlyFolder(target)
        let present = itemNames.filter { fileManager.fileExists(atPath: legacy.appendingPathComponent($0).path) }
        let inProgress = target.appendingPathComponent(inProgressMarkerName)
        guard !present.isEmpty else {
            try writeOwnerOnly(Data(), to: marker)
            try? fileManager.removeItem(at: inProgress)
            return .nothingToMigrate
        }

        let kept: [String]
        if let recorded = try? String(contentsOf: inProgress, encoding: .utf8) {
            kept = recorded.split(separator: "\n").map(String.init)
        } else {
            kept = present.filter { fileManager.fileExists(atPath: target.appendingPathComponent($0).path) }
            try writeOwnerOnly(Data(kept.joined(separator: "\n").utf8), to: inProgress)
        }

        for name in present where !kept.contains(name) {
            let destination = target.appendingPathComponent(name)
            let source = legacy.appendingPathComponent(name)
            let temporary = target.appendingPathComponent(temporaryName(for: name))
            let replaced = target.appendingPathComponent(".\(name).replaced")
            try removeLeftover(temporary)
            try removeLeftover(replaced)
            do {
                if name == storeFileName {
                    try copyStore(source, temporary)
                } else {
                    try fileManager.copyItem(at: source, to: temporary)
                }
                try restrictToOwner(temporary)
                // A copy from an interrupted run is moved aside rather than
                // renamed over, since a rename cannot replace a folder that
                // has contents. A crash in between leaves the item absent,
                // and the next run copies it again.
                if (try? fileManager.attributesOfItem(atPath: destination.path)) != nil {
                    try fileManager.moveItem(at: destination, to: replaced)
                }
                try fileManager.moveItem(at: temporary, to: destination)
                try removeLeftover(replaced)
            } catch {
                try? removeLeftover(temporary)
                throw error
            }
        }

        try writeOwnerOnly(Data(), to: marker)
        try? fileManager.removeItem(at: inProgress)
        return .migrated(kept: kept)
    }

    /// The name an item is copied under until it is complete. A leading dot
    /// keeps it out of the Finder.
    static func temporaryName(for name: String) -> String {
        ".\(name).migrating"
    }

    /// Removes a temporary copy an earlier, interrupted run left, with any
    /// SQLite sidecar files beside it.
    private static func removeLeftover(_ temporary: URL) throws {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let path = temporary.path + suffix
            // `fileExists` follows symbolic links; a dangling one is a
            // leftover too.
            if (try? FileManager.default.attributesOfItem(atPath: path)) != nil {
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

    /// The legacy files were created with the default umask, readable by
    /// every user of the Mac, and a copy keeps that mode. The system creates
    /// the group container with mode 0700 (observed on macOS 27.2), and its
    /// contents are made owner-only too: the store, the license and the audit log are nobody
    /// else's to read. Symbolic links are left alone, since changing one's
    /// mode would change the file it points to.
    private static func restrictToOwner(_ root: URL) throws {
        let fileManager = FileManager.default
        var paths = [root.path]
        if let enumerator = fileManager.enumerator(atPath: root.path) {
            paths += enumerator.compactMap { ($0 as? String).map { root.appendingPathComponent($0).path } }
        }
        for path in paths {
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
