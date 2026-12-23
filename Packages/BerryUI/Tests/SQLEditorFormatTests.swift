import AppKit
import SwiftUI
import Testing

@testable import BerryUI

@Suite("SQL editor format")
@MainActor
struct SQLEditorFormatTests {
    /// Runs the Format action on `text`; the text after it, and how often the
    /// editor said that it left the text alone.
    private func format(_ text: String, selection: NSRange? = nil) -> (text: String, refusals: Int) {
        var bound = text
        var refusals = 0
        var editor = SQLEditorTextView(
            text: Binding(get: { bound }, set: { bound = $0 }),
            onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {}
        )
        editor.onFormatRefused = { refusals += 1 }
        let textView = NSTextView()
        textView.string = text
        textView.setSelectedRange(selection ?? NSRange(location: 0, length: 0))
        let coordinator = editor.makeCoordinator()
        coordinator.textView = textView
        coordinator.performFormat()
        #expect(textView.string == bound)
        return (bound, refusals)
    }

    @Test func formatsTheDocumentOrTheSelection() {
        #expect(format("select a from t") == ("SELECT a\nFROM t", 0))
        #expect(format("select 1; select 2", selection: NSRange(location: 10, length: 8)) == ("select 1; SELECT 2", 0))
    }

    @Test func leavesTheTextAloneAndSaysSo() {
        let sql = "select 1 -- the old from t\nfrom t"
        #expect(format("select 'it\\'s  a' from t") == ("select 'it\\'s  a' from t", 1))
        #expect(format(sql, selection: (sql as NSString).range(of: "old from t")) == (sql, 1))
    }
}
