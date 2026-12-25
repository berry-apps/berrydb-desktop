import AppKit
import SwiftUI

/// What the menu bar does in the query editor that has the keyboard. It goes
/// to the view rather than to its tab, because two panes can show one tab.
public enum EditorCommand: CaseIterable, Identifiable {
    case find, replace, next, previous, useSelection
    case larger, smaller, actualSize

    public var id: Self { self }

    var title: String {
        switch self {
        case .find: L("Find…")
        case .replace: L("Find and Replace…")
        case .next: L("Find Next")
        case .previous: L("Find Previous")
        case .useSelection: L("Use Selection for Find")
        case .larger: L("Larger Editor Text")
        case .smaller: L("Smaller Editor Text")
        case .actualSize: L("Editor Text Size from Settings")
        }
    }

    /// The keys other Mac apps use. "Use Selection for Find" has none:
    /// Command-E runs Explain.
    private var shortcut: StoredShortcut? {
        switch self {
        case .find: StoredShortcut(key: "f", modifiers: ["cmd"])
        case .replace: StoredShortcut(key: "f", modifiers: ["cmd", "opt"])
        case .next: StoredShortcut(key: "g", modifiers: ["cmd"])
        case .previous: StoredShortcut(key: "g", modifiers: ["cmd", "shift"])
        case .useSelection: nil
        case .larger: StoredShortcut(key: "+", modifiers: ["cmd"])
        case .smaller: StoredShortcut(key: "-", modifiers: ["cmd"])
        case .actualSize: StoredShortcut(key: "0", modifiers: ["cmd"])
        }
    }

    /// Nil also when the key was given to another command in Settings.
    @MainActor var keyboardShortcut: KeyboardShortcut? {
        shortcut.flatMap { ShortcutStore.shared.isTaken($0) ? nil : $0.keyboardShortcut }
    }

    private var textFinderAction: NSTextFinder.Action? {
        switch self {
        case .find: .showFindInterface
        case .replace: .showReplaceInterface
        case .next: .nextMatch
        case .previous: .previousMatch
        case .useSelection: .setSearchString
        case .larger, .smaller, .actualSize: nil
        }
    }

    /// Goes to the editor around the keyboard focus, which can be in the text
    /// or in the Find bar, and otherwise to the one in the focused pane. A
    /// read-only text such as a plan has the Find bar of AppKit.
    @MainActor func send(in window: NSWindow? = NSApp.keyWindow) {
        guard let window else { return }
        var view = window.firstResponder as? NSView
        while let place = view {
            if let editor = place as? NumberedEditorView { return editor.perform(self) }
            if let action = textFinderAction, let text = (place as? NSScrollView)?.documentView as? NSTextView, text.usesFindBar {
                let item = NSMenuItem()
                item.tag = action.rawValue
                return text.performTextFinderAction(item)
            }
            view = place.superview
        }
        guard let editor = PaneKeyboard.editor(in: window) else { return NSSound.beep() }
        editor.perform(self)
    }
}
