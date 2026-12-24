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
        /// Nil while the pane shows a tab of another kind.
        var document: EditorDocument?
        init(_ document: EditorDocument) { self.document = document }
    }

    private struct Pane: View {
        let shown: Shown
        var body: some View {
            if let document = shown.document {
                EditorTabView(document: document, session: nil, isProduction: false)
            } else {
                Text(verbatim: "")
            }
        }
    }

    let shown: Shown
    let window: NSWindow
    let textView: RunnableTextView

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
        textView = try #require(Self.textView(in: root))
    }

    static func textView(in view: NSView) -> RunnableTextView? {
        (view as? RunnableTextView) ?? view.subviews.lazy.compactMap(textView).first
    }

    /// Waits until the editor shows `document`: two can have the same text.
    func show(_ document: EditorDocument) async throws {
        shown.document = document
        try await wait {
            (self.textView.delegate as? SQLEditorTextView.Coordinator)?.documentID == document.id
                && self.textView.string == document.text
        }
        // What a switch sets off wrongly comes right after it.
        try await Task.sleep(nanoseconds: 100_000_000)
        window.layoutIfNeeded()
    }

    /// Puts "vieet" in front of the text, as an input method does until the
    /// word is finished, with its last letters selected.
    func compose() {
        window.makeFirstResponder(textView)
        textView.setMarkedText(
            "vieet", selectedRange: NSRange(location: 3, length: 2), replacementRange: NSRange(location: 0, length: 0)
        )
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
        try await host.show(two)
        #expect(two.text == "select 2;")
        try await host.show(one)
        #expect(one.text == "-- select 1;")
        // The command still works in the tab it is given in.
        one.commentToggleRequestID += 1
        try await host.wait { one.text == "select 1;" }
        #expect(two.text == "select 2;")
    }

    /// A table tab in between makes the editor anew.
    @Test func aCommandDoesNotRunAgainInANewView() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        document.commentToggleRequestID += 1
        try await host.wait { document.text == "-- select 1;" }
        let root = try #require(host.window.contentView)
        host.shown.document = nil
        try await host.wait { PaneHost.textView(in: root) == nil }
        host.shown.document = document
        try await host.wait { PaneHost.textView(in: root) != nil }
        // The wrong change would come with the updates after the first one.
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(document.text == "-- select 1;")
    }

    @Test func undoDoesNotBringTheTextOfAnotherTab() async throws {
        let one = EditorDocument(title: "One", text: "select 1;"), two = EditorDocument(title: "Two", text: "x")
        let host = try PaneHost(one)
        let textView = host.textView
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
        let textView = host.textView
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
        let textView = host.textView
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
        host.window.makeFirstResponder(host.textView)
        let item = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        #expect(!host.window.validateMenuItem(item))
        host.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(host.window.validateMenuItem(item))
    }

    @Test func aTextSetFromOutsideCannotBeUndoneInto() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.textView
        textView.insertText("select 0; ", replacementRange: NSRange(location: 0, length: 0))
        #expect(textView.undoManager?.canUndo == true)
        document.text = "x"
        try await host.wait { textView.string == "x" }
        #expect(textView.undoManager?.canUndo == false)
    }

    /// Run and Save read the document from many places, and use what is shown.
    @Test func composedTextIsInTheDocumentAtOnce() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        host.compose()
        #expect(document.text == "vieetselect 1;")
        // What the input method selects is not a part to run.
        #expect(document.selectedRange.length == 0)
        document.autoLimit = nil
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(host.textView.hasMarkedText())
    }

    @Test func runAndCommandsEndTheComposition() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.textView
        host.compose()
        document.commentToggleRequestID += 1
        try await host.wait { document.text == "-- vieetselect 1;" }
        #expect(!textView.hasMarkedText())
        host.compose()
        var wasComposing: Bool?, selection: NSRange?
        textView.onRunCurrent = { (wasComposing, selection) = (textView.hasMarkedText(), textView.selectedRange()) }
        #expect(textView.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: host.window.windowNumber, context: nil, characters: "r",
            charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15
        ))))
        #expect(wasComposing == false)
        // Not the letters the input method had selected.
        #expect(selection == NSRange(location: 5, length: 0))
        #expect(textView.completionPopup?.isVisible == false)
    }

    /// The way of a Telex word. The editor must not take what it wrote to the
    /// document itself for a text from outside, whenever SwiftUI updates it.
    @Test(arguments: [false, true])
    func anUpdateBetweenTheLettersKeepsTheComposition(withinTheChange: Bool) async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        let textView = host.textView
        func update() {
            document.autoLimit = document.autoLimit == nil ? 100 : nil
            host.window.contentView?.needsLayout = true
            host.window.contentView?.layoutSubtreeIfNeeded()
            host.window.displayIfNeeded()
        }
        if withinTheChange {
            let report = textView.onCompose
            textView.onCompose = { report?(); update() }
        }
        host.window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        for word in ["t", "ti", "tie", "tiê", "tiên", "tiến"] {
            // Every update sets it again, which shows that there was one.
            textView.onRunAll = nil
            textView.setMarkedText(
                word, selectedRange: NSRange(location: (word as NSString).length, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            if !withinTheChange { update() }
            #expect(textView.onRunAll != nil)
            try await Task.sleep(nanoseconds: 20_000_000)
            #expect(textView.hasMarkedText())
            #expect(textView.string == word + "select 1;")
            #expect(document.text == textView.string)
        }
        textView.insertText("tiến ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!textView.hasMarkedText())
        #expect(textView.string == "tiến select 1;")
        #expect(document.text == textView.string)
    }

    /// An input method may clear its text when it is told to drop the word.
    @Test func theFinishedWordIsThereOnceAndGoesInOneUndo() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        host.compose()
        try await host.wait { host.textView.undoManager?.groupingLevel == 0 }
        let discard = try #require(class_getInstanceMethod(
            NSTextInputContext.self, #selector(NSTextInputContext.discardMarkedText)
        ))
        let clear: @convention(block) (NSTextInputContext) -> Void = { context in
            MainActor.assumeIsolated {
                context.client.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
            }
        }
        let original = method_setImplementation(discard, imp_implementationWithBlock(clear))
        host.window.makeFirstResponder(nil)
        method_setImplementation(discard, original)
        #expect(host.textView.string == "vieetselect 1;")
        #expect(document.text == "vieetselect 1;")
        try await host.wait { host.textView.undoManager?.groupingLevel == 0 }
        host.textView.undoManager?.undo()
        #expect(host.textView.string == "select 1;")
        #expect(document.text == "select 1;")
    }

    /// AppKit shows a prediction as composed text, which goes to the document.
    @Test func nothingIsPredictedIntoTheDocument() throws {
        let textView = try PaneHost(EditorDocument(title: "One", text: "")).textView
        #expect(textView.inlinePredictionType == .no)
        #expect(textView.mathExpressionCompletionType == .no)
    }

    /// The second text is the one on screen, so only the tab differs.
    @Test(arguments: ["select 2;", "vieetselect 1;"])
    func composedTextStaysInItsTab(_ other: String) async throws {
        let one = EditorDocument(title: "One", text: "select 1;"), two = EditorDocument(title: "Two", text: other)
        let host = try PaneHost(one)
        host.compose()
        try await host.show(two)
        #expect(!host.textView.hasMarkedText())
        #expect(one.text == "vieetselect 1;")
        #expect(two.text == other)
        host.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(one.text == "vieetselect 1;")
        #expect(two.text == "x" + other)
    }

    @Test func aTextSetFromOutsideWinsOverTheComposition() async throws {
        let document = EditorDocument(title: "One", text: "select 1;")
        let host = try PaneHost(document)
        host.compose()
        document.text = "select 2;"
        try await host.wait { host.textView.string == "select 2;" }
        #expect(!host.textView.hasMarkedText())
        #expect(document.text == "select 2;")
        host.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        #expect(document.text == "xselect 2;")
    }

    @Test func leavingTheEditorKeepsTheWordAndSuggestsNothing() throws {
        let document = EditorDocument(title: "One", text: "")
        let host = try PaneHost(document)
        host.window.makeFirstResponder(host.textView)
        host.textView.setMarkedText(
            "sel", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 0, length: 0)
        )
        host.window.makeFirstResponder(nil)
        #expect(document.text == "sel")
        #expect(!host.textView.hasMarkedText())
        #expect(host.textView.completionPopup?.isVisible == false)
    }

    /// Run falls back to the range the document holds, which must be the one
    /// on screen: in a view made anew, and between tabs with the same text.
    @Test func theSelectionOfTheDocumentIsTheOneOnScreen() async throws {
        let one = EditorDocument(title: "One", text: "select 1;"), two = EditorDocument(title: "Two", text: "select 1;")
        one.selectedRange = NSRange(location: 0, length: 6)
        two.selectedRange = NSRange(location: 0, length: 6)
        let host = try PaneHost(one)
        #expect(one.selectedRange == host.textView.selectedRange())
        try await host.show(two)
        #expect(two.selectedRange == host.textView.selectedRange())
        #expect(two.selectedRange.length == 0)
        host.textView.setSelectedRange(NSRange(location: 0, length: 6))
        two.text = "x"
        try await host.wait { host.textView.string == "x" }
        #expect(two.selectedRange == host.textView.selectedRange())
    }

    /// The Elasticsearch and Qdrant tabs use this view as well.
    @Test(arguments: [false, true])
    func theMongoEditorKeepsTheWord(whenItsTabCloses: Bool) throws {
        final class Script { var text = "" }
        let script = Script()
        let root = NSHostingView(rootView: MongoShellTextView(
            text: Binding(get: { script.text }, set: { script.text = $0 }), onCursorMove: { _ in }, onRun: {}
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let editor = try #require(PaneHost.textView(in: root))
        #expect(editor.inlinePredictionType == .no)
        #expect(editor.mathExpressionCompletionType == .no)
        window.makeFirstResponder(editor)
        editor.setMarkedText(
            "db", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: 0)
        )
        if whenItsTabCloses { root.removeFromSuperview() } else { window.makeFirstResponder(nil) }
        #expect(!editor.hasMarkedText())
        #expect(script.text == "db")
    }
}
