import AppKit

extension NSAccessibility {
    /// Has VoiceOver say `text` now, for a change away from the keyboard focus.
    @MainActor
    static func announce(_ text: String) {
        guard let app = NSApp else { return }
        post(element: app, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}
