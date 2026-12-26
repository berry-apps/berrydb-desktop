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

/// One backup on disk — a `.sql` or `.sql.gz` dump (SQL connections) or a
/// bundle directory with a `manifest.json` (Mongo/Qdrant/Elasticsearch).
/// Listed by the Backup manager tab.
public struct BackupFile: Identifiable, Hashable, Sendable {
    public let url: URL
    public internal(set) var modified: Date
    /// A bundle directory (Mongo/Qdrant) rather than a single `.sql` file.
    public let isBundle: Bool
    /// In bytes, with all files of a bundle.
    var size: Int64 = 0
    var details = BackupDetails()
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
    static func url(for name: String, isBundle: Bool, isCompressed: Bool = false, in directory: URL) -> URL {
        let file = safeFileComponent(name.trimmingCharacters(in: .whitespaces))
        let type = isBundle ? "" : isCompressed ? ".sql.gz" : ".sql"
        return directory.appendingPathComponent(file + type, isDirectory: isBundle)
    }

    /// The database, or the connection where there is none, with the day and
    /// the time: "shop 2026-12-26 18.05".
    static func proposedName(_ database: String?, connection: String, at date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        // A Mac shows a `:` in a name as a `/`.
        format.dateFormat = "yyyy-MM-dd HH.mm"
        return "\(database ?? connection) \(format.string(from: date))"
    }

    /// `name`, or when a backup has it already, `name` with the first number
    /// that is free: "shop", "shop 2", "shop 3".
    static func freeName(_ name: String, isBundle: Bool, in directory: URL) -> String {
        var free = name
        var number = 2
        while isTaken(url(for: free, isBundle: isBundle, in: directory))
            || isTaken(url(for: free, isBundle: isBundle, isCompressed: true, in: directory)) {
            free = "\(name) \(number)"
            number += 1
        }
        return free
    }

    /// The first free place beside `url`, which `url(for:)` made.
    static func freePlace(beside url: URL) -> URL {
        let file = url.lastPathComponent, isBundle = url.hasDirectoryPath
        let isCompressed = !isBundle && file.hasSuffix(".sql.gz")
        let type = isBundle ? "" : isCompressed ? ".sql.gz" : ".sql"
        let folder = url.deletingLastPathComponent()
        let name = freeName(String(file.dropLast(type.count)), isBundle: isBundle, in: folder)
        return Self.url(for: name, isBundle: isBundle, isCompressed: isCompressed, in: folder)
    }

    private static func isTaken(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || PartialFile.isBeingWritten(url)
    }

    /// Backups in `directory`, newest first. A directory counts only when it
    /// holds a `manifest.json` (our bundle marker); files only when `.sql` or
    /// `.sql.gz`. A folder that a person chose can hold other scripts, so with
    /// `onlyRecognized` a file has to say that it is a backup of this app.
    static func list(
        in directory: URL, onlyRecognized: Bool = false, isDownloaded: (URL) -> Bool = BackupsFolder.isDownloaded
    ) -> [BackupFile] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .fileSizeKey]
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        return items.compactMap { url -> BackupFile? in
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDir = values?.isDirectory ?? false
            var file = BackupFile(url: url, modified: values?.contentModificationDate ?? .distantPast, isBundle: isDir)
            if isDir {
                let manifest = url.appendingPathComponent("manifest.json")
                guard fm.fileExists(atPath: manifest.path) else { return nil }
                guard isDownloaded(manifest) else {
                    let list = url.appendingPathComponent(DataSourceBackupService.checksumFile)
                    if onlyRecognized, !fm.fileExists(atPath: list.path) { return nil }
                    file.details.state = .notDownloaded
                    return file
                }
                let details = DataSourceBackupService.details(of: url)
                if onlyRecognized, details == nil { return nil }
                file.details = details ?? BackupDetails()
                let parts = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? []
                for part in parts {
                    let values = try? part.resourceValues(forKeys: Set(keys))
                    file.size += Int64(values?.fileSize ?? 0)
                    file.modified = max(file.modified, values?.contentModificationDate ?? .distantPast)
                }
            } else {
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix(".sql") || name.hasSuffix(".sql.gz") else { return nil }
                file.size = Int64(values?.fileSize ?? 0)
                guard isDownloaded(url) else {
                    file.details.state = .notDownloaded
                    return file
                }
                let info = BackupFileInfo(of: url)
                if onlyRecognized, info?.header == nil { return nil }
                file.details = info.map(BackupDetails.init) ?? BackupDetails()
            }
            return file
        }
        .sorted { $0.modified > $1.modified }
    }

    /// False for a file of iCloud Drive or of a service like it that is not on
    /// this Mac. To open one waits until it is downloaded
    /// (https://developer.apple.com/documentation/technotes/tn3150-getting-ready-for-data-less-files).
    static func isDownloaded(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return true }
        return info.st_flags & UInt32(SF_DATALESS) == 0
    }

    /// Whether to open the backup at `url` waits for a download. Of a bundle,
    /// that is its manifest.
    static func needsDownload(_ url: URL) -> Bool {
        !isDownloaded(url) || !isDownloaded(url.appendingPathComponent("manifest.json"))
    }

    /// A backup can be the only copy of its rows, so it is not removed at
    /// once: the Trash keeps it until a person empties it. When the Trash
    /// does not take it, it is removed only when `isConfirmed`, which is the
    /// answer of a person to a question that names the file.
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

    /// Whether this app made what is at `url`, so that a new backup may take
    /// its place.
    static func isBackup(_ url: URL) -> Bool {
        let isFolder: Bool = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isFolder || url.hasDirectoryPath { return DataSourceBackupService.details(of: url) != nil }
        return BackupFileHeader.of(url) != nil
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
