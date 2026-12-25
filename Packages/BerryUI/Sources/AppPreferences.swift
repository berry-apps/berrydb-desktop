import AppKit
import BerryCore
import SwiftUI

/// The choices that hold for the whole app. Settings, the menus and the
/// views read them from the user defaults, so that a change in one place
/// shows in all of them at once.
enum AppPreference {
    static let showsButtonLabels = "berry.showButtonLabels"
    static let warnsBeforeDeletingData = "berry.warnDataDeletion"
    static let rowLimit = "berry.query.rowLimit"
    static let explanationLevel = "berry.ai.detailLevel"
    static let usesOnDeviceModel = "berry.ai.onDevice"
    static let showsCrashDetails = "berry.crashDetails"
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

/// How the assistant explains things. The service reads the values.
struct ExplanationLevelPicker: View {
    @AppStorage(AppPreference.explanationLevel) private var level = ""

    var body: some View {
        Picker(L("Explain like I'm…"), selection: $level) {
            Text(L("Default")).tag("")
            Text(L("a beginner")).tag("beginner")
            Text(L("a data analyst")).tag("analyst")
            Text(L("an intermediate developer")).tag("intermediate")
            Text(L("an advanced developer")).tag("advanced")
            Text(L("a DBA")).tag("dba")
        }
    }
}

/// The language of the app, kept where System Settings keeps its choice for
/// one app: `AppleLanguages` in the app's own domain. It is read when the app
/// starts.
struct LanguagePreference {
    enum Choice: String, CaseIterable {
        case system = "", english = "en", vietnamese = "vi"
    }

    private static let key = "AppleLanguages"

    var defaults = UserDefaults.standard
    var domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
    var systemLanguages = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?[key] as? [String] ?? []
    /// The language this run of the app shows.
    var running = berryModuleBundle.preferredLocalizations.first ?? Choice.english.rawValue

    /// System Settings also offers languages the app has no texts in, and
    /// then the app shows English.
    private static func shown(for languages: [String]) -> String {
        Bundle.preferredLocalizations(from: [Choice.english.rawValue, Choice.vietnamese.rawValue], forPreferences: languages).first
            ?? Choice.english.rawValue
    }

    var choice: Choice {
        get {
            let languages = defaults.persistentDomain(forName: domain)?[Self.key] as? [String] ?? []
            return languages.isEmpty ? .system : Choice(rawValue: Self.shown(for: languages)) ?? .english
        }
        nonmutating set {
            if newValue == .system {
                defaults.removeObject(forKey: Self.key)
            } else {
                defaults.set([newValue.rawValue], forKey: Self.key)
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
        // Reached only when the app did not quit.
        isRequested = false
    }

    /// Opens the next run once this one has saved and closed everything, so
    /// that both never work on the store together.
    public static func openIfRequested() async {
        guard isRequested else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    }
}
