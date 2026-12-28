import AppKit

extension NSPasteboard {
    /// Replaces what is on the pasteboard with `text`.
    public func copyText(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }
}
