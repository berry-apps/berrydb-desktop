import AppKit
import UniformTypeIdentifiers

/// Asks where to save a file, on the window in front. Nil when the person
/// cancels.
/// - Parameter name: suggested with its extension (`safeFileName`).
@MainActor
public func chooseSavePlace(named name: String, type: UTType) async -> URL? {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [type]
    panel.nameFieldStringValue = name
    let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { await panel.begin() }
    return answer == .OK ? panel.url : nil
}
