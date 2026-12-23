import Foundation

/// Writes a file or a folder beside its place and moves it there once it is
/// complete, so that a run that fails leaves what was there before.
public enum PartialFile {
    /// `body` creates the item at the URL it is given. That name starts with a
    /// dot and has an extension of its own, so no list of backups shows it.
    public static func write<Output: Sendable>(
        to url: URL, _ body: (URL) async throws -> Output
    ) async throws -> Output {
        let files = FileManager.default
        let partial = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? files.removeItem(at: partial) }
        let result = try await body(partial)
        if files.fileExists(atPath: url.path) {
            _ = try files.replaceItemAt(url, withItemAt: partial)
        } else {
            try files.moveItem(at: partial, to: url)
        }
        return result
    }
}
