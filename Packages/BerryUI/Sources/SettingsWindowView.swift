import AppKit
import BerryAI
import BerryStore
import SwiftUI

/// Which pane the Settings window shows, so that a command elsewhere can open
/// it at one.
@MainActor @Observable
final class SettingsPlace {
    enum Pane: Hashable { case general, toolbar, editor, queries, assistant, shortcuts, ssh, agents }

    static let shared = SettingsPlace()
    var pane = Pane.general
}

/// The Settings window (⌘,): one pane for each kind of preference.
public struct SettingsWindowView: View {
    @Bindable private var place = SettingsPlace.shared

    public init() {}

    public var body: some View {
        TabView(selection: $place.pane) {
            GeneralSettingsView()
                .tabItem { Label(L("General"), systemImage: "gearshape") }
                .tag(SettingsPlace.Pane.general)
            ToolbarSettingsView()
                .tabItem { Label(L("Toolbar"), systemImage: "menubar.rectangle") }
                .tag(SettingsPlace.Pane.toolbar)
            EditorSettingsView()
                .tabItem { Label(L("Editor"), systemImage: "curlybraces") }
                .tag(SettingsPlace.Pane.editor)
            QuerySettingsView()
                .tabItem { Label(L("Queries"), systemImage: "play.rectangle") }
                .tag(SettingsPlace.Pane.queries)
            AssistantSettingsView()
                .tabItem { Label(L("Assistant"), systemImage: "sparkles") }
                .tag(SettingsPlace.Pane.assistant)
            ShortcutSettingsView()
                .tabItem { Label(L("Shortcuts"), systemImage: "keyboard") }
                .tag(SettingsPlace.Pane.shortcuts)
            SSHServersSettingsView()
                .tabItem { Label(L("SSH"), systemImage: "lock.shield") }
                .tag(SettingsPlace.Pane.ssh)
            StoreGate { MCPProjectsSettingsView() }
                .frame(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
                .tabItem { Label(L("AI Agents"), systemImage: "terminal") }
                .tag(SettingsPlace.Pane.agents)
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

struct SettingsNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralSettingsView: View {
    @Bindable var language = LanguagePreference()
    @Bindable var crashReports = CrashReports.shared
    /// The store that the reset deletes.
    var storeURL: () throws -> URL = { try BerryStore.defaultStoreURL() }

    var body: some View {
        SettingsForm(title: L("General")) {
            Section {
                Picker(L("Language"), selection: $language.choice) {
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
                ButtonLabelsPicker()
                SettingsNote(L("The names of the buttons beside their icons, in the toolbar and in every tab. Automatic shows them in table and diagram tabs only."))
            }
            Section {
                Toggle(L("Offer Details After a Crash"), isOn: $crashReports.isOn)
                SettingsNote(L("After a crash, BerryDB shows what macOS recorded about it, for a bug report. Nothing is sent. Turning this off deletes the details."))
            }
            LocalDataSection(storeURL: storeURL)
        }
    }

    /// As the language itself has it.
    private static func name(of language: String) -> String {
        Locale(identifier: language).localizedString(forLanguageCode: language) ?? language
    }
}

/// The saved work of the app, and its reset.
struct LocalDataSection: View {
    let storeURL: () throws -> URL
    @State private var asksForReset = false
    @State private var failure: String?
    @State private var leftover: LeftoverData
    @State private var asksForLeftover = false

    init(storeURL: @escaping () throws -> URL, leftover: LeftoverData = LeftoverData()) {
        self.storeURL = storeURL
        _leftover = State(initialValue: leftover)
    }

    var body: some View {
        Section(L("Local Data")) {
            if let rows = leftover.rows { line(for: rows) }
            if let failure = leftover.failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
            LabeledContent {
                Button(L("Reset Local Data…"), role: .destructive) { asksForReset = true }
                    .disabled(StoreUpgrade.shared.isRunning)
            } label: {
                SettingsNote(L("Deletes what BerryDB saved on this Mac, such as connections, saved queries and history. BerryDB then quits."))
            }
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
        }
        .task {
            // Counting opens the store on a connection of its own.
            guard (try? await StoreUpgrade.shared.finish()) != nil else { return }
            await leftover.find(in: storeURL)
        }
        .confirmationDialog(L("Reset local data?"), isPresented: $asksForReset, titleVisibility: .visible) {
            Button(L("Reset & Quit"), role: .destructive) { reset() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This deletes connections, saved queries, query history, the text of query tabs, conversations with the assistant, artifacts, the schema history with its named points and the projects of AI agents. This cannot be undone. Backups, your account, settings and passwords in the keychain stay."))
        }
    }

    private func line(for rows: LeftoverRows) -> some View {
        LabeledContent {
            Button(L("Delete…"), role: .destructive) { asksForLeftover = true }
                .disabled(leftover.isDeleting)
        } label: {
            SettingsNote(L("Deleted connections whose data is still on this Mac: \(rows.connections.count)"))
        }
        .confirmationDialog(
            L("Delete the data of connections deleted earlier?"), isPresented: $asksForLeftover, titleVisibility: .visible
        ) {
            Button(L("Delete"), role: .destructive) { Task { await leftover.delete() } }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(UnsavedWorkAlert.text(forDeletingLeftovers: rows.contents))
        }
    }

    /// Deletes `store.sqlite` (+ WAL sidecar files) and quits — the running
    /// process's already-open connections keep working against the now-
    /// unlinked file until they close as part of quitting; a fresh
    /// `store.sqlite` is created the next time the app launches
    /// (`StoreUpgrade.open()`). Does not touch `known_hosts`, `license.blob`,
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
                Picker(L("Row limit for new SQL tabs"), selection: $rowLimit) {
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
                SettingsNote(L("Open tabs keep their own limit. Change it above the editor."))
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
            if usesOnDeviceModel || isOnDeviceModelAvailable {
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
