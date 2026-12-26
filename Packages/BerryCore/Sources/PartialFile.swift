import Foundation
import os

/// Writes a file or a folder beside its place and moves it there once it is
/// complete, so that a run that fails leaves what was there before.
public enum PartialFile {
    /// Another run writes to the same place, and the one done last would
    /// replace the other's result.
    public struct AlreadyBeingWritten: Error {}

    /// Its user may not write to the folder, or its disk is read-only.
    public struct FolderNotWritable: Error {
        public let folder: String
    }

    /// The places being written to. In lower case, since a volume usually
    /// takes "Shop.sql" and "shop.sql" for one name.
    private static let places = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    public static func isBeingWritten(_ url: URL) -> Bool {
        places.withLock { $0.contains(url.path.lowercased()) }
    }

    /// Whether `url` has an item. A link that leads nowhere is one as well:
    /// nothing can be moved to its place, though `fileExists` does not see it.
    public static func isTaken(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// `body` creates the item at the URL it is given. That name starts with a
    /// dot and has an extension of its own, so no list of backups shows it.
    /// `makingRoom` is asked when something is at `url` in the end. It returns
    /// where the new item goes: to `url`, or beside it when what is there may
    /// not go. What is at the place it returns is replaced.
    public static func write<Output: Sendable>(
        to url: URL, makingRoom: (@Sendable (URL) throws -> URL)? = nil, _ body: (URL) async throws -> Output
    ) async throws -> Output {
        let place = url.path.lowercased()
        guard places.withLock({ $0.insert(place).inserted }) else { throw AlreadyBeingWritten() }
        defer { places.withLock { _ = $0.remove(place) } }
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        removePartsOfDeadRuns(in: folder)
        let partial = folder.appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? files.removeItem(at: partial) }
        do {
            // Before anything is read for it. An error later on would name
            // the hidden part.
            try Data().write(to: partial)
            try files.removeItem(at: partial)
        } catch let error as CocoaError where error.code == .fileWriteNoPermission || error.code == .fileWriteVolumeReadOnly {
            throw FolderNotWritable(folder: folder.path)
        }
        let result = try await body(partial)
        // A stream that is read in a cancelled task ends early without an
        // error, so the part can look complete.
        try Task.checkCancellation()
        var target = url
        if let makingRoom, isTaken(url) { target = try makingRoom(url) }
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: partial)
        } else {
            // Of a link that leads nowhere only the link goes.
            if isTaken(target) { try files.removeItem(at: target) }
            try files.moveItem(at: partial, to: target)
        }
        return result
    }

    /// The app can be killed, or quit, while it writes. The part can also be
    /// one that another copy of the app is writing right now, so only what
    /// has not changed for a day goes.
    private static func removePartsOfDeadRuns(in folder: URL) {
        let files = FileManager.default
        let items = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items where item.pathExtension == "partial" {
            // Other programs have hidden parts of their own.
            let name = item.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("."), UUID(uuidString: String(name.dropFirst())) != nil else { continue }
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified < Date(timeIntervalSinceNow: -86400) { try? files.removeItem(at: item) }
        }
    }
}
