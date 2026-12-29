import AppKit
import SwiftUI

/// Shows the input of a cell beside it. Return stages the answer, Tab stages
/// it and goes to the next cell, Escape leaves the cell as it was, and a click
/// elsewhere stages what was typed, as it does for a text cell. The buttons
/// and the calendar have keys of their own, which `CellInputModel.keys` names:
/// the focus stays in the text, since macOS moves it to a button only where
/// the user has turned that on.
@MainActor
final class CellInputPopover: NSObject, NSPopoverDelegate {
    enum End {
        case accepted, cancelled, next, previous
        /// The user went on elsewhere.
        case left
    }

    /// The one that is open. Only one can have the keyboard.
    private(set) static var open: CellInputPopover?

    let model: CellInputModel
    private let popover = NSPopover()
    private let onEnd: (End) -> Void
    private weak var owner: NSWindow?
    private var monitor: Any?
    private var end: End?

    init(_ model: CellInputModel, onEnd: @escaping (End) -> Void) {
        self.model = model
        self.onEnd = onEnd
    }

    func show(at place: NSRect, of view: NSView) {
        owner = view.window
        let content = CellInputView(model: model, accept: { [weak self] in self?.accept(.accepted) }, take: { [weak self] in self?.take($0) })
        popover.contentViewController = NSHostingController(rootView: content)
        popover.behavior = .transient
        popover.delegate = self
        Self.open = self
        popover.show(relativeTo: place, of: view, preferredEdge: .maxY)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let key = event.keyCode, modifiers = event.modifierFlags, number = event.windowNumber
            // The letter the key has in a menu, also on a keyboard of another
            // script.
            let letter = event.characters(byApplyingModifiers: .command)
            let isHandled = MainActor.assumeIsolated {
                guard let self, let window = self.popover.contentViewController?.view.window, window.windowNumber == number
                else { return false }
                // An input method takes these keys for the text it composes.
                if window.isComposingText { return false }
                return self.handle(key, modifiers, letter: letter)
            }
            return isHandled ? nil : event
        }
    }

    /// Whether the input is that of a grid in `window`, or in `window` itself.
    func belongs(to window: NSWindow) -> Bool {
        owner === window || popover.contentViewController?.view.window === window
    }

    /// Takes a key only with the modifiers it is named with, so that the keys
    /// of the menu and of the text keep their meaning. The three letters are
    /// taken in every input: what is a key in one cell must not run a command
    /// of the menu in the next. A list has a line for each of them.
    func handle(_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = [], letter: String? = nil) -> Bool {
        let held = modifiers.intersection([.command, .control, .option, .shift])
        if held == [.control, .command] {
            switch letter {
            case "n": if model.takesNull, !model.isList || model.references != nil { take(.null) }
            case "u": if model.defaultName != nil, !model.isList || model.references != nil { take(.useDefault) }
            case "t": if model.hasCalendar { model.enterToday() }
            default: return false
            }
            return true
        }
        if held == .shift, keyCode == 48 {
            accept(.previous)
            return true
        }
        guard held.isEmpty else { return false }
        switch keyCode {
        case 36, 76: accept(.accepted)
        case 48: accept(.next)
        case 53: close(.cancelled)
        case 125 where model.isList: model.move(by: 1)
        case 126 where model.isList: model.move(by: -1)
        case 126 where model.hasCalendar: model.step(.day, by: 1)
        case 125 where model.hasCalendar: model.step(.day, by: -1)
        case 116 where model.hasCalendar: model.step(.month, by: 1)
        case 121 where model.hasCalendar: model.step(.month, by: -1)
        default: return false
        }
        return true
    }

    private func take(_ answer: CellInputModel.Answer) {
        if model.take(answer) { close(.accepted) }
    }

    private func accept(_ end: End) {
        if model.accept() { return close(end) }
        if model.isWaiting { model.whenFound = { [weak self] in self?.accept(end) } }
    }

    func close(_ end: End) {
        self.end = end
        popover.close()
        // A popover that is not on the screen tells nobody that it closed.
        ended()
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool { end != nil || model.finish() }

    func popoverDidClose(_ notification: Notification) { ended() }

    private func ended() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        // It can also go with its view, without having been asked.
        if end == nil { _ = model.finish() }
        model.references?.close()
        if Self.open === self { Self.open = nil }
        onEnd(end ?? .left)
    }
}

extension NSWindow {
    /// Whether an input method composes a text in the field with the keyboard,
    /// and needs the keys for it.
    var isComposingText: Bool { (firstResponder as? NSTextView)?.hasMarkedText() == true }

    /// Whether a text has the keyboard, in a list or anywhere else.
    func isTyping(inList: Bool) -> Bool {
        guard let text = firstResponder as? NSText else { return false }
        return (text.enclosingScrollView?.documentView is NSTableView) == inList
    }
}
