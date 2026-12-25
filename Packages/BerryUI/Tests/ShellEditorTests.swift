import AppKit
import BerryDataSourceKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
private final class Tab {
    let view: AnyView
    let text: () -> String
    let setText: (String) -> Void

    init(_ kind: ShellEditorTests.Kind, _ text: String) {
        switch kind {
        case .mongo:
            let state = MongoShellTabState(title: "Shell", text: text)
            view = AnyView(MongoShellTabView(
                state: state, session: nil, isProduction: false, collections: [], onApplyWrites: Self.refuse
            ))
            (self.text, setText) = ({ state.text }, { state.text = $0 })
        case .qdrant:
            let state = QdrantQueryTabState(title: "Q", rawJSON: text)
            state.mode = .json
            view = AnyView(QdrantQueryTabView(
                state: state, session: nil, isProduction: false, collections: [], onApplyWrites: Self.refuse
            ))
            (self.text, setText) = ({ state.rawJSON }, { state.rawJSON = $0 })
        case .elasticsearch:
            let state = ElasticsearchQueryTabState(title: "E", rawJSON: text)
            view = AnyView(ElasticsearchQueryTabView(
                state: state, session: nil, isProduction: false, collections: [], onApplyWrites: Self.refuse
            ))
            (self.text, setText) = ({ state.rawJSON }, { state.rawJSON = $0 })
        }
    }

    static func refuse(_ changes: [DataSourceChangeSet]) async -> DataSourceBatchOutcome {
        DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
    }
}

@MainActor
private final class Host {
    @MainActor
    @Observable
    final class Shown {
        var tab: Tab
        init(_ tab: Tab) { self.tab = tab }
    }

    private struct Pane: View {
        let shown: Shown
        var body: some View { shown.tab.view }
    }

    let shown: Shown
    let window: NSWindow
    let textView: RunnableTextView

    init(_ tab: Tab) throws {
        shown = Shown(tab)
        let root = NSHostingView(rootView: Pane(shown: shown))
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        func textView(in view: NSView) -> RunnableTextView? {
            (view as? RunnableTextView) ?? view.subviews.lazy.compactMap(textView).first
        }
        self.textView = try #require(textView(in: root))
        window.makeFirstResponder(self.textView)
    }

    func type(_ text: String) async throws {
        textView.insertText(text, replacementRange: NSRange(location: 0, length: 0))
        try await wait { self.textView.undoManager?.groupingLevel == 0 }
    }

    func compose(_ text: String) {
        textView.setMarkedText(
            text, selectedRange: NSRange(location: 0, length: text.utf16.count),
            replacementRange: textView.hasMarkedText() ? textView.markedRange() : NSRange(location: 0, length: 0)
        )
    }

    func wait(until isDone: () -> Bool) async throws {
        for _ in 0..<3_000 where !isDone() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(isDone())
    }
}

/// The editor of the MongoDB, Qdrant and Elasticsearch tabs. Two tabs of one
/// kind in a pane share its text view.
@MainActor
@Suite("Editor of the document shells", .serialized)
struct ShellEditorTests {
    enum Kind: CaseIterable { case mongo, qdrant, elasticsearch }

    @Test(arguments: Kind.allCases)
    func undoAndRedoReachTheScript(kind: Kind) async throws {
        let tab = Tab(kind, "{ }")
        let host = try Host(tab)
        try await host.type("a")
        #expect(tab.text() == "a{ }")
        host.textView.undoManager?.undo()
        #expect(host.textView.string == "{ }")
        #expect(tab.text() == "{ }")
        host.textView.undoManager?.redo()
        #expect(tab.text() == "a{ }")
    }

    @Test(arguments: Kind.allCases)
    func undoDoesNotBringTheTextOfAnotherTab(kind: Kind) async throws {
        let one = Tab(kind, "{ }"), two = Tab(kind, "[ ]")
        let host = try Host(one)
        try await host.type("a")
        host.shown.tab = two
        try await host.wait { host.textView.string == "[ ]" }
        #expect(host.textView.undoManager?.canUndo == false)
        host.textView.undoManager?.undo()
        #expect(two.text() == "[ ]")
        #expect(one.text() == "a{ }")
    }

    @Test(arguments: Kind.allCases)
    func composedTextIsInTheScriptAndStaysInItsTab(kind: Kind) async throws {
        let one = Tab(kind, "{ }"), two = Tab(kind, "[ ]")
        let host = try Host(one)
        host.compose("vie")
        #expect(one.text() == "vie{ }")
        host.compose("viee")
        #expect(host.textView.hasMarkedText())
        #expect(one.text() == "viee{ }")
        host.shown.tab = two
        try await host.wait { host.textView.string == "[ ]" }
        #expect(!host.textView.hasMarkedText())
        #expect(two.text() == "[ ]")
        #expect(one.text() == "viee{ }")
    }

    @Test(arguments: Kind.allCases)
    func aTextSetFromOutsideCannotBeUndoneInto(kind: Kind) async throws {
        let tab = Tab(kind, "{ }")
        let host = try Host(tab)
        try await host.type("a")
        tab.setText("[ ]")
        try await host.wait { host.textView.string == "[ ]" }
        #expect(host.textView.undoManager?.canUndo == false)
    }

    /// The numbers belong to the SQL editor.
    @Test func theScriptStartsAtTheEdgeOfTheEditor() throws {
        let host = try Host(Tab(.mongo, "db.users.find();"))
        let scrollView = try #require(host.textView.enclosingScrollView)
        #expect(scrollView.convert(scrollView.bounds, to: nil).minX == 0)
        #expect(host.textView.currentLineBand == nil)
    }

    @Test(arguments: Kind.allCases) func theTabIsSearchedAndSetLikeAnSQLEditor(_ kind: Kind) async throws {
        let tab = Tab(kind, #"{"a": 1, "a": 2}"#)
        let host = try Host(tab)
        try #require(PaneKeyboard.editor(in: host.window)).lastFind = LastFind()
        EditorCommand.find.send(in: host.window)
        let finder = try #require(PaneKeyboard.editor(in: host.window)?.finder)
        finder.bar.set(FindQuery(text: "\"a\""), replacement: "\"b\"")
        finder.queryChanged()
        try await host.wait { finder.matches.count == 2 && host.textView.findHighlights.count == 2 }
        finder.replaceAll()
        try await host.wait { tab.text() == #"{"b": 1, "b": 2}"# }
        // Nothing waits in between, so no other test sees the change.
        let settings = EditorSettings.shared, style = settings.style
        settings.style.size = 21
        #expect(host.textView.font?.pointSize == 21)
        settings.style = style
        #expect(host.textView.font?.pointSize == CGFloat(style.size))
    }
}
