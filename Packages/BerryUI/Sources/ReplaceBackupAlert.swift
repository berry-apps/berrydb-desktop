import AppKit
import os

/// Asks before a new backup takes the place of an earlier one.
@MainActor
enum ReplaceBackupAlert {
    /// Whether a backup may be written to `url`, which needs no question
    /// where there is none yet. Throws where something else is. The earlier
    /// one is opened off the main thread, since it can have to be downloaded,
    /// which `progress` says.
    static func mayWrite(
        to url: URL, progress: BackupProgress? = nil, ask: @MainActor (String) async -> Bool = ReplaceBackupAlert.ask(about:),
        isBackup: @escaping @Sendable (URL) -> Bool = BackupsFolder.isBackup
    ) async throws -> Bool {
        let name = url.lastPathComponent
        if BackupsFolder.needsDownload(url) { progress?.label = L("Downloading “\(name)”, which is not on this Mac…") }
        let isOurs = await Task.detached(priority: .userInitiated) { () -> Bool? in
            FileManager.default.fileExists(atPath: url.path) ? isBackup(url) : nil
        }.value
        progress?.label = nil
        // Cancel was pressed meanwhile.
        try Task.checkCancellation()
        if isOurs == nil { return true }
        guard isOurs == true else { throw NotABackup(name: name) }
        return await ask(name)
    }

    static func ask(about name: String) async -> Bool {
        let alert = make(for: name)
        guard let window = NSApp.keyWindow else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    static func make(for name: String, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(name)” already exists. Replace it?", bundle: bundle)
        alert.informativeText = String(
            localized: "The earlier backup stays until the new one is complete, and is then moved to the Trash. On a disk without a Trash it is deleted.", bundle: bundle
        )
        let replace = alert.addButton(withTitle: String(localized: "Replace", bundle: bundle))
        replace.keyEquivalent = ""
        replace.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle))
        cancel.keyEquivalent = "\r"
        alert.answerEscape(with: cancel)
        return alert
    }
}

/// Where a new backup goes, and the earlier one that may go for it.
///
/// Hours can pass until the new one is complete. Another Mac or another copy
/// of the app can have saved one to a shared folder by then, so only what was
/// there at the start, which a person was asked about, is replaced.
final class BackupPlace: Sendable {
    private struct Stamp: Equatable, Sendable {
        let modified: Date?
        let size: Int64?
    }

    private let earlier: Stamp?
    private let toTrash: @Sendable (URL) throws -> URL?
    private let other = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// Make it before the question, so that a change during it counts.
    init(_ url: URL, toTrash: @escaping @Sendable (URL) throws -> URL? = { try BackupsFolder.moveToTrash($0) }) {
        earlier = Self.stamp(of: url)
        self.toTrash = toTrash
    }

    /// Where the backup is when it did not get the place it was to have.
    var savedInstead: URL? { other.withLock { $0 } }

    /// See `PartialFile.write`. A backup that the Trash does not take stays
    /// and is replaced.
    func makeRoom(at url: URL) -> URL {
        if let earlier, Self.stamp(of: url) == earlier {
            _ = try? toTrash(url)
            return url
        }
        let free = BackupsFolder.freePlace(beside: url)
        other.withLock { $0 = free }
        return free
    }

    /// Of a bundle that of its manifest, since the date of a folder does not
    /// follow the files in it.
    private static func stamp(of url: URL) -> Stamp? {
        let file = url.hasDirectoryPath ? url.appendingPathComponent("manifest.json") : url
        guard let found = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
        return Stamp(modified: found[.modificationDate] as? Date, size: (found[.size] as? NSNumber)?.int64Value)
    }
}

/// A file or a folder of the user is where a backup was to go.
struct NotABackup: LocalizedError {
    let name: String
    var errorDescription: String? { L("“\(name)” is already there and is not a backup of BerryDB, so it stays. Choose another name.") }
}
