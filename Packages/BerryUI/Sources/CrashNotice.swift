import AppKit
import MetricKit
import Observation
import SwiftUI

/// The details of the last crash, kept until somebody dismisses them.
///
/// They are kept in the user defaults and not in a file: a file that could
/// not be deleted would bring a dismissed crash back.
@MainActor
@Observable
public final class CrashReports {
    public static let shared = CrashReports()

    private(set) var details: CrashDetails?
    /// The workspace windows in the order they opened. The first one shows
    /// the notice, so that two windows do not both ask for an answer.
    private(set) var windows: [UUID] = []

    private let defaults: UserDefaults
    private let subscriber = CrashSubscriber()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let kept = defaults.data(forKey: AppPreference.crashDetails)
        details = kept.flatMap { try? JSONDecoder().decode(CrashDetails.self, from: $0) }
        if !isOn { delete() }
    }

    /// Waits for what macOS hands over. That happens once per crash, some
    /// time after a later start, on a queue of its own.
    public func start() {
        MXMetricManager.shared.add(subscriber)
    }

    /// Off deletes the report that is there and keeps none that arrives. What
    /// stays, as after a dismissal, is a hash of each crash that arrived, so
    /// that the same one is not offered later. It cannot be read back.
    var isOn: Bool {
        get {
            access(keyPath: \.isOn)
            return defaults.object(forKey: AppPreference.showsCrashDetails) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.isOn) { defaults.set(newValue, forKey: AppPreference.showsCrashDetails) }
            if !newValue { delete() }
        }
    }

    /// Keeps the newest crash that did not arrive before.
    /// - Parameter crashes: the oldest first.
    func receive(_ crashes: [CrashDetails]) {
        var received = defaults.stringArray(forKey: AppPreference.receivedCrashes) ?? []
        let new = crashes.filter { !received.contains($0.id) }
        guard let newest = new.last else { return }
        if isOn {
            details = newest
            let kept = try? JSONEncoder().encode(newest)
            defaults.set(kept, forKey: AppPreference.crashDetails)
        }
        // Remembered on arrival, so that a crash handed over again does not
        // return, whatever became of its notice.
        received += new.map(\.id)
        defaults.set(Array(received.suffix(20)), forKey: AppPreference.receivedCrashes)
    }

    /// Deletes `crash`, unless another one took its place since it was shown.
    func dismiss(_ crash: CrashDetails) {
        if details == crash { delete() }
    }

    private func delete() {
        details = nil
        defaults.removeObject(forKey: AppPreference.crashDetails)
    }

    func enter(_ window: UUID) {
        if !windows.contains(window) { windows.append(window) }
    }

    func leave(_ window: UUID) {
        windows.removeAll { $0 == window }
    }
}

private final class CrashSubscriber: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let binaries = CrashDetails.knownBinaries()
        let inOrder = payloads.sorted { $0.timeStampEnd < $1.timeStampEnd }
        let crashes = inOrder.flatMap { payload -> [CrashDetails] in
            let end = payload.timeStampEnd
            let recorded = min(payload.timeStampBegin, end)..<end
            let diagnostics = payload.crashDiagnostics ?? []
            return diagnostics.compactMap {
                CrashDetails($0.dictionaryRepresentation(), recorded: recorded, binaries: binaries)
            }
        }
        guard !crashes.isEmpty else { return }
        Task { @MainActor in CrashReports.shared.receive(crashes) }
    }
}

/// Says above the content of one window that the app crashed.
struct CrashNotice: ViewModifier {
    /// What the sheet shows. It stays as it was opened when another crash
    /// arrives, so that what is copied or saved is what was read.
    private struct Opened: Identifiable {
        let id = UUID()
        let details: CrashDetails
    }

    let reports: CrashReports
    let window: @MainActor () -> NSWindow?
    @State private var id = UUID()
    @State private var opened: Opened?

    func body(content: Content) -> some View {
        // A row and not an inset of the safe area: the split view with the
        // assistant goes on under such an inset, as it does under the toolbar.
        VStack(spacing: 0) {
            if reports.windows.first == id, let details = reports.details { notice(details) }
            content
        }
        .sheet(item: $opened) { shown in
            CrashDetailsSheet(details: shown.details.text) { reports.dismiss(shown.details) }
        }
        .onAppear { reports.enter(id) }
        .onDisappear { reports.leave(id) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let closing = note.object as? NSWindow, closing === window() else { return }
            reports.leave(id)
        }
    }

    /// It has to say when: the details can arrive long after the app was
    /// opened again.
    static func sentence(
        _ recorded: Range<Date>, style: Date.IntervalFormatStyle = .init(date: .abbreviated, time: .shortened)
    ) -> String {
        let time = style.format(recorded)
        return L("BerryDB closed unexpectedly (\(time)). The technical details can help in a bug report.")
    }

    private func notice(_ details: CrashDetails) -> some View {
        let text = Self.sentence(details.recorded)
        return WindowNotice(text: text) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
        } action: {
            Button(L("Details…")) { opened = Opened(details: details) }
                .help(L("Shows the details, to read, copy or save them. Nothing is sent."))
            Button(L("Dismiss")) { reports.dismiss(details) }
                .help(L("Deletes the details of this crash."))
        }
        // The details can arrive long after the window opened, and the notice
        // takes no focus.
        .onAppear { AccessibilityNotification.Announcement(text).post() }
    }
}

extension View {
    /// For a view that stays as long as its window: a view that is made anew
    /// loses its turn to show the notice, and the open details.
    /// - Parameter window: the window this view is in.
    func crashNotice(_ reports: CrashReports, in window: @escaping @MainActor () -> NSWindow?) -> some View {
        modifier(CrashNotice(reports: reports, window: window))
    }
}

struct CrashDetailsSheet: View {
    let details: String
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var outcome: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Crash Details")).font(.headline).accessibilityAddTraits(.isHeader)
            Text(L("This is the whole report: the time, versions, the model of the Mac and the place in the code. It holds no SQL, results, connection details, user names or passwords. Nothing is sent. To report the crash, add this text to an issue on GitHub."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            PlanDocumentView(text: details, label: L("Crash Details"))
                .overlay { Rectangle().stroke(Color(nsColor: .separatorColor)) }
            if let outcome {
                Text(verbatim: outcome)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Delete")) {
                    dismiss()
                    onDelete()
                }
                .help(L("Deletes the details of this crash."))
                Spacer()
                Button(L("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Save…")) { save() }
                Button(L("Copy")) {
                    Self.copy(details)
                    tell(L("Details copied."))
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 460, idealWidth: 580, minHeight: 340, idealHeight: 460)
    }

    static func copy(_ details: String, to pasteboard: NSPasteboard = .general) {
        GridCopy.write(details, formulaProtected: false, to: pasteboard)
    }

    static func write(_ details: String, to file: URL) throws {
        try Data(details.utf8).write(to: file, options: .atomic)
    }

    private func save() {
        guard let file = ExportPanel.chooseFile(named: "BerryDB Crash", fileExtension: "txt") else { return }
        do {
            try Self.write(details, to: file)
            tell(L("Details saved."))
        } catch {
            tell(L("The details were not saved.") + " " + error.localizedDescription)
        }
    }

    private func tell(_ text: String) {
        outcome = text
        AccessibilityNotification.Announcement(text).post()
    }
}
