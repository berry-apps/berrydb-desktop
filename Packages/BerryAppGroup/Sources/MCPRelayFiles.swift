import Foundation

/// The files the app and the berrydb-mcp helper share for the MCP relay. They
/// sit in one folder: the application group container, which the sandboxed
/// helper can reach, or, for a build without the application-groups
/// entitlement, BerryDB's folder in Application Support beside the store.
public struct MCPRelayFiles: Equatable, Sendable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// The folder this build uses. Computed without creating anything, so
    /// the helper leaves no files behind on a Mac where the app never ran.
    /// Unlike `DataDirectory.current()`, it does not wait for the data
    /// migration: the sandboxed helper can reach only the group container,
    /// and these files hold no data to migrate.
    public static func standard() -> MCPRelayFiles {
        MCPRelayFiles(folder: AppGroup.containerURL() ?? DataDirectory.legacy())
    }

    /// The Unix socket the app listens on.
    public var socket: URL { folder.appendingPathComponent("mcp.sock") }

    /// `MCPRelaySettings`, written by the app and read by the helper.
    public var settings: URL { folder.appendingPathComponent("mcp-settings.json") }

    /// Present for a moment while the helper launches the app for an agent;
    /// see `MCPBackgroundLaunch`.
    public var backgroundLaunchRequest: URL { folder.appendingPathComponent("mcp-background-launch") }
}

/// Relay settings the app's AI Agents pane writes and the helper reads when
/// the app is not serving.
public struct MCPRelaySettings: Codable, Equatable, Sendable {
    /// Whether a helper that finds no app listening opens the app without a
    /// window and waits for it, instead of answering that the app is closed.
    public var launchAppInBackground: Bool
    /// Whether the app has a project agents may read, and so listens while
    /// it runs. Nil until the app wrote it. With false the helper says so
    /// instead of opening an app that would not answer.
    public var hasEnabledProject: Bool?

    public init(launchAppInBackground: Bool = false, hasEnabledProject: Bool? = nil) {
        self.launchAppInBackground = launchAppInBackground
        self.hasEnabledProject = hasEnabledProject
    }

    /// A missing key reads as its default, so a file written by another
    /// version of the app still decodes.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        launchAppInBackground = try container.decodeIfPresent(Bool.self, forKey: .launchAppInBackground) ?? false
        hasEnabledProject = try container.decodeIfPresent(Bool.self, forKey: .hasEnabledProject)
    }

    /// The settings at `url`; the defaults when the file is missing or
    /// cannot be read, since every setting defaults to the behavior of an
    /// app that never wrote one.
    public static func load(from url: URL) -> MCPRelaySettings {
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(MCPRelaySettings.self, from: data)
        else { return MCPRelaySettings() }
        return settings
    }

    /// Writes the settings to `url` in one step, creating its folder, so a
    /// helper reading at the same moment sees either file whole.
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Tells the app that the helper launched it for an agent, so it starts
/// without a window.
///
/// The request is a file rather than a launch argument because
/// `NSWorkspace.OpenConfiguration.arguments` "is ignored" when "the calling
/// process is sandboxed" (NSWorkspace.h, macOS 27.2 SDK), and the helper is.
/// The helper writes the file right before it opens the app; the app removes
/// it at launch and honors it only when it is recent, so a file left behind
/// by a launch that never happened cannot hide the window of a later launch
/// by the user.
public enum MCPBackgroundLaunch {
    /// How old a request may be when the app reads it. The helper waits ten
    /// seconds for the app; the rest is room for a slow launch.
    public static let maximumAge: TimeInterval = 60

    /// Writes the request at `url`.
    public static func request(at url: URL) throws {
        try Data().write(to: url, options: .atomic)
    }

    /// Whether a recent request is at `url`. Removes the file either way.
    public static func consumeRequest(at url: URL, now: Date = Date()) -> Bool {
        let written = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard let written else { return false }
        try? FileManager.default.removeItem(at: url)
        // A clock set back after the request would give a negative age;
        // a few seconds of that are tolerated, more is not a fresh request.
        let age = now.timeIntervalSince(written)
        return age >= -5 && age <= maximumAge
    }
}
