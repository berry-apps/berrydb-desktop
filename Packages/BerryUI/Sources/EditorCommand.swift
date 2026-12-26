import AppKit
import SwiftUI

/// What the menu bar does in the query editor that has the keyboard. It goes
/// to the view rather than to its tab, because two panes can show one tab.
/// A diagram answers the commands that look for something.
enum EditorCommand: CaseIterable, Identifiable {
    case find, replace, next, previous, useSelection
    case larger, smaller, actualSize

    var id: Self { self }

    /// With the key other Mac apps use. "Use Selection for Find" has none:
    /// Command-E runs Explain.
    private var item: (title: String, key: String, modifiers: [String]) {
        switch self {
        case .find: (L("Find…"), "f", ["cmd"])
        case .replace: (L("Find and Replace…"), "f", ["cmd", "opt"])
        case .next: (L("Find Next"), "g", ["cmd"])
        case .previous: (L("Find Previous"), "g", ["cmd", "shift"])
        case .useSelection: (L("Use Selection for Find"), "", [])
        case .larger: (L("Larger Editor Text"), "+", ["cmd"])
        case .smaller: (L("Smaller Editor Text"), "-", ["cmd"])
        case .actualSize: (L("Editor Text Size from Settings"), "0", ["cmd"])
        }
    }

    var title: String { item.title }

    /// Nil also when the key was given to another command in Settings.
    @MainActor var keyboardShortcut: KeyboardShortcut? {
        let shortcut = StoredShortcut(key: item.key, modifiers: item.modifiers)
        return ShortcutStore.shared.isTaken(shortcut) ? nil : shortcut.keyboardShortcut
    }

    /// Goes to the editor around the keyboard focus, which can be in the text
    /// or in the Find bar, and otherwise to the one in the focused pane.
    @MainActor func send(in window: NSWindow? = NSApp.keyWindow) {
        guard let window else { return }
        var view = window.firstResponder as? NSView
        while let place = view, !(place is NumberedEditorView) { view = place.superview }
        if let editor = view as? NumberedEditorView ?? PaneKeyboard.editor(in: window) { return editor.perform(self) }
        guard let diagram = PaneKeyboard.diagram(in: window) else { return NSSound.beep() }
        switch self {
        case .find: diagram.onFind()
        case .next: diagram.onStep(false)
        case .previous: diagram.onStep(true)
        case .replace, .useSelection, .larger, .smaller, .actualSize: NSSound.beep()
        }
    }
}
