import BerryCore
import BerryTunnel
import Foundation

/// The person's own OpenSSH `known_hosts`, once they let BerryDB read it. It
/// is never written.
public enum SSHKnownHostsAccess {
    enum State: Equatable {
        case off
        case on(path: String, count: Int)
        /// The file was moved away, deleted or may not be read any more.
        case unreadable(path: String)
    }

    private static let pathKey = "berry.ssh.knownHostsPath", bookmarkKey = "berry.ssh.knownHostsBookmark"

    /// Has every SSH connection of the app look the file up. Called once at
    /// launch, also of one that opens no window.
    public static func install() { KnownHostsStore.readUserFile { read(.standard) } }

    /// `~/.ssh/known_hosts` in the real home folder. In a sandboxed app
    /// `NSHomeDirectory()` is the container
    /// (https://developer.apple.com/documentation/foundation/nshomedirectory()).
    static var usualFile: URL? {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true).appendingPathComponent(".ssh/known_hosts")
    }

    /// Uses `url`, which the person chose in an open panel.
    static func use(_ url: URL, in defaults: UserDefaults) throws {
        let bookmark = try FileBookmark.make(for: url)
        defaults.set(url.path, forKey: pathKey)
        defaults.set(bookmark, forKey: bookmarkKey)
    }

    static func stop(in defaults: UserDefaults) {
        defaults.removeObject(forKey: pathKey)
        defaults.removeObject(forKey: bookmarkKey)
    }

    static func state(in defaults: UserDefaults) -> State {
        guard let path = defaults.string(forKey: pathKey) else { return .off }
        return read(defaults).map { .on(path: path, count: $0.count) } ?? .unreadable(path: path)
    }

    /// The file as it is now, nil without access to it.
    static func read(_ defaults: UserDefaults) -> SSHUserKnownHosts? {
        guard let path = defaults.string(forKey: pathKey) else { return nil }
        let file: URL
        let access: AccessToken
        switch FileBookmark.access(bookmark: defaults.data(forKey: bookmarkKey), path: path) {
        case .ready(let url, let token):
            (file, access) = (url, token)
        case .refreshed(let url, let token, let bookmark):
            // `ssh-keygen -R` puts a new file in the place of the old one.
            defaults.set(url.path, forKey: pathKey)
            defaults.set(bookmark, forKey: bookmarkKey)
            (file, access) = (url, token)
        case .needsChoosing, nil:
            return nil
        }
        return withExtendedLifetime(access) {
            // A line that is not UTF-8 must not hide the others.
            (try? Data(contentsOf: file)).map { SSHUserKnownHosts(text: String(decoding: $0, as: UTF8.self)) }
        }
    }
}
