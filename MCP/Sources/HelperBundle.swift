import Foundation

/// Where the running helper sits: the app around it, and the version it
/// reports.
public enum HelperBundle {
    /// The version reported for the running executable.
    static var serverVersion: String {
        serverVersion(
            executableURL: Bundle.main.executableURL,
            mainBundleVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        )
    }

    /// The app whose `Contents/Helpers` folder holds the running executable.
    static var enclosingApp: URL? {
        Bundle.main.executableURL.flatMap(enclosingApp(of:))
    }

    /// The version reported by the executable at `executableURL`.
    ///
    /// Only an executable in an app's `Contents/MacOS` gets the app as its
    /// main bundle
    /// (https://developer.apple.com/documentation/foundation/bundle/main);
    /// one in `Contents/Helpers`, where the app packages the helper, gets
    /// that folder and no version (observed on macOS 26.6 with a probe
    /// executable copied into both folders of one app). Such a helper
    /// therefore reports the short version string of the app around it,
    /// read from `<app>.app/Contents/Info.plist` after resolving symbolic
    /// links, so a host's entry pointing at a link to the helper gets the
    /// same answer. Anywhere else, or when that file has no version, the
    /// executable's own main bundle version `mainBundleVersion` applies, and
    /// "dev" without one: the helper's embedded `Info.plist` carries none.
    public static func serverVersion(executableURL: URL?, mainBundleVersion: String?) -> String {
        executableURL.flatMap(enclosingAppVersion) ?? mainBundleVersion ?? "dev"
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

    /// The short version string of the app around `executableURL`, or nil.
    private static func enclosingAppVersion(_ executableURL: URL) -> String? {
        guard let app = enclosingApp(of: executableURL),
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String,
              !version.isEmpty
        else { return nil }
        return version
    }

    /// Writes one line to standard error. Standard output carries only
    /// JSON-RPC messages, so every diagnostic of the helper goes here.
    static func diagnose(_ message: String) {
        FileHandle.standardError.write(Data("berrydb-mcp: \(message)\n".utf8))
    }
}
