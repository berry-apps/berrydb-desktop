import AppKit

extension NSSavePanel {
    /// Shows the panel, an open panel as well, on the window in front. Nil
    /// when the person cancels.
    public func chosenPlace() async -> URL? {
        let answer = if let window = NSApp.keyWindow { await beginSheetModal(for: window) } else { await begin() }
        return answer == .OK ? url : nil
    }
}
