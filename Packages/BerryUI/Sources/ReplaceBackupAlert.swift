import AppKit

/// Asks before a new backup takes the place of an earlier one.
@MainActor
enum ReplaceBackupAlert {
    /// Whether a backup may be written to `url`, which needs no question
    /// where there is none yet.
    static func mayWrite(to url: URL, ask: @MainActor (String) async -> Bool = ReplaceBackupAlert.ask(about:)) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        return await ask(url.lastPathComponent)
    }

    static func ask(about name: String) async -> Bool {
        let alert = make(for: name)
        guard let window = NSApp.keyWindow else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    static func make(for name: String, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(name)” already exists. Replace it?", bundle: bundle)
        alert.informativeText = String(
            localized: "The earlier backup stays until the new one is complete, and is then gone.", bundle: bundle
        )
        let replace = alert.addButton(withTitle: String(localized: "Replace", bundle: bundle))
        replace.keyEquivalent = ""
        replace.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle))
        cancel.keyEquivalent = "\r"
        alert.answerEscape(with: cancel)
        return alert
    }
}
