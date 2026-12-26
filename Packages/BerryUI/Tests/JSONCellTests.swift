import AppKit
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The JSON tab of the cell viewer.
@MainActor
@Suite("JSON cells")
struct JSONCellTests {
    private static let stored = #"{"id":12345678901234567890.10,"on":false,"id":2}"#
    private static let shown = "{\n  \"id\": 12345678901234567890.10,\n  \"on\": false,\n  \"id\": 2\n}"

    // MARK: The text

    @Test func aDocumentThatWasOnlyLookedAtIsTheStoredOne() async {
        let json = JSONCellText()
        await json.open(Self.stored)
        #expect(json.text == Self.shown && json.isValid)
        #expect(await json.staged(compact: false) == Self.stored)
        json.text += " "
        json.text = Self.shown
        #expect(json.value == Self.stored)
    }

    @Test func stagesWhatIsShownOrOneLine() async {
        let json = JSONCellText()
        await json.open(Self.stored)
        json.text = Self.shown.replacingOccurrences(of: "false", with: "true")
        #expect(await json.staged(compact: false) == json.text)
        #expect(await json.staged(compact: true) == Self.stored.replacingOccurrences(of: "false", with: "true"))
        // What was typed is laid out anew only when it comes from elsewhere.
        await json.open(json.value)
        #expect(json.text.contains("true"))
    }

    /// One change in a document of one line is a change of one line.
    @Test func aDocumentOfOneLineStaysInOne() {
        #expect(CellViewerSheet.startsCompact(Self.stored))
        #expect(!CellViewerSheet.startsCompact(Self.shown) && !CellViewerSheet.startsCompact("[1]\r\n") && !CellViewerSheet.startsCompact(""))
    }

    /// Two openings overlap when the tab is changed twice.
    @Test func theLastDocumentOpenedIsShown() async throws {
        let json = JSONCellText()
        let long = "[" + Array(repeating: Self.stored, count: 5_000).joined(separator: ",") + "]"
        let first = Task { await json.open(long) }
        try await until { await json.openings == 1 }
        await json.open("[1]")
        await first.value
        #expect(json.isOpen && json.value == "[1]")
    }

    @Test func anInvalidDocumentIsNotStaged() async {
        let json = JSONCellText()
        await json.open(Self.stored)
        json.text = Self.shown.replacingOccurrences(of: "false,", with: "false")
        #expect(!json.isValid)
        #expect(json.problem?.message == L("Line \(4), column \(3): \(JSONText.Problem.Reason.noComma.message)"))
        #expect(await json.staged(compact: false) == nil)
        #expect(await json.staged(compact: true) == nil)
        json.text = Self.shown
        #expect(json.isValid)
    }

    @Test func aNullStartsEmpty() async {
        let json = JSONCellText()
        await json.open("")
        #expect(json.text.isEmpty && json.problem?.reason == .noValue)
        json.text = "{}"
        #expect(await json.staged(compact: false) == "{}")
    }

    /// Several megabytes: laid out and checked off the main thread.
    @Test func aLongDocumentIsCheckedAndShownWithoutColors() async throws {
        let row = #"{"id":1,"name":"abcdefghij","tags":["x","y"]}"#
        let json = JSONCellText()
        await json.open("[" + Array(repeating: row, count: 40_000).joined(separator: ",") + "]")
        #expect(json.text.utf8.count > 3_000_000 && !json.isColored)
        try await until { await json.isValid }
        json.text += "]"
        #expect(!json.isValid)
        try await until { await json.isChecked }
        #expect(json.problem?.reason == .textAfterEnd)
    }

    @Test func everyProblemIsSaidInItsOwnWords() {
        let messages = JSONText.Problem.Reason.allCases.map(\.message)
        #expect(Set(messages).count == messages.count)
    }

    // MARK: The editor

    private func makeEditor(_ text: Binding<String>, isEditable: Bool = true) -> (SQLEditorTextView.Coordinator, NumberedEditorView) {
        let view = SQLEditorTextView(
            text: text, onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
            highlight: JSONSyntaxHighlighter.highlight, isEditable: isEditable, layOut: { JSONText.laidOut($0, .indented) }
        )
        let coordinator = view.makeCoordinator()
        return (coordinator, view.makeEditor(coordinator))
    }

    @Test func formatIsOneStepToUndo() {
        var text = Self.stored
        let (coordinator, editor) = makeEditor(Binding(get: { text }, set: { text = $0 }))
        // Kept for as long as the text view needs its delegate.
        withExtendedLifetime(coordinator) {
            coordinator.performFormat()
            #expect(text == Self.shown)
            coordinator.undoManager.undo()
            #expect(text == Self.stored && editor.textView.string == Self.stored)
            coordinator.undoManager.redo()
            #expect(text == Self.shown)
        }
    }

