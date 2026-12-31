import AppKit
import BerryStore
import BerryTunnel
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Settings window", .serialized)
struct SettingsWindowTests {
    private let domain = "SettingsWindowTests-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: domain))
    }

    private func language(system: [String] = ["en-US"], running: String = "en") -> LanguagePreference {
        LanguagePreference(defaults: defaults, domain: domain, systemLanguages: system, running: running)
    }

    private func general(_ language: LanguagePreference) -> some View {
        GeneralSettingsView(language: language, storeURL: { throw CancellationError() })
    }

    /// A renamed key would drop what somebody chose in an earlier version.
    @Test func thePreferencesOfEarlierVersionsAreKept() {
        #expect(AppPreference.showsButtonLabels == "berry.showButtonLabels")
        #expect(AppPreference.warnsBeforeDeletingData == "berry.warnDataDeletion")
        #expect(AppPreference.explanationLevel == "berry.ai.detailLevel")
        #expect(AppPreference.usesOnDeviceModel == "berry.ai.onDevice")
        #expect(AppPreference.showsCrashDetails == "berry.crash.shows")
    }

    @Test func theRowLimitOfNewTabs() {
        #expect(DefaultRowLimit.current(in: defaults) == QueryService.defaultAutoLimit)
        defaults.set(5000, forKey: AppPreference.rowLimit)
        #expect(DefaultRowLimit.current(in: defaults) == 5000)
        defaults.set(0, forKey: AppPreference.rowLimit)
        #expect(DefaultRowLimit.current(in: defaults) == nil)
        defaults.set(-3, forKey: AppPreference.rowLimit)
        #expect(DefaultRowLimit.current(in: defaults) == QueryService.defaultAutoLimit)
        #expect(DefaultRowLimit.choices.contains(QueryService.defaultAutoLimit))
    }

    @Test func anOpenTabKeepsItsRowLimitOverARestart() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let shop = try await fixture.profile("shop")
            try await fixture.connect(shop)
            try fixture.newEditor(typing: "SELECT 1;").autoLimit = 100
            try fixture.newEditor(typing: "SELECT 2;").autoLimit = nil
            fixture.workspace.disconnect()
            try await fixture.connect(shop)
            var limits: [String: Int?] = [:]
            for case .editor(let document) in fixture.workspace.tabs { limits[document.text] = document.autoLimit }
            #expect(limits == ["SELECT 1;": 100, "SELECT 2;": nil])
        }
    }

    @Test func theLanguageIsKeptWhereSystemSettingsKeepsIt() {
        #expect(language().choice == .system && !language().needsRestart)
        language().choice = .vietnamese
        #expect(defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String] == ["vi"])
        #expect(language().choice == .vietnamese && language().needsRestart)
        #expect(!language(running: "vi").needsRestart)
        // As System Settings writes it.
        defaults.set(["vi-VN", "en-US"], forKey: "AppleLanguages")
        #expect(language().choice == .vietnamese)
        // A language without texts shows the English ones.
        defaults.set(["fr-FR"], forKey: "AppleLanguages")
        #expect(language().choice == .english)
        language().choice = .system
        #expect(defaults.persistentDomain(forName: domain)?["AppleLanguages"] == nil)
        #expect(language(system: ["vi-VN"]).needsRestart && !language(system: ["fr-FR", "en"]).needsRestart)
    }

    /// Settings, the menus and other windows only write the value.
    @Test func aChangeOfAPreferenceTakesEffectInTheWorkspace() async throws {
        var confirms: [Bool] = [], modelChanges = 0
        let effects = PreferenceEffects(confirmDataDeletion: { confirms.append($0) }, onDeviceModelChanged: { modelChanges += 1 })
        let host = NSHostingView(rootView: Color.clear.modifier(effects).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil }
        func wait(until isDone: () -> Bool) async throws {
            for _ in 0..<30_000 where !isDone() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await wait { confirms == [true] }
        #expect(confirms == [true] && modelChanges == 0)
        defaults.set(false, forKey: AppPreference.warnsBeforeDeletingData)
        try await wait { confirms == [true, false] }
        #expect(confirms == [true, false])
        defaults.set(true, forKey: AppPreference.usesOnDeviceModel)
        try await wait { modelChanges == 1 }
        #expect(modelChanges == 1)
    }

    /// The window takes the size of the pane it shows.
    @Test func everyPaneHasTheSameSize() {
        let store = KnownHostsStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)"))
        let panes: [AnyView] = [
            AnyView(general(language())), AnyView(ToolbarSettingsView()), AnyView(EditorSettingsView()), AnyView(QuerySettingsView()),
            AnyView(AssistantSettingsView(isOnDeviceModelAvailable: true)), AnyView(ShortcutSettingsView()),
            AnyView(SSHServersSettingsView(store: store, defaults: defaults)),
        ]
        for pane in panes {
            let size = NSHostingView(rootView: pane.defaultAppStorage(defaults)).fittingSize
            #expect(size == CGSize(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height))
        }
    }

    @Test func theAssistantOpensInTheFrontmostWorkspace() {
        var opened: [String] = []
        func window(_ observer: WindowCloseObserver) -> NSWindow {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Color.clear.background(observer))
            window.contentView?.layoutSubtreeIfNeeded()
            return window
        }
        let detached = window(WindowCloseObserver())
        let front = window(WindowCloseObserver(showsAssistant: { opened.append("front") }))
        let back = window(WindowCloseObserver(showsAssistant: { opened.append("back") }))
        defer { for window in [detached, front, back] { window.orderOut(nil); window.contentView = nil } }
        #expect(!WindowCloseObserver.showAssistant(in: [detached]))
        #expect(WindowCloseObserver.showAssistant(in: [detached, front, back]))
        #expect(opened == ["front"])
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil)) func pictures() async throws {
        defaults.set(0, forKey: AppPreference.rowLimit)
        let size = CGSize(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
        let panes: [(String, AnyView)] = [
            ("general", AnyView(general(language(running: "vi")))), ("queries", AnyView(QuerySettingsView())),
            ("toolbar", AnyView(ToolbarSettingsView())),
            ("assistant", AnyView(AssistantSettingsView(isOnDeviceModelAvailable: true))), ("shortcuts", AnyView(ShortcutSettingsView())),
        ]
        for (name, pane) in panes {
            try await ViewSnapshot.write("settings-" + name, size: size, pane.defaultAppStorage(defaults))
        }
    }

    /// The end of the pane, with the line about connections deleted earlier.
    @Test(.enabled(if: ViewSnapshot.folder != nil)) func pictureOfDataLeftBehind() async throws {
        let file = TemporaryStoreFile()
        defer { file.remove() }
        let store = try BerryStore(path: file.path)
        try store.save(ConnectionProfile(driverID: "postgres", name: "shop"))
        try store.record(QueryHistoryEntry(profileID: UUID(), sql: "SELECT 1", startedAt: Date(), durationMS: 1, status: "ok"))
        let url = URL(fileURLWithPath: file.path)
        let leftover = LeftoverData()
        await leftover.find { url }
        let pane = Form { LocalDataSection(storeURL: { url }, leftover: leftover) }.formStyle(.grouped)
        try await ViewSnapshot.write("settings-data-left-behind", size: CGSize(width: SettingsPaneLayout.width, height: 260), pane)
    }
}
