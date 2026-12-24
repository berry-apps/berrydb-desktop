import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// Two SQL tabs of one pane, shown one after the other as the workspace does.
@MainActor
private final class PaneHost {
    @MainActor
    @Observable
    final class Shown {
        var document: EditorDocument
        init(_ document: EditorDocument) { self.document = document }
    }

    private struct Pane: View {
        let shown: Shown
        var body: some View { EditorTabView(document: shown.document, session: nil, isProduction: false) }
    }

    let shown: Shown
    let window: NSWindow
    let editor: NumberedEditorView

    init(_ document: EditorDocument) throws {
        let shown = Shown(document)
        self.shown = shown
        let root = NSHostingView(rootView: Pane(shown: shown))
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        editor = try #require(Self.editor(in: root))
    }

    private static func editor(in view: NSView) -> NumberedEditorView? {
        (view as? NumberedEditorView) ?? view.subviews.lazy.compactMap(editor).first
    }

    /// Waits until the editor holds the text of `document`.
    func show(_ document: EditorDocument) async throws {
        shown.document = document
        try await wait { self.editor.textView.string == document.text }
        // What a switch sets off wrongly comes right after it.
        try await Task.sleep(nanoseconds: 100_000_000)
        window.layoutIfNeeded()
    }

    func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<300 where !isDone() { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(isDone())
    }
}

@MainActor
@Suite("Switching between SQL tabs", .serialized)
struct EditorTabSwitchTests {
    /// The tabs of a pane share one editor view, which must not take the
    /// commands given in one tab for commands to the other.
    @Test func aCommandOfOneTabDoesNotReachTheOther() async throws {
        let one = EditorDocument(title: "One", text: "select 1;"), two = EditorDocument(title: "Two", text: "select 2;")
        let host = try PaneHost(one)
        one.commentToggleRequestID += 1
        try await host.wait { one.text == "-- select 1;" }
        one.formatRequestID += 1
        one.goToLineRequestID += 1
        try await host.wait { host.editor.goToLineBox != nil }
        try await host.show(two)
        #expect(two.text == "select 2;")
        #expect(host.editor.goToLineBox == nil)
        #expect(host.window.firstResponder === host.editor.textView)
        try await host.show(one)
        #expect(one.text == "-- select 1;")
        #expect(host.editor.goToLineBox == nil)
        // The command still works in the tab it is given in.
        one.commentToggleRequestID += 1
        try await host.wait { one.text == "select 1;" }
        #expect(two.text == "select 2;")
    }

    @Test func undoDoesNotBringTheTextOfAnotherTab() async throws {
        let one = EditorDocument(title: "One", text: "select 1;"), two = EditorDocument(title: "Two", text: "x")
        let host = try PaneHost(one)
        let textView = host.editor.textView
        host.window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 9, length: 0))
        textView.insertText(" -- a note", replacementRange: textView.selectedRange())
        #expect(textView.undoManager?.canUndo == true)
        try await host.show(two)
        #expect(textView.undoManager?.canUndo == false)
        textView.insertText("y", replacementRange: NSRange(location: 1, length: 0))
        #expect(two.text == "xy")
        // The way of the Undo command in the menu.
        #expect(host.window.tryToPerform(Selector(("undo:")), with: nil))
        #expect(two.text == "x")
        #expect(one.text == "select 1; -- a note")
    }

    /// Run sends the text of the document, not that of the view.
    @Test func undoAndRedoReachTheDocument() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.editor.textView
        textView.insertText("select 0; ", replacementRange: NSRange(location: 0, length: 0))
        #expect(document.text == "select 0; select 1;")
        textView.undoManager?.undo()
        #expect(document.text == "select 1;")
        textView.undoManager?.redo()
        #expect(document.text == "select 0; select 1;")
        #expect(textView.string == document.text)
    }

    /// Return would accept a suggestion that nobody typed for.
    @Test func redoSuggestsNothing() async throws {
        let host = try PaneHost(EditorDocument(title: "One", text: ""))
        let textView = host.editor.textView
        host.window.makeFirstResponder(textView)
        textView.insertText("sel", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.completionPopup?.isVisible == true)
        textView.undoManager?.undo()
        #expect(textView.completionPopup?.isVisible == false)
        textView.undoManager?.redo()
        #expect(textView.string == "sel")
        #expect(textView.completionPopup?.isVisible == false)
    }

    @Test func theMenuOffersUndoAfterTyping() throws {
        let host = try PaneHost(EditorDocument(title: "One", text: ""))
        host.window.makeFirstResponder(host.editor.textView)
        let item = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        #expect(!host.window.validateMenuItem(item))
        host.editor.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(host.window.validateMenuItem(item))
    }

    @Test func aTextSetFromOutsideCannotBeUndoneInto() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.editor.textView
        textView.insertText("select 0; ", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.undoManager?.canUndo == true)
        document.text = "x"
        try await host.wait { textView.string == "x" }
        #expect(textView.undoManager?.canUndo == false)
    }

    @Test func theNumbersOfAShortTabAreNotAsWideAsThoseOfALongOne() async throws {
        let short = EditorDocument(title: "Short", text: "select 1;")
        let long = EditorDocument(title: "Long", text: String(repeating: "\n", count: 20_000))
        let host = try PaneHost(short)
        let width = host.editor.gutter.frame.width
        try await host.show(long)
        #expect(host.editor.gutter.frame.width > width)
        try await host.show(short)
        #expect(host.editor.gutter.frame.width == width)
    }

    /// Text that is still being composed is not in the document yet. Drawing
    /// the tab again must not take that for a change from outside.
    @Test func composedTextSurvivesACommandAndAnUpdate() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.editor.textView
        host.window.makeFirstResponder(textView)
        textView.setMarkedText(
            "vieet", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 0)
        )
        document.goToLineRequestID += 1
        try await host.wait { host.editor.goToLineBox != nil }
        #expect(textView.string == "vieetselect 1;")
        host.editor.goToLineBox?.field.currentEditor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        // Another update, now that nothing is composed any more.
        document.autoLimit = nil
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(!textView.hasMarkedText())
        #expect(textView.string == "vieetselect 1;")
        #expect(document.text == "vieetselect 1;")
    }
}
