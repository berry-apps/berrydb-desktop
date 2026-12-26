import Foundation

/// Access to a file the user chose, kept across launches.
///
/// A sandboxed app can reopen a file the user picked only through a
/// security-scoped bookmark made while the pick was still valid:
/// https://developer.apple.com/documentation/foundation/nsurl/bookmarkcreationoptions/1417021-withsecurityscope
/// The bookmark also follows the file when it is renamed or moved, which a
/// stored path does not. What was verified: on macOS 27.2.1 in an unsandboxed
/// build, bookmark creation, resolution and the stale flag after a rename
/// work (see FileBookmarkTests). Nothing here was run inside the App Sandbox,
/// so the sandbox grant itself rests on Apple's documentation. Collecting
/// bookmarks while unsandboxed is what lets existing profiles keep working
/// once it is on.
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
        // `.withoutUI` makes a bookmark to an unmounted network volume fail at
        // once instead of blocking the caller on a mount prompt. A stale
        // result still resolves, and the documentation says to store a new
        // bookmark then:
        // https://developer.apple.com/documentation/foundation/url/init(resolvingbookmarkdata:options:relativeto:bookmarkdataisstale:)
        let url = try URL(
            resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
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
                // Unreadable bookmark data says nothing about the file. If the
                // stored path still opens, make a new bookmark from it.
                if let path, let data = try? make(for: URL(fileURLWithPath: path)) {
                    let url = URL(fileURLWithPath: path)
                    return .refreshed(url, AccessToken(url: url, started: false), newBookmark: data)
                }
                return .needsChoosing(lastPath: path ?? "")
            }
            let token = resolved.startAccess()
            if resolved.isStale || !isSameFile(resolved.url, path) {
                // Made after access started: a sandboxed app may create a
                // bookmark for a scoped URL only while it has access:
                // https://developer.apple.com/documentation/security/app_sandbox/accessing_files_from_the_macos_app_sandbox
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
