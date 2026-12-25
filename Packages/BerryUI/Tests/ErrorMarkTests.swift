import AppKit
import BerryDriverKit
import BerryDriverTestKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// The failed statement and the place in it, if known, as the editor marks
/// them.
@MainActor
func marked(in document: EditorDocument) -> [String] {
    guard let mark = document.errorMark else { return [] }
    let text = document.text as NSString
    return [mark.statement, mark.place].compactMap { $0.map(text.substring) }
}

extension FailedStatementTests {
    private static let table = "CREATE TABLE t (id INTEGER PRIMARY KEY)"

    private func failing(_ message: String = "m", at place: ErrorPlace? = nil, hold: HeldStatement? = nil) -> Session {
        var fields = ServerErrorFields()
        fields.place = place
        return session(on: RecordedConnection(
            matching: .contains,
            replies: [.fails("nmae", with: DriverError.queryFailed(message: message, code: nil, fields: fields))],
            hold: hold.map { $0.hold }
        ))
    }

    // MARK: What is marked

    @Test(arguments: [
        ("SELECT 1;\nSELECT 2;\nSELECT id,\n  nmae FROM t;\nSELECT 4;\nSELECT 5", ["SELECT id,\n  nmae FROM t", "nmae"]),
        ("SELECT 'Hà Nội 😀'; SELECT 'e\u{301}😀', nmae FROM t; SELECT 3", ["SELECT 'e\u{301}😀', nmae FROM t", "nmae"]),
        ("SELECT 1;\n-- one 😀\nSELECT * FROM t WHERE ;", ["SELECT * FROM t WHERE", "WHERE"]),
        // SQLite names no place for these.
        ("SELECT 1;\n-- one\nUPDATE t\nSET \"nmae\" = 2; SELECT 3", ["UPDATE t\nSET \"nmae\" = 2"]),
        ("INSERT INTO t VALUES (1), (1)", ["INSERT INTO t VALUES (1), (1)"]),
        ("SELECT 1;\r\n-- one\r\nSELECT 'é😀',\r\n  nmae\r\nFROM t;\r\nSELECT 3", ["SELECT 'é😀',\r\n  nmae\r\nFROM t", "nmae"]),
        ("SELECT 1; SELECT 2", []),
    ] as [(String, [String])])
    func theStatementAndItsPlaceAreMarked(script: String, expected: [String]) async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Mark")
        await run(Self.table, in: document, on: session)
        await run(script, in: document, on: session)
        #expect(marked(in: document) == expected)
    }

    @Test func aSelectionAndAPlanMarkThePlaceInTheText() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Part")
        document.text = "SELECT 'é😀';\nSELECT 2; SELECT nmae, 3"
        document.run(.current(selection: (document.text as NSString).range(of: "SELECT nmae")), on: session)
        await wait { await !document.isRunning }
        #expect(marked(in: document) == ["SELECT nmae", "nmae"])
        document.cursorLocation = document.text.utf16.count
        document.explain(on: session)
        #expect(document.errorMark == nil)
        await wait { await !document.isRunning }
        #expect(marked(in: document) == ["SELECT nmae, 3", "nmae"])
    }

    /// Of the line, only what belongs to the statement.
    @Test func aLineIsMarkedWhenTheServerNamesOnlyThat() async throws {
        let document = EditorDocument(title: "Line")
        await run("SELECT 1; SELECT a,\n  nmae, 1 / 0  \n, 2; SELECT 3", in: document, on: failing(at: .word("", line: 2)))
        #expect(marked(in: document) == ["SELECT a,\n  nmae, 1 / 0  \n, 2", "nmae, 1 / 0"])
        await run("SELECT 1; SELECT nmae; SELECT 3", in: document, on: failing(at: .word("", line: 1)))
        #expect(marked(in: document) == ["SELECT nmae", "SELECT nmae"])
    }

    @Test func theMessageHasNoPassword() async throws {
        let document = EditorDocument(title: "Role")
        await run("ALTER ROLE nmae PASSWORD 'hunter2'", in: document, on: failing("near 'hunter2'"))
        #expect(document.errorMark?.message == "near '\(SQLSecretRedactor.mask)'")
    }

    // MARK: What is not

    /// A lock wait that ran out, a conflict with somebody else, a lost
    /// connection, and what the app or a library refuses to send.
    @Test(arguments: [
        server { $0.isStop = true }, server { $0.code = "25P02" }, server { $0.code = "40P01" }, server { $0.code = "40001" },
        server(1213) { $0.sqlState = "40001" }, server(1205) { $0.severity = 13 },
        server(5) { $0.code = "SQLITE_BUSY" }, server { $0.code = "SQLITE_BUSY_SNAPSHOT" }, server(6) { $0.code = "SQLITE_LOCKED" },
        DriverError.queryFailed(message: "m", code: nil),
        DriverError.connectionLost("m"), DriverError.connectionFailed("m"), DriverError.notConnected,
        DriverError.databaseChanged(expected: "a", current: "b"), DriverError.transactionUndone, DriverError.changeRunning,
        DriverError.commitRolledBack, DriverError.unsupported("m"), DriverError.passwordMasked,
        PlanRefusedOnSessionState.openTransaction, PlanRequestRefused.hasNoPlan,
    ] as [any Error])
    func aStatementWithNothingWrongIsNotMarked(error: any Error) async throws {
        let document = EditorDocument(title: "Right")
        await run("SELECT 1", in: document, on: session(on: RecordedConnection(matching: .contains, replies: [.fails("SELECT", with: error)])))
        #expect(document.failedResult?.failure != nil && document.errorMark == nil)
    }

    nonisolated private static func server(_ code: Int32? = nil, _ change: (inout ServerErrorFields) -> Void) -> DriverError {
        var fields = ServerErrorFields()
        change(&fields)
        return .queryFailed(message: "m", code: code, fields: fields)
    }

    /// Also one that may have been carried out.
    @Test(arguments: ["SELECT nmae", "UPDATE t SET nmae = 1"])
    func aStoppedStatementIsNotMarked(sql: String) async throws {
        let stuck = HeldStatement(), document = EditorDocument(title: "Stopped", text: sql)
        document.run(.all, on: failing(hold: stuck), presenter: GateTestPrompter(.approve))
        await wait { await !document.results.isEmpty }
        document.cancel()
        stuck.release()
        await wait { await !document.isRunning }
        #expect(document.results.map(\.buffer.state) == [.cancelled] && document.errorMark == nil)
    }

    @Test(arguments: [
        ("SELECT 'é😀'; SELECT 0;\nSELECT 1;\nSELECT nmae FROM t;", ["SELECT nmae FROM t", "nmae"]),
        ("SELECT 1;\nSELECT nmae FROM t; SELECT 2", ["SELECT nmae FROM t", "nmae"]),
        ("SELECT 1;\nSELECT nmae FROM t SELECT 2;", []),
        ("SELECT 1;\nSELECT nmae, id FROM t;", []),
        ("SELECT 0;\nSELECT nmae FROM tt;", []),
        ("", []),
    ] as [(String, [String])])
    func aTextEditedDuringTheRunHasNoWrongMark(text: String, expected: [String]) async throws {
        let stuck = HeldStatement(), document = EditorDocument(title: "Edited", text: "SELECT 1;\nSELECT nmae FROM t;")
        document.run(.all, on: failing(at: .scalar(8), hold: stuck))
        await wait { await !document.results.isEmpty }
        document.text = text
        stuck.release()
        await wait { await !document.isRunning }
        #expect(document.failedResult != nil)
        #expect(marked(in: document) == expected)
    }

    @Test func onlyAnotherRunTakesTheMarkOfAnUneditedTextAway() async throws {
        let session = try await sqlite(), document = EditorDocument(title: "Gone")
        await run("SELECT nmae", in: document, on: session)
        document.pane.isCollapsed = true
        #expect(marked(in: document) == ["SELECT nmae", "nmae"])
        document.loadSnapshotResults([(sql: "SELECT 1", columns: ["a"], rows: [["1"]])])
        #expect(document.errorMark == nil)
        await run("SELECT nmae", in: document, on: session)
        document.run(.current(selection: NSRange(location: 0, length: 6)), on: session)
        #expect(document.errorMark == nil)
        await wait { await !document.isRunning }
    }

    // MARK: After an edit

    nonisolated private static let script = "SELECT 1; -- é😀\nSELECT nmae FROM t;\n\nSELECT 3;"

    /// Each is one edit: what is replaced, and by what.
    @Test(arguments: [
        ("SELECT 1", "SELECT 'Hà Nội 😀',\n 1", true), ("SELECT 1", "", true), ("SELECT 1", "SELECT 0;\nSELECT 1", true),
        ("SELECT 3", "SELECT 33", true), ("SELECT 3;", "", true), ("SELECT 3;", "SELECT 3; SELECT 4", true),
        ("\nSELECT nmae", "\n\n  SELECT nmae", true), ("FROM t", "FROM t ", true), (";\n\nSELECT 3", ";\nSELECT 3", true),
        (";\n\nSELECT 3", "; SELECT 2;\n\nSELECT 3", true),
        ("nmae", "name", false), ("SELECT nmae", "xSELECT nmae", false), ("FROM t", "FROM tt", false),
        ("FROM t", "FROM t x", false), (" FROM t", "", false), ("nmae FROM", "nmae  FROM", false),
        // Then this statement goes on, or begins earlier.
        ("t;\n", "t\n", false), ("SELECT 1;", "SELECT 1", false), ("\nSELECT nmae", "\nEXPLAIN SELECT nmae", false),
        (script, "SELECT 9", false), (script, script, true),
    ])
    func theMarkFollowsItsStatementOrGoes(old: String, new: String, isKept: Bool) throws {
        let text = Self.script, statement = "SELECT nmae FROM t", other = text.replacingOccurrences(of: old, with: new)
        let all = try StatementSplitter.split(text, driver: .sqlite), source = try #require(all.first { $0.sql.contains("nmae") })
        let mark = try #require(ErrorMark(source, place: (text as NSString).range(of: "nmae"), among: all, in: text, driver: .sqlite))
        #expect((text as NSString).substring(with: mark.statement) == statement)
        let moved = mark.moved(from: text, to: other)
        #expect((moved != nil) == isKept)
        guard let moved, isKept else { return }
        #expect((other as NSString).substring(with: moved.statement) == statement)
        #expect((other as NSString).substring(with: moved.target) == "nmae")
        // The way back is an edit like any other.
        #expect(moved.moved(from: other, to: text).map { [$0.statement, $0.place] } == [mark.statement, mark.place])
    }

    /// Between copies of it, the mark stays with the one that failed.
    @Test(arguments: [
        ("SELECT 1", "SELECT 10", 1), ("SELECT 1;", "", -9), ("SELECT 2", "SELECT 20", 0), ("SELECT 2;", "", 0),
        ("SELECT 1;SELECT nmae", "SELECT 1;SELECT name", 0), ("SELECT nmae;SELECT 2", "SELECT nmae, 5;SELECT 2", 0),
        // One copy more, and which of them is new cannot be told.
        ("SELECT 1;", "SELECT 1;SELECT nmae;", 0), ("SELECT 2;", "SELECT 2;SELECT nmae;", 0),
    ])
    func theMarkStaysWithItsCopy(old: String, new: String, change: Int) throws {
        let text = "SELECT 1;SELECT nmae;SELECT nmae;SELECT nmae;SELECT 2;"
        let all = try StatementSplitter.split(text, driver: .sqlite)
        let mark = try #require(ErrorMark(all[2], place: nil, among: all, in: text, driver: .sqlite))
        let moved = mark.moved(from: text, to: text.replacingOccurrences(of: old, with: new))
        #expect(moved?.statement == NSRange(location: 21 + change, length: 11))
    }

    /// Text at the start or the end has no other statement to belong to.
    @Test(arguments: [("x", ""), ("", " x"), ("-- x\n", "")])
    func theOnlyStatementTakesWhatIsTypedBesideIt(before: String, after: String) throws {
        let text = "SELECT nmae"
        let source = try #require(try StatementSplitter.split(text, driver: .sqlite).first)
        let mark = try #require(ErrorMark(source, place: nil, among: [source], in: text, driver: .sqlite))
        #expect(mark.moved(from: text, to: before + text + after) == nil)
        let lower = mark.moved(from: text, to: "\n" + text)?.moved(from: "\n" + text, to: "\n" + text + "\n")
        #expect(lower?.statement == NSRange(location: 1, length: 11))
    }

    @Test(arguments: [
        ("SELECT nmae;", "SELECT nmae;\nSELECT 2", true), ("SELECT nmae ;", "SELECT nmae ;x", true),
        ("SELECT nmae;", "SELECT nmae", false), ("SELECT nmae;", "SELECT nmae x;", false), ("SELECT nmae;", "SELECT nmae + 1", false),
    ])
    func whatFollowsTheSemicolonIsNoPartOfTheLastStatement(text: String, edited: String, isKept: Bool) throws {
        let all = try StatementSplitter.split(text, driver: .sqlite)
        let mark = try #require(ErrorMark(all[0], place: nil, among: all, in: text, driver: .sqlite))
        #expect((mark.moved(from: text, to: edited) != nil) == isKept)
    }

    // MARK: In the editor

    private func host(_ text: String, statement: String, place: String, width: CGFloat = 500) throws -> EditorHost {
        let host = EditorHost(text, width: width)
        let range = (text as NSString).range(of: statement)
        var mark = try #require(ErrorMark(
            StatementSplitter.Statement(sql: statement, range: range), place: (text as NSString).range(of: place), among: [], in: text,
            driver: .sqlite
        ))
        mark.message = "no such column"
        host.editor.errorMark = mark
        host.layOut()
        return host
    }

    /// Where TextKit finds the characters of `word`.
    private func frame(of word: String, in host: EditorHost) -> NSRect {
        let screen = host.textView.firstRect(forCharacterRange: host.string.range(of: word), actualRange: nil)
        return host.textView.convert(host.window.convertFromScreen(screen), from: nil)
    }

    @Test func theWordIsUnderlinedBehindLettersOfEverySize() throws {
        let host = try self.host("SELECT 1;\nSELECT 'Hà Nội 😀 e\u{301}', nmae\nFROM t;\n", statement: "SELECT 'Hà Nội 😀 e\u{301}', nmae\nFROM t", place: "nmae")
        let word = frame(of: "nmae", in: host)
        let line = try #require(host.textView.errorUnderlines.first)
        #expect(host.textView.errorUnderlines.count == 1)
        #expect(abs(line.minX - word.minX) < 1 && abs(line.maxX - word.maxX) < 1, "\(line) \(word)")
        #expect(line.minY > word.midY && line.maxY <= word.maxY + 1)
        #expect(host.editor.gutter.error == .init(statement: 2...3, place: 2))
        host.editor.errorMark = nil
        #expect(host.textView.errorUnderlines.isEmpty && host.editor.gutter.error == nil)
    }

    /// A word that is longer than a row has a line up to the end of each.
    @Test func aLongWordIsUnderlinedToTheEndOfItsRow() throws {
        let word = String(repeating: "ừ😀", count: 60), host = try self.host("SELECT \(word)", statement: "SELECT \(word)", place: word)
        let lines = host.textView.errorUnderlines, row = try #require(lines.dropFirst().first)
        #expect(lines.count > 2)
        #expect(row.minX == host.textView.textContainerOrigin.x + 5 && row.width > 400, "\(lines)")
    }

    /// The place is right after the text moved, and only what is on screen
    /// is laid out.
    @Test func theMarkFollowsScrollingInFiftyThousandLines() throws {
        let statement = (1...50_000).map { "SELECT id, name FROM orders WHERE id = \($0)" }.joined(separator: "\n")
        let host = try self.host(statement, statement: statement, place: "id = 25000")
        for line in [40_000, 25_000, 1, 25_000] {
            host.editor.goToLine(line)
            host.layOut()
            let row = host.editor.gutter.lines.first { $0.number == 25_000 }, underline = host.textView.errorUnderlines.first
            #expect((row != nil) == (line == 25_000) && (underline != nil) == (line == 25_000))
            if let row, let underline { #expect(underline.minY > row.minY && underline.maxY <= row.maxY) }
            #expect(host.editor.gutter.error == .init(statement: 1...50_000, place: 25_000))
            host.expectNumbersBesideTheirLines()
        }
        #expect(host.fallbacks == 0)
    }

    @Test func markingLeavesTheTextUndoAndTheColorsAlone() throws {
        let host = EditorHost("SELECT nmae")
        host.select(11)
        host.type(" ")
        final class Edits: NSObject { var count = 0; @objc func count(_ note: Notification) { count += 1 } }
        let edits = Edits()
        NotificationCenter.default.addObserver(
            edits, selector: #selector(Edits.count(_:)), name: NSTextStorage.didProcessEditingNotification, object: host.textView.textStorage
        )
        let source = StatementSplitter.Statement(sql: "SELECT nmae", range: NSRange(location: 0, length: 11))
        host.editor.errorMark = ErrorMark(source, place: NSRange(location: 7, length: 4), among: [], in: host.text, driver: .sqlite)
        host.layOut()
        #expect(!host.textView.errorUnderlines.isEmpty && edits.count == 0)
        host.textView.selectAll(nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(host.textView.writeSelection(to: pasteboard, types: host.textView.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == "SELECT nmae ")
        #expect(pasteboard.types?.contains(.rtf) != true)
        host.textView.undoManager?.undo()
        #expect(host.text == "SELECT nmae")
        #expect(host.textView.undoManager?.canUndo == false)
    }

    @Test func voiceOverAndAPointerFindTheMessage() throws {
        let host = try self.host("SELECT 1;\nSELECT nmae", statement: "SELECT nmae", place: "nmae")
        func notes(_ range: NSRange) throws -> [String] {
            let text = try #require(host.textView.accessibilityAttributedString(for: range))
            var found: [String] = []
            text.enumerateAttribute(.accessibilityAnnotationTextAttribute, in: NSRange(location: 0, length: text.length)) { value, place, _ in
                guard let label = (value as? [[NSAccessibility.AnnotationAttributeKey: Any]])?.first?[.label] as? String else { return }
                found += [(text.string as NSString).substring(with: place), label]
            }
            return found
        }
        #expect(try notes(NSRange(location: 0, length: 21)) == ["nmae", "Error: no such column"])
        #expect(try notes(NSRange(location: 19, length: 2)) == ["ae", "Error: no such column"])
        #expect(try notes(NSRange(location: 0, length: 9)).isEmpty)
        #expect(host.editor.view(host.textView, stringForToolTip: 0, point: .zero, userData: nil) == "no such column")
        #expect(!host.editor.gutter.isAccessibilityElement())
    }

    // MARK: Through the views of a tab

    private func failed(_ text: String) async throws -> EditorDocument {
        let document = EditorDocument(title: "Failed")
        await run(text, in: document, on: try await sqlite())
        return document
    }

    @Test func typingUndoAndACompositionMoveOrRemoveTheMark() async throws {
        let document = try await failed("SELECT 1;\nSELECT nmae;")
        let host = try PaneHost(document), textView = host.editor.textView
        try await host.wait { host.editor.gutter.error == .init(statement: 2...2, place: 2) }
        host.window.makeFirstResponder(textView)
        textView.insertText("SELECT 0;\n", replacementRange: NSRange(location: 0, length: 0))
        try await host.wait { host.editor.gutter.error?.place == 3 }
        textView.undoManager?.undo()
        try await host.wait { host.editor.gutter.error?.place == 2 }
        #expect(document.text == "SELECT 1;\nSELECT nmae;")
        // A word composed in another statement, then one in this.
        textView.setMarkedText("vieet", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 7, length: 0))
        try await host.wait { host.editor.errorMark == document.errorMark }
        #expect(textView.hasMarkedText() && marked(in: document) == ["SELECT nmae", "nmae"])
        textView.insertText("việt", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(document.text == "SELECT việt1;\nSELECT nmae;" && marked(in: document) == ["SELECT nmae", "nmae"])
        let end = document.text.utf16.count - 1
        textView.setMarkedText("ê", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: end, length: 0))
        #expect(document.errorMark == nil)
        try await host.wait { host.editor.gutter.error == nil && textView.errorUnderlines.isEmpty }
        #expect(textView.hasMarkedText() && document.text == "SELECT việt1;\nSELECT nmaeê;")
    }

    @Test func theMarkStaysWithItsTab() async throws {
        let one = try await failed("SELECT nmae"), two = EditorDocument(title: "Two", text: "SELECT nmae")
        let host = try PaneHost(one)
        try await host.wait { !host.editor.textView.errorUnderlines.isEmpty }
        try await host.show(two)
        #expect(host.editor.textView.errorUnderlines.isEmpty && host.editor.gutter.error == nil)
        host.editor.textView.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        try await host.show(one)
        #expect(marked(in: one) == ["SELECT nmae", "nmae"])
        #expect(!host.editor.textView.errorUnderlines.isEmpty)
    }

    @Test func bothPanesOfADocumentShowTheMark() async throws {
        let document = try await failed("SELECT 1;\nSELECT nmae;")
        let one = try PaneHost(document), two = try PaneHost(document)
        for host in [one, two] { try await host.wait { host.editor.gutter.error?.place == 2 } }
        one.editor.textView.insertText("\n", replacementRange: NSRange(location: 0, length: 0))
        for host in [one, two] { try await host.wait { host.editor.gutter.error?.place == 3 } }
        #expect(two.editor.textView.string == document.text)
        two.editor.textView.insertText("x", replacementRange: NSRange(location: document.text.utf16.count - 1, length: 0))
        for host in [one, two] { try await host.wait { host.editor.gutter.error == nil } }
        #expect(one.editor.textView.string == "\nSELECT 1;\nSELECT nmaex;" && document.text == one.editor.textView.string)
    }

    /// The button of the place in the error panel, which is the only one
    /// SwiftUI draws with AppKit there.
    private func placeButton(in host: PaneHost) -> NSButton? {
        host.window.contentView.flatMap { root in
            views(in: root).lazy.compactMap { $0 as? NSButton }.first { !($0 is NSPopUpButton) && $0.enclosingScrollView != nil }
        }
    }

    @Test func thePlaceInThePanelMovesTheCaretInItsPane() async throws {
        let script = String(repeating: "SELECT 1;\n", count: 300) + "SELECT 'é😀', nmae;\n" + String(repeating: "SELECT 1;\n", count: 300)
        let document = try await failed(script)
        let host = try PaneHost(document), other = try PaneHost(document)
        host.window.makeFirstResponder(nil)
        let otherCaret = other.editor.textView.selectedRange()
        try #require(placeButton(in: host)).performClick(nil)
        let place = NSRange(location: (script as NSString).range(of: "nmae").location, length: 0)
        try await host.wait { host.editor.textView.selectedRange() == place }
        #expect(host.window.firstResponder === host.editor.textView)
        #expect(host.editor.visibleLines().contains { $0.number == 301 })
        #expect(!host.editor.textView.errorUnderlines.isEmpty)
        #expect(other.editor.textView.selectedRange() == otherCaret)
        // Its line is known no longer once the statement is edited.
        host.editor.textView.insertText("x", replacementRange: place)
        try await host.wait { placeButton(in: host) == nil }
    }

    @Test func aStatementWithoutAPlaceCanBeGoneTo() async throws {
        let document = try await failed("SELECT 1;\n\n-- one\nCREATE TABLE sqlite_x (a)")
        #expect(document.failurePlace == nil && marked(in: document) == ["CREATE TABLE sqlite_x (a)"])
        let host = try PaneHost(document)
        try await host.wait { host.editor.gutter.error == .init(statement: 4...4, place: 4) }
        #expect(host.editor.textView.errorUnderlines.isEmpty)
        try #require(placeButton(in: host)).performClick(nil)
        try await host.wait { host.editor.textView.selectedRange() == NSRange(location: 18, length: 0) }
    }
}
