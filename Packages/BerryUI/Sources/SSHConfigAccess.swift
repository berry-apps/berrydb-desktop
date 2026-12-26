import AppKit
import BerryAppGroup
import BerryCore
import BerryStore
import BerryTunnel
import os

/// The person's OpenSSH configuration, `~/.ssh/config` and what it includes.
/// It is never written.
///
/// A sandboxed app reads it, and the key files it names, only in a folder the
/// person chose. That access is held until the app quits: a tunnel reads both
/// again whenever it signs in.
public enum SSHConfigAccess {
    private static let pathKey = "berry.ssh.folderPath", bookmarkKey = "berry.ssh.folderBookmark"
    private static let held = OSAllocatedUnfairLock<AccessToken?>(initialState: nil)

    /// Has every tunnel of the app find the files. Called once at launch.
    public static func install() { SSHConfigFiles.read { try files() } }

    static var folder: URL { URL(fileURLWithPath: SSHConfigFiles.standard.folder, isDirectory: true) }

    /// Whether the person let a sandboxed app into the folder.
    static func isAllowed(in defaults: UserDefaults = .standard) -> Bool { defaults.data(forKey: bookmarkKey) != nil }

    /// Throws where the app may not read them yet.
    static func files(
        in defaults: UserDefaults = .standard, isSandboxed: Bool = AppGroup.isSandboxed()
    ) throws -> SSHConfigFiles {
        guard isSandboxed, !openFolder(in: defaults) else { return .standard }
        throw SSHConfigProblem(
            message: "BerryDB may not read \(folder.path). Choose that folder in the SSH tab of the connection",
            unreadable: folder.path)
    }

    private static func openFolder(in defaults: UserDefaults) -> Bool {
        held.withLockUnchecked { token in
            if token != nil { return true }
            guard let bookmark = defaults.data(forKey: bookmarkKey) else { return false }
            switch FileBookmark.access(bookmark: bookmark, path: defaults.string(forKey: pathKey)) {
            case .ready(_, let opened):
                token = opened
            case .refreshed(let url, let opened, let bookmark):
                defaults.set(url.path, forKey: pathKey)
                defaults.set(bookmark, forKey: bookmarkKey)
                token = opened
            case .needsChoosing, nil:
                return false
            }
            return true
        }
    }

    /// Uses `url`, which the person chose in an open panel. False for another
    /// folder than the one ssh reads.
    static func use(_ url: URL, in defaults: UserDefaults = .standard) throws -> Bool {
        guard url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else { return false }
        let bookmark = try FileBookmark.make(for: url)
        defaults.set(url.path, forKey: pathKey)
        defaults.set(bookmark, forKey: bookmarkKey)
        return true
    }

    static func stop(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: pathKey)
        defaults.removeObject(forKey: bookmarkKey)
        held.withLock { $0 = nil }
    }

    /// Asks for the folder in an open panel. Returns what kept it from being
    /// used, nil when it is or when the person cancelled.
    @MainActor
    static func choose() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        panel.directoryURL = folder
        panel.message = L("Choose the folder \(folder.path). BerryDB reads the SSH config file and the keys in it, and changes nothing.")
        panel.prompt = L("Allow")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return try use(url) ? nil : L("ssh does not read its config file from \(url.path). Choose \(folder.path).")
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Before connecting

    /// What a linked connection needs and BerryDB cannot open, so that the
    /// person can choose it.
    enum Missing: Equatable {
        case folder(String)
        case key(String)

        func message(for profile: ConnectionProfile) -> String {
            switch self {
            case .folder(let path):
                L("This connection uses a host of your SSH config file. BerryDB needs permission to read the folder \(path).")
            case .key(let path):
                L("BerryDB cannot read the key \(path), which your SSH config file names for “\(profile.sshConfigHost ?? "")”. Choose a key for this connection, or correct the file.")
            }
        }
    }

    static func missing(
        for profile: ConnectionProfile, readable: () throws -> SSHConfigFiles = { try SSHConfigAccess.files() }
    ) -> Missing? {
        guard profile.sshEnabled, let name = profile.sshConfigHost else { return nil }
        guard let configuration = try? readable() else { return .folder(folder.path) }
        // Any other problem with the files is told by the tunnel.
        guard profile.sshKeyPath == nil, profile.sshAgentKey == nil,
              let found = try? configuration.route(to: name, typed: SSHConfigTyped(profile)),
              let key = found.server.keyPath, Darwin.access(key, R_OK) != 0
        else { return nil }
        return .key(key)
    }
}

/// The values of a linked connection that count in place of the file's.
struct SSHConfigTyped: Equatable {
    var host = ""
    var port = 0
    var username = ""
    var hasJumpHosts = false
}

extension SSHConfigTyped {
    init(_ profile: ConnectionProfile) {
        host = profile.sshHost ?? ""
        port = profile.sshPort ?? 0
        username = profile.sshUsername ?? ""
        hasJumpHosts = !profile.sshJumpHosts.isEmpty
    }
}

extension SSHConfigFiles {
    func route(to name: String, typed: SSHConfigTyped) throws -> SSHConfigRoute {
        try route(
            to: name, host: typed.host, port: typed.port, username: typed.username, hasOwnJumpHosts: typed.hasJumpHosts)
    }
}
