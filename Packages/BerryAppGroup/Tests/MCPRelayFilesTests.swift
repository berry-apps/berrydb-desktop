import BerryAppGroup
import Foundation
import Testing

/// Every file here is written in a throwaway folder; the group container and
/// Application Support are never touched.
@Suite("MCP relay files")
struct MCPRelayFilesTests {
    private final class Folder {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-relay-files-\(UUID().uuidString)", isDirectory: true)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    @Test func filesShareOneFolder() {
        let files = MCPRelayFiles(folder: URL(fileURLWithPath: "/tmp/group", isDirectory: true))
        #expect(files.socket.path == "/tmp/group/mcp.sock")
        #expect(files.settings.path == "/tmp/group/mcp-settings.json")
        #expect(files.backgroundLaunchRequest.path == "/tmp/group/mcp-background-launch")
    }

    /// The test runner has no application-groups entitlement, so it gets the
    /// folder an unsigned build uses.
    @Test func unentitledProcessUsesApplicationSupport() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BerryDB", isDirectory: true)
        #expect(MCPRelayFiles.standard().folder == expected)
    }

    @Test func settingsRoundTripThroughTheFileTheHelperReads() throws {
        let folder = try Folder()
        let url = MCPRelayFiles(folder: folder.url).settings

        try MCPRelaySettings(launchAppInBackground: true).save(to: url)

        #expect(MCPRelaySettings.load(from: url) == MCPRelaySettings(launchAppInBackground: true))
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(written?["launchAppInBackground"] as? Bool == true)
    }

    /// A file of a version that did not write the key says nothing about it.
    @Test func anEnabledProjectIsKnownOnceTheAppWroteIt() throws {
        let folder = try Folder()
        let url = MCPRelayFiles(folder: folder.url).settings
        try MCPRelaySettings(launchAppInBackground: true).save(to: url)
        #expect(MCPRelaySettings.load(from: url).hasEnabledProject == nil)

        try MCPRelaySettings(hasEnabledProject: false).save(to: url)
        #expect(MCPRelaySettings.load(from: url).hasEnabledProject == false)
    }

    @Test func missingOrUnreadableSettingsMeanNoBackgroundLaunch() throws {
        let folder = try Folder()
        let url = MCPRelayFiles(folder: folder.url).settings
        #expect(MCPRelaySettings.load(from: url).launchAppInBackground == false)

        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        #expect(MCPRelaySettings.load(from: url).launchAppInBackground == false)

        try Data(#"{"somethingElse":1}"#.utf8).write(to: url)
        #expect(MCPRelaySettings.load(from: url).launchAppInBackground == false)
    }

    @Test func recentLaunchRequestIsHonoredOnce() throws {
        let folder = try Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = MCPRelayFiles(folder: folder.url).backgroundLaunchRequest

        try MCPBackgroundLaunch.request(at: url)

        #expect(MCPBackgroundLaunch.consumeRequest(at: url))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!MCPBackgroundLaunch.consumeRequest(at: url))
    }

    @Test func staleLaunchRequestIsRemovedAndIgnored() throws {
        let folder = try Folder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let url = MCPRelayFiles(folder: folder.url).backgroundLaunchRequest
        try MCPBackgroundLaunch.request(at: url)

        let later = Date().addingTimeInterval(MCPBackgroundLaunch.maximumAge + 5)
        #expect(!MCPBackgroundLaunch.consumeRequest(at: url, now: later))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func noLaunchRequestMeansAnOrdinaryLaunch() throws {
        let folder = try Folder()
        #expect(!MCPBackgroundLaunch.consumeRequest(at: MCPRelayFiles(folder: folder.url).backgroundLaunchRequest))
    }
}
