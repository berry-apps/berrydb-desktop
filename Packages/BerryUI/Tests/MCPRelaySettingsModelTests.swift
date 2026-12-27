import BerryAppGroup
import Foundation
import Testing

@testable import BerryCredentials
@testable import BerryStore
@testable import BerryUI

/// The AI Agents pane's switch for launching the app in the background,
/// written to a throwaway settings file the helper would read.
@MainActor
@Suite("MCP relay settings in the AI Agents pane")
struct MCPRelaySettingsModelTests {
    private final class Folder {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("berrydb-relay-settings-\(UUID().uuidString)", isDirectory: true)

        var settings: URL { MCPRelayFiles(folder: url).settings }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private func makeModel(settings: URL) throws -> MCPProjectsSettingsModel {
        MCPProjectsSettingsModel(
            store: try BerryStore(path: ":memory:"),
            keyStore: MCPAccessKeyStore(read: { nil }, write: { _ in false }),
            auditKeyStore: MCPAuditKeyStore(read: { nil }, write: { _ in false }),
            helperURL: nil, relaySettingsURL: settings
        )
    }

    @Test func switchIsOffUntilTurnedOn() throws {
        let folder = Folder()
        let model = try makeModel(settings: folder.settings)

        #expect(model.launchesAppInBackground == false)
        #expect(!FileManager.default.fileExists(atPath: folder.settings.path))
    }

    @Test func turningTheSwitchOnWritesTheFileTheHelperReads() throws {
        let folder = Folder()
        let model = try makeModel(settings: folder.settings)

        model.setLaunchesAppInBackground(true)

        #expect(model.launchesAppInBackground)
        #expect(MCPRelaySettings.load(from: folder.settings).launchAppInBackground)

        model.setLaunchesAppInBackground(false)
        #expect(!MCPRelaySettings.load(from: folder.settings).launchAppInBackground)
    }

    /// What the app wrote about its projects stays in the file.
    @Test func theSwitchKeepsTheOtherSettings() throws {
        let folder = Folder()
        try MCPRelaySettings(hasEnabledProject: true).save(to: folder.settings)

        try makeModel(settings: folder.settings).setLaunchesAppInBackground(true)

        let expected = MCPRelaySettings(launchAppInBackground: true, hasEnabledProject: true)
        #expect(MCPRelaySettings.load(from: folder.settings) == expected)
    }

    @Test func savedSettingIsShownWhenThePaneOpens() throws {
        let folder = Folder()
        try MCPRelaySettings(launchAppInBackground: true).save(to: folder.settings)

        #expect(try makeModel(settings: folder.settings).launchesAppInBackground)
    }

    /// A folder that cannot be created leaves the switch where it was and
    /// says why.
    @Test func failedWriteIsReported() throws {
        let folder = Folder()
        try FileManager.default.createDirectory(
            at: folder.url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("a file where the folder should be".utf8).write(to: folder.url)
        let model = try makeModel(settings: folder.settings)

        model.setLaunchesAppInBackground(true)

        #expect(model.launchesAppInBackground == false)
        #expect(model.errorMessage != nil)
    }
}
