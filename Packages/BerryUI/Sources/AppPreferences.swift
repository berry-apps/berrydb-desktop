import AppKit
import BerryCore
import SwiftUI

/// The choices that hold for the whole app. Settings, the menus and the
/// views read them from the user defaults, so that a change in one place
/// shows in all of them at once.
enum AppPreference {
    /// Nothing is stored until somebody chooses, and each view then has the
    /// default that suits it: names in table and diagram tabs, else icons.
    static let showsButtonLabels = "berry.showButtonLabels"
    /// The ids of the buttons, divided by commas. See `ToolbarButtons`.
    static let toolbarButtons = "berry.toolbar.buttons"
    static let warnsBeforeDeletingData = "berry.warnDataDeletion"
    static let rowLimit = "berry.query.rowLimit"
    static let explanationLevel = "berry.ai.detailLevel"
    static let usesOnDeviceModel = "berry.ai.onDevice"
    static let showsCrashDetails = "berry.crash.shows"
    /// The last crash as JSON, until it is dismissed.
    static let crashDetails = "berry.crash.details"
    /// The crashes that macOS has handed over already.
    static let receivedCrashes = "berry.crash.received"
    /// The name that a person confirms names and descriptions with. Empty for
    /// one who was asked and gave none.
    static let annotationAuthor = "berry.annotation.author"
}

/// The row limit a new SQL tab starts with.
enum DefaultRowLimit {
    static let choices = [100, 500, 1000, 5000]

    /// Nil for no limit, which is stored as 0.
    static func current(in defaults: UserDefaults = .standard) -> Int? {
        let stored = defaults.object(forKey: AppPreference.rowLimit) as? Int
        guard let stored, stored == 0 || choices.contains(stored) else { return QueryService.defaultAutoLimit }
        return stored == 0 ? nil : stored
    }
}

/// Carries the preferences that work outside the views to where they work.
struct PreferenceEffects: ViewModifier {
    @AppStorage(AppPreference.warnsBeforeDeletingData) private var warnsBeforeDeletingData = true
    @AppStorage(AppPreference.usesOnDeviceModel) private var usesOnDeviceModel = false
    var confirmDataDeletion: (Bool) -> Void = { QueryService.confirmsDataDeletion = $0 }
    let onDeviceModelChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: warnsBeforeDeletingData, initial: true) { confirmDataDeletion(warnsBeforeDeletingData) }
            .onChange(of: usesOnDeviceModel) { onDeviceModelChanged() }
    }
}

/// Whether buttons show their names beside their icons, in every tab and in
/// the toolbar.
struct ButtonLabelsPicker: View {
    @AppStorage(AppPreference.showsButtonLabels) private var showsButtonLabels: Bool?

    var body: some View {
        Picker(L("Button Labels"), selection: $showsButtonLabels) {
            Text(L("Automatic")).tag(Bool?.none)
            Text(L("Show")).tag(Bool?.some(true))
            Text(L("Hide")).tag(Bool?.some(false))
        }
    }
}

/// How the assistant explains things. The service reads the values.
struct ExplanationLevelPicker: View {
    @AppStorage(AppPreference.explanationLevel) private var level = ""

    var body: some View {
        Picker(L("Explain like I'm…"), selection: $level) {
            Text(L("Default")).tag("")
            Text(L("a beginner")).tag("beginner")
            Text(L("an intermediate developer")).tag("intermediate")
            Text(L("an advanced developer")).tag("advanced")
            Text(L("a DBA")).tag("dba")
        }
    }
}

/// The language of the app, kept where System Settings keeps its choice for
/// one app: `AppleLanguages` in the app's own domain. It is read when the app
/// starts.
@MainActor
@Observable
final class LanguagePreference {
    enum Choice: String, CaseIterable {
        case system = "", english = "en", vietnamese = "vi"
    }

    private static let key = "AppleLanguages"

    private let defaults: UserDefaults
    private let domain: String
    private let systemLanguages: [String]
    /// The language this run of the app shows.
    private let running: String

    init(
        defaults: UserDefaults = .standard, domain: String = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName,
        systemLanguages: [String]? = nil, running: String = berryModuleBundle.preferredLocalizations.first ?? Choice.english.rawValue
    ) {
        self.defaults = defaults
        self.domain = domain
        let ofSystem = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[Self.key] as? [String]
        self.systemLanguages = systemLanguages ?? ofSystem ?? []
        self.running = running
    }

    /// System Settings also offers languages the app has no texts in, and
    /// then the app shows English.
    private static func shown(for languages: [String]) -> String {
        Bundle.preferredLocalizations(from: [Choice.english.rawValue, Choice.vietnamese.rawValue], forPreferences: languages).first
            ?? Choice.english.rawValue
    }

    /// The user defaults are its only place: reading it changes nothing, and
    /// a new choice is stored before a view draws again.
    var choice: Choice {
        get {
            access(keyPath: \.choice)
            let languages = defaults.persistentDomain(forName: domain)?[Self.key] as? [String] ?? []
            return languages.isEmpty ? .system : Choice(rawValue: Self.shown(for: languages)) ?? .english
        }
        set {
            withMutation(keyPath: \.choice) {
                if newValue == .system {
                    defaults.removeObject(forKey: Self.key)
                } else {
                    defaults.set([newValue.rawValue], forKey: Self.key)
                }
            }
        }
    }

    var needsRestart: Bool {
        let choice = choice
        return (choice == .system ? Self.shown(for: systemLanguages) : choice.rawValue) != running
    }
}

/// Quits the app as usual and opens it again.
@MainActor
public enum AppRestart {
    private static var isRequested = false

    static func begin() {
        isRequested = true
        NSApplication.shared.terminate(nil)
        // Reached only when the app did not quit: somebody chose Cancel, or a
        // window shows a sheet, which AppKit lets finish first without a word.
        isRequested = false
        if NSApplication.shared.windows.contains(where: { $0.attachedSheet != nil }) { NSSound.beep() }
    }

    /// Opens the next run once this one has saved and closed everything, so
    /// that both never work on the store together.
    public static func openIfRequested() async {
        guard isRequested else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        do {
            _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        } catch {
            // The connections are closed by now, so this run still ends.
            let alert = NSAlert()
            alert.messageText = L("BerryDB could not open again.")
            alert.informativeText = L("BerryDB quits now. Open it again yourself.") + "\n\n" + error.localizedDescription
            alert.runModal()
        }
    }
}
