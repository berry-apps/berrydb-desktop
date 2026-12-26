import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Format in the SQL editor")
struct SQLEditorFormatTests {
    /// An editor holding `text`, without a window.
    @MainActor
    private final class Editor {
        var text: String
        private(set) var reports: [FormatNotice?] = []
        let textView = NSTextView()
        private var coordinator: SQLEditorTextView.Coordinator?

        init(_ text: String, driver: DriverID?) {
            self.text = text
            textView.isRichText = false
            textView.string = text
            let view = SQLEditorTextView(
                text: Binding(get: { self.text }, set: { self.text = $0 }),
                onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
                driver: driver, onFormat: { self.reports.append($0) }
            )
            coordinator = view.makeCoordinator()
            coordinator?.textView = textView
        }

        func format(selecting part: String? = nil) {
            if let part { textView.setSelectedRange((textView.string as NSString).range(of: part)) }
            coordinator?.performFormat()
        }
    }

    @Test func formatsByTheRulesOfTheConnectedEngine() {
        let editor = Editor("select [Order  Details] from t -- note\nwhere a = 1", driver: .sqlserver)
        editor.format()
        #expect(editor.text == "SELECT [Order  Details]\nFROM t -- note\nWHERE a = 1")
        #expect(editor.textView.string == editor.text)
    }

    @Test func formatsTheSelectionAndKeepsItSelected() {
        let editor = Editor("select  1;\nselect a  from t;\nselect  2", driver: .postgres)
        editor.format(selecting: "select a  from t")
        #expect(editor.text == "select  1;\nSELECT a\nFROM t;\nselect  2")
        #expect((editor.text as NSString).substring(with: editor.textView.selectedRange()) == "SELECT a\nFROM t")
    }

    /// Run executes the statement the caret is in, so a caret that kept its
    /// offset while the text before it grew would run another one.
    @Test func keepsTheCaretInItsStatement() {
        let sql = "delete from t where a=1 and b=2;\nselect  a,b from u"
        for (part, expected) in [("select", "SELECT a"), ("b from u", "b\nFROM u"), (" from u", "\nFROM u")] {
            let editor = Editor(sql, driver: .postgres)
            editor.textView.setSelectedRange(NSRange(location: (sql as NSString).range(of: part).location, length: 0))
            editor.format()
            let caret = editor.textView.selectedRange()
            #expect(caret.length == 0)
            #expect((editor.text as NSString).substring(from: caret.location).hasPrefix(expected))
        }
    }

    @Test func formatIsOneUndoStep() throws {
        let sql = "select a,b from t where a=1 and b=2;\nselect  1"
        let editor = EditorHost(sql)
        editor.coordinator.performFormat()
        #expect(editor.text != sql)
        try #require(editor.textView.undoManager).undo()
        #expect(editor.text == sql)
        #expect(editor.textView.string == sql)
        #expect(editor.textView.undoManager?.canUndo == false)
    }

    @Test func aStatementLeftAsItIsIsReportedWithTheOthersFormatted() {
        let routine = "create function f() returns int as $$ select  1 $$ language sql"
        let editor = Editor("select  1;\n\(routine);", driver: .postgres)
        editor.format()
        #expect(editor.text == "SELECT 1;\n\(routine);")
        #expect(editor.reports == [FormatNotice(reason: .routine, othersFormatted: true)])
    }

    @Test func leavesTheTextAloneWhenItCannotBeFormatted() {
        let sql = "select  'a from t"
        let editor = Editor(sql, driver: .postgres)
        editor.format()
        #expect(editor.text == sql)
        #expect(editor.textView.string == sql)
    }

    @Test func reportsWhyTheTextWasLeftAloneAndThatALaterFormatWorked() {
        let editor = Editor("select 'a from t", driver: .postgres)
        editor.format()
        editor.textView.string = "select 'a' from t"
        editor.format()
        #expect(editor.reports == [FormatNotice(reason: .unterminated, othersFormatted: false), nil])
    }

    /// Leaving a tab drops its editor view and coming back makes a new one,
    /// which must not take the last Toggle Comment for a new one.
    @Test func aTabShownAgainDoesNotToggleCommentsAgain() async throws {
        let document = EditorDocument(title: "Script", text: "select 1;")
        document.commentToggleRequestID = 1
        let root = NSHostingView(rootView: EditorTabView(document: document, session: nil, confirmReread: { $0() }))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(document.text == "select 1;")
        window.contentView = nil
    }

    /// AppKit selects the word under a right click, which is no statement.
    @Test func aRightClickShowsTheTablesOfItsStatementOrOfTheSelection() throws {
        let text = "SELECT 1;\nSELECT * FROM orders o JOIN customers c ON c.id = o.id"
        let view = RunnableTextView(usingTextLayoutManager: true)
        view.isRichText = false
        view.string = text
        var shown = 0
        var editor = SQLEditorTextView(text: .constant(text), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {})
        editor.onShowTables = { shown += 1 }
        let coordinator = editor.makeCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 100)
        window.contentView = view
        defer { window.contentView = nil }
        // Before that, a click hits the end of the text.
        view.layoutSubtreeIfNeeded()

        func range(_ part: String) -> NSRange { (text as NSString).range(of: part) }
        func choose(at part: String, selecting selection: NSRange?) throws {
            if let selection { view.setSelectedRange(selection) }
            let place = view.firstRect(forCharacterRange: NSRange(location: range(part).location + 2, length: 1), actualRange: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown, location: window.convertPoint(fromScreen: NSPoint(x: place.midX, y: place.midY)), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            let menu = try #require(view.menu(for: event))
            let index = try #require(menu.items.firstIndex { $0.title == L("Show Tables as Diagram") })
            let paste = try #require(menu.items.firstIndex { $0.action == #selector(NSText.paste(_:)) })
            #expect(index > paste)
            let item = menu.items[index]
            _ = item.target?.perform(item.action)
        }

        try choose(at: "orders", selecting: NSRange(location: 0, length: 0))
        #expect(shown == 1 && view.selectedRange().length == 0)
        #expect(NSLocationInRange(view.selectedRange().location, range("orders")))
        // The menu was closed the last time, and the word is still selected.
        view.setSelectedRange(range("orders"))
        try choose(at: "orders", selecting: nil)
        #expect(shown == 2 && view.selectedRange().length == 0)

        let chosen = range("FROM orders o")
        try choose(at: "orders", selecting: chosen)
        #expect(shown == 3 && view.selectedRange() == chosen)
        // Beside it, the click counts again.
        try choose(at: "customers", selecting: chosen)
        #expect(shown == 4 && view.selectedRange().length == 0)
    }

    @Test func everyReasonIsTranslated() throws {
        func texts(_ language: String) throws -> [String] {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            return [.unterminated, .backslash, .meaningWouldChange, .routine, .timeLimit].map {
                formatRefusalText($0, driver: .postgres, bundle: bundle)
            } + [formatRefusalText(.meaningWouldChange, driver: nil, bundle: bundle)]
        }
        let english = try texts("en"), vietnamese = try texts("vi")
        #expect(Set(english).count == 6)
        #expect(Set(vietnamese).count == 6)
        #expect(Set(english).isDisjoint(with: vietnamese))
    }
}
