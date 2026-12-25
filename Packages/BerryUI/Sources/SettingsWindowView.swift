import AppKit
import BerryAI
import BerryStore
import SwiftUI

/// The Settings window (⌘,): one pane for each kind of preference.
public struct SettingsWindowView: View {
    public init() {}

    public var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Label(L("General"), systemImage: "gearshape") }
            EditorSettingsView()
                .tabItem { Label(L("Editor"), systemImage: "curlybraces") }
            QuerySettingsView()
                .tabItem { Label(L("Queries"), systemImage: "play.rectangle") }
            AssistantSettingsView()
                .tabItem { Label(L("Assistant"), systemImage: "sparkles") }
            ShortcutSettingsView()
                .tabItem { Label(L("Shortcuts"), systemImage: "keyboard") }
            MCPProjectsSettingsView()
                .tabItem { Label(L("AI Agents"), systemImage: "terminal") }
        }
    }
}

/// A pane that is a form, with its title above.
private struct SettingsForm<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            Form { content }.formStyle(.grouped)
        }
        .padding(16)
        .frame(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
    }
}

private struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralSettingsView: View {
    var language = LanguagePreference()
    /// The store that the reset deletes.
    var storeURL: () throws -> URL = { try BerryStore.defaultStoreURL() }
    @State private var choice = LanguagePreference.Choice.system
    @AppStorage(AppPreference.showsButtonLabels) private var showsButtonLabels = false
    @AppStorage(AppPreference.showsCrashDetails) private var showsCrashDetails = true

    var body: some View {
        SettingsForm(title: L("General")) {
            Section {
                Picker(L("Language"), selection: $choice) {
                    Text(L("Same as system")).tag(LanguagePreference.Choice.system)
                    // Each in its own language, for somebody who cannot read
                    // the one shown now.
                    Text(verbatim: Self.name(of: "en")).tag(LanguagePreference.Choice.english)
                    Text(verbatim: Self.name(of: "vi")).tag(LanguagePreference.Choice.vietnamese)
                }
                if language.needsRestart {
                    HStack {
                        Text(L("BerryDB shows the new language after a restart."))
                        Spacer()
                        Button(L("Restart BerryDB")) { AppRestart.begin() }
                    }
                }
            }
            Section {
                Toggle(L("Show Button Labels"), isOn: $showsButtonLabels)
                SettingsNote(L("Shows the name of a button beside its icon, in the toolbar and in every tab."))
            }
            Section {
                Toggle(L("Offer Details After a Crash"), isOn: $showsCrashDetails)
                SettingsNote(L("macOS records where the app stopped. BerryDB shows it at the next start and sends nothing."))
            }
            LocalDataSection(storeURL: storeURL)
        }
        .onAppear { choice = language.choice }
        .onChange(of: choice) { language.choice = choice }
    }

    /// As the language itself has it.
    private static func name(of language: String) -> String {
        Locale(identifier: language).localizedString(forLanguageCode: language) ?? language
    }
}

/// The saved work of the app, and its reset.
private struct LocalDataSection: View {
    let storeURL: () throws -> URL
    @State private var asksForReset = false
    @State private var failure: String?

    var body: some View {
        Section(L("Local Data")) {
            LabeledContent {
                Button(L("Reset Local Data…"), role: .destructive) { asksForReset = true }
            } label: {
                SettingsNote(L("Deletes what BerryDB saved on this Mac, such as connections, saved queries and history. BerryDB then quits."))
            }
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
        }
        .confirmationDialog(L("Reset local data?"), isPresented: $asksForReset, titleVisibility: .visible) {
            Button(L("Reset & Quit"), role: .destructive) { reset() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This deletes connections, saved queries, query history, the text of query tabs, conversations with the assistant, artifacts, the schema history and the projects of AI agents. This cannot be undone. Backups, the license, settings and passwords in the keychain stay."))
        }
    }

    /// Deletes `store.sqlite` (+ WAL sidecar files) and quits — the running
    /// process's already-open connections keep working against the now-
    /// unlinked file until they close as part of quitting; a fresh
    /// `store.sqlite` is created the next time the app launches
    /// (`BerryStore.open()`). Does not touch `known_hosts`, `license.blob`,
    /// `backups/`, or Keychain secrets — those are separate concerns.
    ///
    /// Asked about unsaved work first: after a Cancel the app would go on
    /// with a store that no longer has a file.
    private func reset() {
        guard WorkspaceViewModel.mayReset() else { return }
        do {
            let store = try storeURL().path
            let fm = FileManager.default
            for suffix in ["", "-wal", "-shm"] {
                let path = store + suffix
                if fm.fileExists(atPath: path) {
                    try fm.removeItem(atPath: path)
                }
            }
            WorkspaceViewModel.quitIsApproved = true
            NSApplication.shared.terminate(nil)
            // Reached only when the app did not quit, as while a sheet is open.
            WorkspaceViewModel.quitIsApproved = false
        } catch {
            failure = error.localizedDescription
        }
    }
}

struct QuerySettingsView: View {
    @AppStorage(AppPreference.rowLimit) private var rowLimit = 1000
    @AppStorage(AppPreference.warnsBeforeDeletingData) private var warnsBeforeDeletingData = true

    var body: some View {
        SettingsForm(title: L("Queries")) {
            Section {
                Picker(L("Row limit of new SQL tabs"), selection: $rowLimit) {
                    ForEach(DefaultRowLimit.choices, id: \.self) { Text($0.formatted()).tag($0) }
                    Text(L("No limit")).tag(0)
                }
                if rowLimit == 0 {
                    Label(
                        L("Without a limit, a query on a large table returns all of its rows. This takes longer and loads the server and the network."),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout)
                }
                SettingsNote(L("An open tab keeps its own limit, which is in the bar above its text."))
            }
            Section {
                Toggle(L("Warn Before Deleting Data"), isOn: $warnsBeforeDeletingData)
                SettingsNote(L("On a production connection BerryDB asks before it changes or deletes data, also when this is off."))
            }
        }
    }
}

struct AssistantSettingsView: View {
    var isOnDeviceModelAvailable = AppleFoundationProvider.isAvailable()
    @AppStorage(AppPreference.usesOnDeviceModel) private var usesOnDeviceModel = false

    var body: some View {
        SettingsForm(title: L("Assistant")) {
            Section { ExplanationLevelPicker() }
            if isOnDeviceModelAvailable {
                Section {
                    Toggle(L("Use on-device model (Apple Intelligence)"), isOn: $usesOnDeviceModel)
                    SettingsNote(L("Answers then come from this Mac, and questions are not sent to BerryDB’s AI service."))
                }
            }
            Section(L("For Each Connection")) {
                LabeledContent {
                    Button(L("Open Assistant")) {
                        if !WindowCloseObserver.showAssistant() { NSSound.beep() }
                    }
                } label: {
                    SettingsNote(L("Whether the assistant is on, what it may send and what it may run without asking is chosen in its panel."))
                }
            }
        }
    }
}
