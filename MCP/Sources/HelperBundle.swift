import Foundation
import MachO

/// Where the running helper sits, the version it reports, and the working
/// directory it sends the app.
public enum HelperBundle {
    /// The version reported for the running executable.
    static var serverVersion: String { serverVersion(embeddedInfo: embeddedInfo) }

    /// The `Info.plist` the linker embedded in the running executable's
    /// `__TEXT,__info_plist` section (see the helper target in
    /// Package.swift), read from the loaded image rather than through
    /// `Bundle.main`: for an executable in `Contents/Helpers` the main bundle
    /// is that folder (observed on macOS 26.6), and the sandboxed helper may
    /// not read the app's own `Info.plist` around it (observed on macOS 27.2
    /// for a bundle outside `/Applications`).
    static var embeddedInfo: [String: Any]? {
        // Image 0 is the main executable (`man 3 dyld`).
        guard let header = _dyld_get_image_header(0) else { return nil }
        var size: UInt = 0
        let bytes = header.withMemoryRebound(to: mach_header_64.self, capacity: 1) {
            getsectiondata($0, "__TEXT", "__info_plist", &size)
        }
        guard let bytes, size > 0 else { return nil }
        let data = Data(bytes: bytes, count: Int(size))
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// The app whose `Contents/Helpers` folder holds the running executable.
    static var enclosingApp: URL? {
        Bundle.main.executableURL.flatMap(enclosingApp(of:))
    }

    /// The directory sent to the app as the session's working directory:
    /// `PWD` from `environment` when it is absolute and free of NUL bytes,
    /// else `current`, the process working directory.
    ///
    /// The App Sandbox moves the helper's working directory into its
    /// container before `main` runs: a helper signed with its entitlements
    /// and launched from a project folder reported
    /// `~/Library/Containers/dev.berrydb.mcp/Data` from `getcwd` (observed on
    /// macOS 27.2). The environment is passed on unchanged, and hosts
    /// typically inherit the `PWD` of the shell or project they were started
    /// from, so it is the better answer whenever it is usable. The app still
    /// prefers `--project` and the host's roots over this directory.
    public static func launchDirectory(environment: [String: String], current: String) -> String {
        guard let exported = environment["PWD"], exported.hasPrefix("/"), !exported.utf8.contains(0) else {
            return current
        }
        return exported
    }

    /// The short version string of an embedded `Info.plist`, or "dev"
    /// without one. A release stamps the version into the plist it embeds
    /// (deploy/release.sh); a plain `swift build` embeds the committed
    /// `MCP/Info.plist`, which carries none.
    public static func serverVersion(embeddedInfo: [String: Any]?) -> String {
        guard let version = embeddedInfo?["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            return "dev"
        }
        return version
    }

    /// The `.app` folder whose `Contents/Helpers` folder holds
    /// `executableURL` once symbolic links are resolved, or nil.
    public static func enclosingApp(of executableURL: URL) -> URL? {
        let helpers = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers",
              contents.lastPathComponent == "Contents",
              app.pathExtension == "app"
        else { return nil }
        return app
    }

    /// Writes one line to standard error. Standard output carries only
    /// JSON-RPC messages, so every diagnostic of the helper goes here.
    static func diagnose(_ message: String) {
        FileHandle.standardError.write(Data("berrydb-mcp: \(message)\n".utf8))
    }
}
