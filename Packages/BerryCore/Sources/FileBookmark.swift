import Foundation

/// Access to a file the user chose, kept across launches.
///
/// A sandboxed app can reopen a file the user picked only through a
/// security-scoped bookmark made while the pick was still valid:
/// https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/1417021-withsecurityscope
/// The bookmark also follows the file when it is renamed or moved, which a
/// stored path does not. Verified unsandboxed on macOS: creation, resolution
/// and the stale flag behave the same, so profiles can collect bookmarks
/// before the sandbox is switched on.
public struct FileBookmark {
    public struct Resolved: Sendable {
        public let url: URL
        /// True when the file moved or the bookmark data aged, so the caller
        /// should store a new bookmark made from `url`.
        public let isStale: Bool

        /// Starts access to the file. The access lasts as long as the returned
        /// token is alive.
        public func startAccess() -> AccessToken {
            AccessToken(url: url, started: url.startAccessingSecurityScopedResource())
        }
    }

    /// Compares through symlinks: the same file can resolve to
    /// `/private/var/...` while the stored path says `/var/...`, and treating
    /// that as a move would rewrite the profile on every connect.
    private static func isSameFile(_ url: URL, _ path: String?) -> Bool {
        guard let path else { return false }
        return url.resolvingSymlinksInPath().path == URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    public static func make(for url: URL) throws -> Data {
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    public static func resolve(_ data: Data) throws -> Resolved {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        return Resolved(url: url, isStale: isStale)
    }

    /// Opens the file a profile field refers to.
    ///
    /// With a bookmark, the bookmark decides where the file is, so a renamed
    /// file is followed. With only a path, a bookmark is made for it now:
    /// profiles saved before bookmarks existed move over the first time they
    /// connect. A path whose file is missing and has no bookmark is passed
    /// through unchanged, so the driver reports its own error for it.
    /// Returns nil when there is nothing to open.
    public static func access(bookmark: Data?, path: String?) -> FileAccessOutcome? {
        if let bookmark {
            guard let resolved = try? resolve(bookmark) else {
                return .needsChoosing(lastPath: path ?? "")
            }
            let token = resolved.startAccess()
            if resolved.isStale || !isSameFile(resolved.url, path) {
                // A bookmark made from the resolved URL after access started,
                // as a sandboxed app is allowed to do only then.
                guard let fresh = try? make(for: resolved.url) else {
                    return .ready(resolved.url, token)
                }
                return .refreshed(resolved.url, token, newBookmark: fresh)
            }
            return .ready(resolved.url, token)
        }
        guard let path else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let data = try? make(for: url) else {
            return .ready(url, AccessToken(url: url, started: false))
        }
        return .refreshed(url, AccessToken(url: url, started: false), newBookmark: data)
    }
}

/// Holds access to one file open. Start and stop calls are counted per
/// process, so each token stops only what it started:
/// https://developer.apple.com/documentation/foundation/nsurl/1417051-startaccessingsecurityscopedreso
public final class AccessToken: Sendable {
    private let url: URL
    private let started: Bool

    init(url: URL, started: Bool) {
        self.url = url
        self.started = started
    }

    deinit {
        if started { url.stopAccessingSecurityScopedResource() }
    }
}

public enum FileAccessOutcome {
    /// The stored bookmark and path still point at the same file.
    case ready(URL, AccessToken)
    /// The file is reachable, but the stored bookmark or path is out of
    /// date. The caller saves `newBookmark` and the URL's path.
    case refreshed(URL, AccessToken, newBookmark: Data)
    /// The file cannot be reached any more. The user has to choose it
    /// again.
    case needsChoosing(lastPath: String)
}
