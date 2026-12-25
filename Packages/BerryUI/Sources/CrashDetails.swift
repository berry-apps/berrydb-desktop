import Foundation
import MetricKit
import Observation
import SwiftUI

/// What macOS recorded about a crash, as the plain text that is shown, copied
/// and saved. It is made of a list of known fields. The others are left out,
/// because the message of an exception or a path can quote a statement, a
/// host or the name of the user.
enum CrashDetails {
    /// - Parameter diagnostic: `MXCrashDiagnostic.dictionaryRepresentation()`.
    /// - Returns: nil when the app was ended from outside and did not crash.
    static func text(of diagnostic: [AnyHashable: Any]) -> String? {
        let facts = diagnostic["diagnosticMetaData"] as? [AnyHashable: Any] ?? [:]
        func number(_ key: String) -> Int? { (facts[key] as? NSNumber)?.intValue }
        func word(_ key: String) -> String { facts[key] as? String ?? "?" }
        let signal = number("signal")
        if let signal, [SIGKILL, SIGTERM].contains(Int32(signal)) { return nil }

        var lines = [
            "BerryDB \(word("appVersion")) (\(word("appBuildVersion")))",
            "\(word("osVersion")), \(word("deviceType")), \(word("platformArchitecture"))",
        ]
        if let type = number("exceptionType") { lines.append("Exception type \(type), code \(number("exceptionCode") ?? 0)") }
        if let signal { lines.append("Signal \(signal), \(String(cString: strsignal(Int32(signal))))") }
        // The reason goes on with free text, such as the path of a library.
        if let reason = facts["terminationReason"] as? String, let start = reason.firstMatch(of: #/^Namespace \w+, Code \w+/#) {
            lines.append("Termination: \(start.output)")
        }
        let exception = facts["objectiveCexceptionReason"] as? [AnyHashable: Any]
        if let name = exception?["exceptionName"] as? String, name.wholeMatch(of: #/\w+/#) != nil {
            lines.append("Exception: \(name)")
        }
        return (lines + trace(diagnostic["callStackTree"])).joined(separator: "\n") + "\n"
    }

    /// The thread that crashed, and the identifiers that its addresses belong
    /// to. All threads when macOS does not say which one it was.
    private static func trace(_ tree: Any?) -> [String] {
        let stacks = (tree as? [AnyHashable: Any])?["callStacks"] as? [[AnyHashable: Any]] ?? []
        let crashed = stacks.filter { $0["threadAttributed"] as? Bool == true }
        var lines: [String] = [], binaries: [String: String] = [:]
        for stack in crashed.isEmpty ? stacks : crashed {
            lines += ["", crashed.isEmpty ? "Thread" : "Crashed thread"]
            var next = (stack["callStackRootFrames"] as? [[AnyHashable: Any]] ?? []).first
            var index = 0
            while let frame = next {
                let path = frame["binaryName"] as? String ?? "?"
                let name = path.split(separator: "/").last.map(String.init) ?? "?"
                let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.intValue ?? 0
                lines.append("\(index)  \(name) + \(offset)")
                binaries[name] = frame["binaryUUID"] as? String
                next = (frame["subFrames"] as? [[AnyHashable: Any]])?.first
                index += 1
            }
        }
        guard !binaries.isEmpty else { return lines }
        return lines + ["", "Binaries"] + binaries.sorted { $0.key < $1.key }.map { "\($0.key)  \($0.value)" }
    }
}

/// The details of the last crash, kept in a file until the user dismisses
/// them. macOS hands them over once, some time after the next start.
@MainActor
@Observable
public final class CrashReports: NSObject, MXMetricManagerSubscriber {
    public static let shared = CrashReports()

    private(set) var details: String?
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Shows what an earlier run received and waits for more.
    public func start(in folder: URL) {
        open(in: folder)
        MXMetricManager.shared.add(self)
    }

    func open(in folder: URL) {
        let file = folder.appendingPathComponent("last-crash.txt")
        self.file = file
        details = try? String(contentsOf: file, encoding: .utf8)
    }

    public nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.flatMap { $0.crashDiagnostics ?? [] }
        guard let text = crashes.compactMap({ CrashDetails.text(of: $0.dictionaryRepresentation()) }).last else { return }
        Task { @MainActor in receive(text) }
    }

    func receive(_ text: String) {
        guard defaults.object(forKey: AppPreference.showsCrashDetails) as? Bool ?? true else { return }
        details = text
        if let file { try? Data(text.utf8).write(to: file, options: .atomic) }
    }

    func dismiss() {
        details = nil
        if let file { try? FileManager.default.removeItem(at: file) }
    }
}

/// Says that the last run crashed, above the content of a window.
private struct CrashNotice: ViewModifier {
    let reports: CrashReports
    @AppStorage(AppPreference.showsCrashDetails) private var isOn = true
    @State private var showsDetails = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if isOn, let details = reports.details {
                    notice.sheet(isPresented: $showsDetails) {
                        CrashDetailsSheet(details: details, onDelete: reports.dismiss)
                    }
                }
            }
    }

    private var notice: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(L("BerryDB quit unexpectedly the last time."), systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L("Details…")) { showsDetails = true }
                Button(L("Dismiss")) { reports.dismiss() }
                    .help(L("Deletes the details of the crash."))
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
            Divider()
        }
    }
}

struct CrashDetailsSheet: View {
    let details: String
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Crash Details")).font(.headline)
            Text(L("This is all that BerryDB kept of the crash. It has no SQL, results, connections or passwords, and nothing is sent. Copy or save it to add it to a bug report."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(verbatim: details)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: BerryTheme.Radius.control))
            if let failure {
                Text(failure).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button(L("Delete")) {
                    dismiss()
                    onDelete()
                }
                Spacer()
                Button(L("Copy")) { GridCopy.write(details, formulaProtected: false) }
                Button(L("Save…")) { save() }
                Button(L("Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 440, idealWidth: 560, minHeight: 320, idealHeight: 420)
    }

    private func save() {
        guard let url = ExportPanel.chooseFile(named: "BerryDB Crash", fileExtension: "txt") else { return }
        do {
            try Data(details.utf8).write(to: url, options: .atomic)
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}

extension View {
    func crashNotice(_ reports: CrashReports = .shared) -> some View {
        modifier(CrashNotice(reports: reports))
    }
}
