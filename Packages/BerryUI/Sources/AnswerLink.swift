import AppKit
import BerryDiagram

/// Opens a link of an answer once the person has seen where it leads. The
/// words of a link are chosen by the assistant and can name another place.
@MainActor
enum AnswerLink {
    /// False for an address that no click opens.
    static func ask(about url: URL, confirm: @MainActor (URL) -> Void = AnswerLink.confirm) -> Bool {
        guard TextLink.opens(url) else { return false }
        confirm(url)
        return true
    }

    /// A sheet, so an answer that still arrives is not held up.
    static func confirm(_ url: URL) {
        let alert = question(about: url)
        guard let window = NSApp.keyWindow else {
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
            return
        }
        alert.beginSheetModal(for: window) { answer in
            if answer == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    static func question(about url: URL, bundle: Bundle = berryModuleBundle) -> NSAlert {
        let alert = NSAlert()
        // The host apart from the address, where a name before an @ or a long
        // path can look like it.
        let host = url.host(percentEncoded: false) ?? ""
        alert.messageText = host.isEmpty
            ? String(localized: "Open this address?", bundle: bundle)
            : String(localized: "Open a page on “\(host)”?", bundle: bundle)
        alert.informativeText = String(
            localized: "The link is from an answer of the assistant. This is its whole address:", bundle: bundle
        )
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 84)
        scroll.borderType = .bezelBorder
        scroll.scrollerStyle = .legacy
        if let address = scroll.documentView as? NSTextView {
            address.isEditable = false
            address.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            address.string = url.absoluteString
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "Open", bundle: bundle))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel", bundle: bundle))
        // AppKit gives Escape to a button titled "Cancel" in English only.
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }
}
