import Foundation

/// A file written out of sight that takes the place of `target` once it is
/// complete, so that a run that fails leaves what was there before.
///
/// It stands in the folder the system makes for an item that is to replace
/// another one, on the volume of `target`
/// (https://developer.apple.com/documentation/foundation/filemanager/searchpathdirectory/itemreplacementdirectory).
/// A sandboxed app has access to the file picked in the save panel but not
/// to the folder it is in, so the part cannot stand beside it, where
/// `PartialFile` writes. Tried on macOS 27.3 under `sandbox-exec` with a
/// profile that allows writing to that one file only: the part took the place
/// of an existing file and of a missing one, and a file beside it was refused.
public struct ReplacementFile {
    /// Open for writing, at the start of an empty file.
    public let handle: FileHandle
    private let target: URL
    private let folder: URL
    private var part: URL { folder.appendingPathComponent(target.lastPathComponent) }

    /// The caller defers `discard`.
    public init(for target: URL) throws {
        let files = FileManager.default
        self.target = target
        folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        let part = folder.appendingPathComponent(target.lastPathComponent)
        // Without anything written to it, it is still a file.
        files.createFile(atPath: part.path, contents: nil)
        do {
            handle = try FileHandle(forWritingTo: part)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    /// Closes the file and moves it to `target`.
    public func commit() throws {
        try handle.close()
        let files = FileManager.default
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: part)
        } else {
            try files.moveItem(at: part, to: target)
        }
    }

    /// Removes what was written and not moved. Changes nothing at `target`.
    public func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: folder)
    }
}