    @Test func keysTextsNumbersAndWordsHaveColorsOfTheirOwn() {
        let storage = NSTextStorage(string: #"{"a:1" : "b\"1", "c": [-1.5e3, true]"#)
        JSONSyntaxHighlighter.highlight(storage)
        func color(_ part: String) -> NSColor? {
            storage.attribute(.foregroundColor, at: (storage.string as NSString).range(of: part).location, effectiveRange: nil) as? NSColor
        }
        #expect(color("a:1") == SQLSyntaxHighlighter.quotedIdentifierColor && color("\"c") == SQLSyntaxHighlighter.quotedIdentifierColor)
        #expect(color("b\\") == SQLSyntaxHighlighter.stringColor && color("1\",") == SQLSyntaxHighlighter.stringColor)
        #expect(color("-1.5e3") == SQLSyntaxHighlighter.numberColor && color("e3") == SQLSyntaxHighlighter.numberColor)
        #expect(color("true") == SQLSyntaxHighlighter.keywordColor && color("[") == .labelColor)
    }

    @Test func aTextToLookAtCanBeSelectedButNotTyped() {
        let (coordinator, editor) = makeEditor(.constant(Self.stored), isEditable: false)
        withExtendedLifetime(coordinator) { #expect(!editor.textView.isEditable && editor.textView.isSelectable) }
    }

    // MARK: Which cells

    @Test func anArrayOfDocumentsIsNoDocument() {
        #expect(CellTarget.isJSON("jsonb") && CellTarget.isJSON("JSON"))
        #expect(!CellTarget.isJSON("jsonb[]") && !CellTarget.isJSON("text"))
    }

    @Test func tabsFollowTheColumnAndTheText() async {
        func tabs(_ value: BerryValue, _ isJSON: Bool = false) async -> [CellViewerSheet.Tab] {
            let found = await CellViewerSheet.tabs(for: value, isJSONColumn: isJSON)
            return [found.first] + found.tabs
        }
        #expect(await tabs(.json("{}")) == [.json, .text, .json])
        #expect(await tabs(.null, true) == [.json, .text, .json])
        #expect(await tabs(.text("not JSON"), true) == [.json, .text, .json])
        #expect(await tabs(.text(" [1]")) == [.text, .text, .json])
        #expect(await tabs(.text("[1")) == [.text, .text])
        #expect(await tabs(.text("12")) == [.text, .text])
        #expect(await tabs(.null) == [.text, .text])
        #expect(await tabs(.bytes(Data([1]))) == [.hex, .hex])
        #expect(await tabs(.text("[" + String(repeating: "1,", count: 150_000) + "1]")) == [.json, .text, .json])
    }

    @Test func theViewerEditsOnlyRowsThatTakeEdits() async throws {
        let setup = [
            "CREATE TABLE t (id INTEGER PRIMARY KEY, data JSON)", "INSERT INTO t VALUES (1, '\(Self.stored)'), (2, NULL)",
        ]
        try await SQLiteGridFixture.with(setup) { fixture in
            let table = try await fixture.openTable()
            @MainActor func viewer(_ row: Int) throws -> CellViewerSheet {
                let target = CellTarget.from(
                    buffer: table.buffer, row: row, column: 1, overlayValue: table.displayValue(row: row, column: 1), in: table.staging
                )
                return table.viewer(of: try #require(target))
            }
            let first = try viewer(0)
            #expect(first.isJSONColumn)
            let save = try #require(first.onSave)
            #expect(save(Self.shown) == nil)
            #expect(table.displayValue(row: 0, column: 1)?.displayString == Self.shown)
            #expect(table.previewStatements(session: fixture.session).first?.contains(Self.shown) == true)
            let null = try viewer(1)
            #expect(null.isJSONColumn)
            table.addInsertRow()
            let new = try viewer(2)
            #expect(new.onSave != nil)
            table.stageDeleteRows([1])
            let deleted = try viewer(1)
            #expect(deleted.onSave == nil)
            // The sheet stays open with what was typed.
            table.reload(session: fixture.session)
            await table.buffer.waitUntilFinished()
            #expect(save("{}") != nil && table.pendingCount == 0)
        }
        try await SQLiteGridFixture.with(["CREATE TABLE t (data TEXT)", "INSERT INTO t VALUES ('[1]')"]) { fixture in
            let table = try await fixture.openTable()
            let target = try #require(CellTarget.from(buffer: table.buffer, row: 0, column: 0, in: table.staging))
            #expect(table.viewer(of: target).onSave == nil)
        }
    }
}

@MainActor
@Suite("JSON cell pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct JSONCellPictures {
    private static let settings = #"{"theme":"dark","limits":{"rows":1000,"timeout":2.50},"flags":["beta","export"],"admin":false,"note":null}"#

    private func write(_ name: String, _ value: BerryValue, isEditable: Bool = true, isStoredAnew: Bool = false, refusal: String? = nil,
        act: @escaping (NumberedEditorView) -> Void = { _ in }) async throws {
        let sheet = CellViewerSheet(value: value, columnName: "settings", isJSONColumn: true, isJSONStoredAnew: isStoredAnew, onSave: isEditable ? { _ in refusal } : nil)
        try await ViewSnapshot.write("json-\(name)", size: CGSize(width: 680, height: 480), settle: .milliseconds(600), prepare: { view in
            guard isEditable else { return }
            try await GridWindow.untilShown { view.window.flatMap(PaneKeyboard.editor) != nil }
            let editor = try #require(view.window.flatMap(PaneKeyboard.editor))
            act(editor)
            try await Task.sleep(for: .milliseconds(500))
        }, sheet)
    }

    @Test func states() async throws {
        try await write("valid", .json(Self.settings))
        try await write("invalid", .json(Self.settings)) { editor in
            let text = editor.textView
            text.insertText("", replacementRange: (text.string as NSString).range(of: ",", options: .backwards))
        }
        try await write("stored-anew", .json(Self.settings), isStoredAnew: true)
        try await write("read-only", .json(Self.settings), isEditable: false)
        try await write("null", .null)
        try await write("long", .json("[" + Array(repeating: Self.settings, count: 20_000).joined(separator: ",") + "]"))
    }
}
