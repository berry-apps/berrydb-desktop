import BerryAppGroup
import BerryCore
import Foundation
import Observation

/// Observable progress for a backup/restore run. `@MainActor`
/// makes it Sendable, so a `@Sendable` progress callback running off the main
/// actor can hand values back via `Task { @MainActor in … }` without a data race.
@MainActor
@Observable
final class BackupProgress {
    var fraction: Double?
    var label: String?

    func reset() { fraction = 0; label = nil }
    func clear() { fraction = nil; label = nil }
    func update(done: Int, total: Int, label: String) {
        fraction = total > 0 ? Double(done) / Double(total) : nil
        self.label = label.isEmpty ? nil : label
    }
}

/// One backup on disk — a `.sql` dump (SQL connections) or a bundle directory
/// with a `manifest.json` (Mongo/Qdrant). Listed by the Backup manager tab.
public struct BackupFile: Identifiable, Hashable, Sendable {
    public let url: URL
    public let modified: Date
    /// A bundle directory (Mongo/Qdrant) rather than a single `.sql` file.
    public let isBundle: Bool
    public var id: String { url.path }
    public var name: String { url.lastPathComponent }
}

/// The per-connection backups directory: a stable location in the app's
/// data folder so the Backup manager can list past backups instead of the
/// user hunting for loose files.
enum BackupsFolder {
    static func directory(forKey key: String) -> URL {
        let dir = DataDirectory.current().appendingPathComponent("backups/\(sanitize(key))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Where a backup called `name` goes. The name is free text, so a `/` or a
    /// `..` in it would otherwise point outside the backups folder.
    static func url(for name: String, isBundle: Bool, in directory: URL) -> URL {
        let file = safeFileComponent(name.trimmingCharacters(in: .whitespaces))
        return directory.appendingPathComponent(isBundle ? file : "\(file).sql", isDirectory: isBundle)
    }

    /// `name`, or when a backup has it already, `name` with the first number
    /// that is free: "shop", "shop 2", "shop 3".
    static func freeName(_ name: String, isBundle: Bool, in directory: URL) -> String {
        var free = name
        var number = 2
        while isTaken(url(for: free, isBundle: isBundle, in: directory)) {
            free = "\(name) \(number)"
            number += 1
        }
        return free
    }

    private static func isTaken(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || PartialFile.isBeingWritten(url)
    }

    /// Backups in `directory`, newest first. A directory counts only when it
    /// holds a `manifest.json` (our bundle marker); files only when `.sql`.
    static func list(in directory: URL) -> [BackupFile] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return items.compactMap { url -> BackupFile? in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory ?? false
            if isDir {
                guard fm.fileExists(atPath: url.appendingPathComponent("manifest.json").path) else { return nil }
            } else {
                guard url.pathExtension.lowercased() == "sql" else { return nil }
            }
            return BackupFile(url: url, modified: values?.contentModificationDate ?? .distantPast, isBundle: isDir)
        }
        .sorted { $0.modified > $1.modified }
    }

    /// A backup can be the only copy of its rows, so it is not removed at
    /// once: the Trash keeps it until a person empties it. Where the Trash
    /// does not take it, as on a volume that has none, it is removed only
    /// when `isConfirmed`, which is the answer of a person to a question
    /// that names the file.
    static func delete(
        _ file: BackupFile, isConfirmed: Bool = false, toTrash: (URL) throws -> URL? = BackupsFolder.moveToTrash
    ) throws -> BackupDeletion {
        if isConfirmed {
            try FileManager.default.removeItem(at: file.url)
            return .removed
        }
        do {
            _ = try toTrash(file.url)
            return .inTrash
        } catch {
            return .refused(reason: error.localizedDescription)
        }
    }

    /// - Returns: where the file is in the Trash.
    static func moveToTrash(_ file: URL) throws -> URL? {
        var place: NSURL?
        try FileManager.default.trashItem(at: file, resultingItemURL: &place)
        return place as URL?
    }

    /// The key falls back to the connection's display name, which is free
    /// text. The allowlist keeps `.`, so "." or ".." alone would name the
    /// backups folder itself or the data folder; those map to "default" like
    /// an empty key. Every other key keeps its existing mapping, so folders
    /// created by earlier versions are still found.
    static func sanitize(_ key: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = key.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let string = String(cleaned)
        return ["", ".", ".."].contains(string) ? "default" : string
    }
}

/// What Delete did with a backup.
enum BackupDeletion: Equatable {
    case inTrash
    case removed
    /// The Trash did not take the file, for this reason. It is where it was.
    case refused(reason: String)
}
