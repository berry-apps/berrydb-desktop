import AppKit
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@Suite("Search in the text of an editor")
struct FindQueryTests {
    private func found(_ query: FindQuery, in text: String, within scope: NSRange? = nil) throws -> [String] {
        try query.matches(in: text, within: scope).map { "\($0.location):" + (text as NSString).substring(with: $0) }
    }

    @Test func caseCountsOnlyWhenItIsAskedFor() throws {
        #expect(try found(FindQuery(text: "id"), in: "id ID") == ["0:id", "3:ID"])
        #expect(try found(FindQuery(text: "id", matchesCase: true), in: "id ID") == ["0:id"])
        #expect(try found(FindQuery(text: "ĐƠN"), in: "đơn hàng") == ["0:đơn"])
    }

    @Test func wholeWordsLeaveOutPartsOfNames() throws {
        let query = FindQuery(text: "id", wholeWords: true)
        #expect(try found(query, in: "id order_id id2 (id) idé t.id") == ["0:id", "17:id", "27:id"])
        #expect(try found(FindQuery(text: "a|b", wholeWords: true, isExpression: true), in: "a ab b") == ["0:a", "5:b"])
        // A name need not begin or end with a letter.
        #expect(try found(FindQuery(text: "@id", wholeWords: true), in: "@id @id2") == ["0:@id"])
    }

    @Test func aTextIsFoundAsItIsWritten() throws {
        #expect(try found(FindQuery(text: "a.b(*)"), in: "axb(*) a.b(*)") == ["7:a.b(*)"])
        #expect(try found(FindQuery(text: "\\Ex"), in: "\\Ex") == ["0:\\Ex"])
    }

    /// Both forms look the same, and file names of macOS come in the second.
    @Test func lettersWithMarksAreFoundInBothForms() throws {
        let one = "tiếng Việt".precomposedStringWithCanonicalMapping, other = "tiếng Việt".decomposedStringWithCanonicalMapping
        try #require(one.utf16.count != other.utf16.count)
        for text in [one, other] {
            #expect(try FindQuery(text: text).matches(in: one + " " + other).count == 2)
            #expect(try FindQuery(text: "Vi").matches(in: text).count == 1)
            #expect(try FindQuery(text: "e").matches(in: text).isEmpty)
        }
    }

    @Test func theScopeKeepsWhatStandsAroundIt() throws {
        let text = "order_id id id"
        #expect(try found(FindQuery(text: "id", wholeWords: true), in: text, within: NSRange(location: 6, length: 5)) == ["9:id"])
        #expect(try found(FindQuery(text: "^\\w", isExpression: true), in: "ab\ncd", within: NSRange(location: 1, length: 4)) == ["3:c"])
    }

    @Test(arguments: ["(", "[a", "a)(b", "*", "\\"])
    func aWrongExpressionIsAnError(_ text: String) {
        #expect(throws: (any Error).self) { try FindQuery(text: text, wholeWords: true, isExpression: true).matches(in: "a b") }
    }

    @Test func allMatchesAreReplacedInOneText() throws {
        func replaced(_ query: FindQuery, _ text: String, _ new: String, scope: NSRange? = nil) throws -> String {
            guard let result = try query.replacingAll(in: text, within: scope, with: new) else { return text }
            return (text as NSString).replacingCharacters(in: result.range, with: result.text)
        }
        #expect(try replaced(FindQuery(text: "id", wholeWords: true), "id, order_id, ID", "key") == "key, order_id, key")
        // Only an expression has groups and escapes.
        #expect(try replaced(FindQuery(text: "a"), "a😀a", "$1\\n") == "$1\\n😀$1\\n")
        let pair = FindQuery(text: "(\\w+)=(\\w+)", isExpression: true)
        #expect(try replaced(pair, "x=1, y=2", "$2=$1") == "1=x, 2=y")
        #expect(try replaced(pair, "x=1", "$1\\$2\\\\") == "x$2\\")
        #expect(try replaced(pair, "x=1", "[$7]") == "[]")
        // In an expression a line break, a tab and a return can be written,
        // and a second backslash keeps the letter.
        #expect(try replaced(FindQuery(text: "(\\w+), ", isExpression: true), "a, b, c", "$1,\\n") == "a,\nb,\nc")
        #expect(try replaced(pair, "x=1", "$1\\t\\r\\\\n\\$") == "x\t\r\\n$")
        #expect(try pair.replacement(at: NSRange(location: 0, length: 3), in: "x=1", with: "$2\\n") == "1\n")
        #expect(try replaced(FindQuery(text: "^", isExpression: true), "a\nb", "-- ") == "-- a\n-- b")
        #expect(try replaced(FindQuery(text: "a"), "a a a a", "b", scope: NSRange(location: 2, length: 3)) == "a b b a")
        #expect(try FindQuery(text: "z").replacingAll(in: "a", with: "b") == nil)
    }

    /// Every way of dividing the letters is tried before the expression can
    /// say that nothing matches, which takes years for forty of them.
    @Test func anExpressionThatDoesNotEndIsGivenUp() async throws {
        final class Outcome: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Bool?
            var isTimeout: Bool? {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let outcome = Outcome(), text = String(repeating: "a", count: 40) + "b"
        Task.detached {
            do {
                _ = try FindQuery(text: "(a+)+$", isExpression: true).matches(in: text, limit: .milliseconds(300))
                outcome.isTimeout = false
            } catch {
                outcome.isTimeout = !(error is CancellationError)
            }
        }
        for _ in 0..<15_000 where outcome.isTimeout == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(outcome.isTimeout == true)
    }
}

@MainActor
@Suite("Find bar of the editors", .serialized, .oneKeyboard)
struct EditorFindTests {
    private func open(_ host: EditorHost, _ command: EditorCommand = .find) throws -> EditorFinder {
        host.editor.perform(command)
        host.layOut()
        return try #require(host.editor.finder)
    }

    private func finish(_ finder: EditorFinder, _ location: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<30_000 where finder.isSearching { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(!finder.isSearching, sourceLocation: location)
    }

    private func type(_ text: String, into field: NSTextField) throws {
        field.selectText(nil)
        let editor = try #require(field.currentEditor())
        if text.isEmpty { editor.doCommand(by: #selector(NSResponder.deleteBackward(_:))) } else { editor.insertText(text) }
    }

    private func press(_ key: Selector, in field: NSTextField) throws {
        if field.currentEditor() == nil { field.selectText(nil) }
        try #require(field.currentEditor()).doCommand(by: key)
    }

    private func finder(_ host: EditorHost, _ text: String) async throws -> EditorFinder {
        let finder = try open(host)
        try type(text, into: finder.bar.field)
        try await finish(finder)
        host.layOut()
        return finder
    }

    private func frames(_ host: EditorHost, _ kind: FindHighlight.Kind) -> [NSRect] {
        host.textView.findHighlights.filter { $0.kind == kind }.map(\.frame)
    }

    // MARK: Finding

    @Test func typingShowsHowManyThereAreAndGoesToTheFirst() async throws {
        let host = EditorHost("SELECT id, order_id FROM t WHERE id = 1")
        let finder = try await finder(host, "id")
        #expect(finder.bar.status.stringValue == "1 of 3")
        #expect(host.textView.selectedRange() == NSRange(location: 7, length: 0))
        #expect(frames(host, .match).count == 2 && frames(host, .current).count == 1)
        #expect(host.window.firstResponder === finder.bar.field.currentEditor())
        // The longer word starts at the same place.
        try type("id, o", into: finder.bar.field)
        try await finish(finder)
        #expect(finder.bar.status.stringValue == "1 of 1")
        #expect(host.textView.selectedRange().location == 7)
    }

    @Test func returnGoesOnAndAround() async throws {
        let host = EditorHost("a b a b a")
        let finder = try await finder(host, "a")
        for location in [4, 8, 0] {
            try press(#selector(NSResponder.insertNewline(_:)), in: finder.bar.field)
            #expect(host.textView.selectedRange() == NSRange(location: location, length: 0))
        }
        for location in [8, 4] {
            host.editor.perform(.previous)
            #expect(host.textView.selectedRange().location == location)
        }
        // From where the caret was put, not from the last match.
        host.select(1)
        host.editor.perform(.next)
        #expect(host.textView.selectedRange().location == 4)
        host.select(3)
        host.editor.perform(.previous)
        #expect(host.textView.selectedRange().location == 0)
        #expect(host.window.firstResponder === finder.bar.field.currentEditor())
    }

    @Test func aMatchFarAwayIsScrolledTo() async throws {
        let host = EditorHost(String(repeating: "SELECT 1;\n", count: 5_000) + "SELECT đích;")
        _ = try await finder(host, "đích")
        host.layOut()
        let place = try #require(frames(host, .current).first)
        #expect(host.textView.visibleRect.contains(place))
    }

    @Test func noMatchAndAWrongExpressionAreSaid() async throws {
        let host = EditorHost("SELECT 1")
        let finder = try await finder(host, "x(")
        #expect(finder.bar.status.stringValue == "No matches")
        finder.bar.replaceField.stringValue = "y"
        #expect(!finder.bar.replaceEvery.isEnabled && !finder.bar.next.isEnabled)
        finder.bar.expression.performClick(nil)
        try await finish(finder)
        #expect(finder.bar.status.stringValue == "Invalid expression")
        finder.replaceAll()
        try await finish(finder)
        finder.replace()
        try await finish(finder)
        #expect(host.text == "SELECT 1" && host.textView.undoManager?.canUndo == false)
        try type("", into: finder.bar.field)
        #expect(finder.bar.status.stringValue == "" && host.textView.findHighlights.isEmpty)
    }

    @Test func escapeClosesTheBarAndLeavesTheCaretAtTheMatch() async throws {
        let host = EditorHost("a b a")
        let finder = try await finder(host, "a")
        finder.go(.forward)
        try press(#selector(NSResponder.cancelOperation(_:)), in: finder.bar.field)
        host.layOut()
        #expect(host.editor.finder == nil && finder.bar.superview == nil)
        #expect(host.window.firstResponder === host.textView)
        #expect(host.textView.selectedRange() == NSRange(location: 4, length: 0))
        #expect(host.textView.findHighlights.isEmpty)
        #expect(host.editor.scrollView.frame.minY == 0)
        // Also from the text, and Find Next brings the last search back.
        host.editor.perform(.next)
        let again = try #require(host.editor.finder)
        try await finish(again)
        #expect(host.textView.selectedRange().location == 0)
        #expect(host.window.firstResponder === host.textView)
        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: host.window.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        host.textView.keyDown(with: escape)
        #expect(host.editor.finder == nil)
    }

    @Test func theSelectionBecomesTheSearch() async throws {
        let host = EditorHost("a.b axb a.b")
        host.editor.lastFind.query.isExpression = true
        host.select(0, 3)
        let finder = try open(host, .useSelection)
        try await finish(finder)
        #expect(finder.matches.map(\.location) == [0, 8])
        #expect(host.window.firstResponder !== finder.bar.field.currentEditor() || finder.bar.field.currentEditor() == nil)
    }

    // MARK: Replacing

    @Test func replaceAllIsOneStepOfUndo() async throws {
        let host = EditorHost(String(repeating: "SELECT id, order_id; -- đơn\n", count: 300))
        host.select(0)
        host.type("id ")
        try await host.endUndoStep()
        let before = host.text
        let finder = try await finder(host, "id")
        finder.bar.wholeWords.performClick(nil)
        try await finish(finder)
        #expect(finder.matches.count == 301)
        try type("mã_số", into: finder.bar.replaceField)
        finder.bar.replaceEvery.performClick(nil)
        try await finish(finder)
        let after = before.replacingOccurrences(of: "id,", with: "mã_số,").replacingOccurrences(of: "id SEL", with: "mã_số SEL")
        #expect(host.text == after)
        #expect(finder.bar.status.stringValue == "301 replaced")
        // The caret stands at the first place.
        #expect(host.textView.selectedRange() == NSRange(location: 0, length: 0))
        host.layOut()
        host.expectNumbersBesideTheirLines()
        try await host.endUndoStep()
        host.textView.undoManager?.undo()
        #expect(host.text == before && host.textView.string == before)
        // Run would send only what is selected.
        #expect(host.textView.selectedRange().length == 0)
        host.textView.undoManager?.redo()
        #expect(host.text == after)
        #expect(host.textView.selectedRange().length == 0)
        #expect(host.fallbacks == 0)
        #expect(!host.coordinator.popup.isVisible)
    }

    @Test func theTextBelowTheBarIsStillDrawn() async throws {
        let host = EditorHost("SELECT id FROM orders;\nSELECT id FROM items;")
        let finder = try await finder(host, "items")
        let editor = host.editor, bitmap = try #require(editor.bitmapImageRepForCachingDisplay(in: editor.bounds))
        editor.cacheDisplay(in: editor.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsHigh) / editor.bounds.height
        // The first line, which has neither the caret nor a match.
        let line = try #require(editor.visibleLines().first)
        let top = finder.bar.frame.maxY + line.minY
        var colors: Set<[Int]> = []
        for y in Int(top * scale)..<Int((top + line.height) * scale) {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                colors.insert([color.redComponent, color.greenComponent, color.blueComponent].map { Int($0 * 255) })
            }
        }
        #expect(finder.bar.frame.height > 0 && colors.count > 1)
    }

    /// Run sends a selection in place of the whole text. With TextKit 1 the
    /// undo that the text view records selects the text it puts back: a
    /// statement without its WHERE.
    @Test(arguments: [false, true]) func runSendsTheWholeTextAfterReplacingAndItsUndo(_ hasLeftTextKit2: Bool) async throws {
        let script = "DELETE FROM orders WHERE id = 7;\nDELETE FROM items WHERE order_id = 7;"
        let host = EditorHost(script)
        if hasLeftTextKit2 { _ = host.textView.layoutManager }
        #expect(host.fallbacks == (hasLeftTextKit2 ? 1 : 0))
        host.select(0, 18)
        #expect(try host.run() == NSRange(location: 0, length: 18))
        let finder = try await finder(host, "DELETE FROM")
        // A match is shown with a caret before it, not selected.
        #expect(try host.run() == nil)
        for step in [EditorCommand.next, .previous] {
            host.editor.perform(step)
            #expect(try host.run() == nil)
        }
        #expect(host.textView.selectedRange().location == 0)
        try type("SELECT * FROM", into: finder.bar.replaceField)
        // One match first, then all that are left.
        for button in [finder.bar.replaceOne, finder.bar.replaceEvery] {
            button.performClick(nil)
            try await finish(finder)
            try await host.endUndoStep()
            #expect(try host.run() == nil)
        }
        let replaced = script.replacingOccurrences(of: "DELETE FROM", with: "SELECT * FROM")
        #expect(host.text == replaced && host.textView.string == replaced)
        for text in [script.replacingOccurrences(of: "DELETE FROM orders", with: "SELECT * FROM orders"), script] {
            host.textView.undoManager?.undo()
            #expect(host.text == text && host.textView.string == text)
            #expect(try host.run() == nil)
        }
        #expect(host.textView.undoManager?.canUndo == false)
        for _ in 0..<2 {
            host.textView.undoManager?.redo()
            #expect(try host.run() == nil)
        }
        #expect(host.text == replaced && host.textView.undoManager?.canRedo == false)
    }

    /// The first match is shown with a caret, which takes a selection away
    /// that was made to run one statement of several.
    @Test func closingGivesBackTheSelectionThatFindingTookAway() async throws {
        let chosen = NSRange(location: 0, length: 22)
        func expect(
            _ expected: NSRange?, after act: (EditorHost, EditorFinder) -> Void, _ location: SourceLocation = #_sourceLocation
        ) async throws {
            let host = EditorHost("SELECT id FROM orders;\nDELETE FROM orders;")
            host.window.makeFirstResponder(host.textView)
            host.select(chosen.location, chosen.length)
            let finder = try await finder(host, "orders")
            try type("items", into: finder.bar.replaceField)
            #expect(host.textView.selectedRange() == NSRange(location: 15, length: 0), sourceLocation: location)
            act(host, finder)
            try await finish(finder)
            host.editor.closeFind()
            let ran = try host.run()
            #expect(ran == expected, sourceLocation: location)
        }
        try await expect(chosen) { _, _ in }
        try await expect(chosen) { _, finder in finder.bar.inSelection.performClick(nil) }
        // Not after a step, a replacement, an edit or a caret put elsewhere.
        try await expect(nil) { host, _ in host.editor.perform(.next) }
        try await expect(nil) { _, finder in finder.bar.replaceOne.performClick(nil) }
        try await expect(nil) { host, _ in host.type("x") }
        try await expect(nil) { host, _ in host.select(3) }
        // A selection made while the bar is open is the one to give back.
        let later = NSRange(location: 23, length: 19)
        try await expect(later) { host, finder in
            host.select(later.location, later.length)
            finder.bar.wholeWords.performClick(nil)
        }
    }

    @Test func replaceEndsAWordThatIsStillBeingComposed() async throws {
        let host = EditorHost("a a")
        let finder = try await finder(host, "a")
        try type("b", into: finder.bar.replaceField)
        host.window.makeFirstResponder(host.textView)
        host.textView.setMarkedText("vieet", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 3, length: 0))
        try #require(host.textView.hasMarkedText())
        // The input method is told to drop its word while the text is still
        // the one it knows. Without that the text view alone ends the word,
        // after the replacement and without a word to the input method.
        let discard = try #require(class_getInstanceMethod(NSTextInputContext.self, #selector(NSTextInputContext.discardMarkedText)))
        let textView = host.textView
        var texts: [String] = []
        let record: @convention(block) (NSTextInputContext) -> Void = { _ in
            MainActor.assumeIsolated { texts.append(textView.string) }
        }
        let original = method_setImplementation(discard, imp_implementationWithBlock(record))
        finder.bar.replaceOne.performClick(nil)
        method_setImplementation(discard, original)
        #expect(texts.first == "a avieet")
        #expect(!host.textView.hasMarkedText())
        #expect(host.text == "b avieet" && host.textView.string == host.text)
    }

    /// The step of Replace stands between two steps of the text view.
    @Test(arguments: [false, true]) func typingAndReplacingAreUndoneInTurn(_ hasLeftTextKit2: Bool) async throws {
        let host = EditorHost("DELETE FROM orders WHERE id = 7;")
        if hasLeftTextKit2 { _ = host.textView.layoutManager }
        host.window.makeFirstResponder(host.textView)
        host.select(0)
        host.type("-- x\n")
        try await host.endUndoStep()
        let finder = try await finder(host, "DELETE FROM")
        try type("SELECT * FROM", into: finder.bar.replaceField)
        finder.bar.replaceOne.performClick(nil)
        try await finish(finder)
        try await host.endUndoStep()
        #expect(host.textView.undoManager?.undoActionName == "Replace")
        host.editor.closeFind()
        host.select(host.string.length)
        host.type(" -- y")
        try await host.endUndoStep()
        #expect(host.text == "-- x\nSELECT * FROM orders WHERE id = 7; -- y")
        for text in ["-- x\nSELECT * FROM orders WHERE id = 7;", "-- x\nDELETE FROM orders WHERE id = 7;", "DELETE FROM orders WHERE id = 7;"] {
            #expect(host.textView.undoManager?.canUndo == true)
            host.textView.undoManager?.undo()
            #expect(host.text == text && host.textView.string == text)
            #expect(try host.run() == nil)
        }
        #expect(host.textView.undoManager?.canUndo == false)
    }

    // MARK: The bar

    /// Whether a control is drawn with a color, and not in grays alone. The
    /// picture is asked, because this bezel takes no `contentTintColor`.
    private func isColored(_ control: NSView) throws -> Bool {
        let bitmap = try #require(control.bitmapImageRepForCachingDisplay(in: control.bounds))
        control.cacheDisplay(in: control.bounds, to: bitmap)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let parts = [color.redComponent, color.greenComponent, color.blueComponent]
                if color.alphaComponent > 0.5, parts.max()! - parts.min()! > 0.15 { return true }
            }
        }
        return false
    }

    @Test func aToggleThatIsOnLooksAndReadsDifferent() async throws {
        let host = EditorHost("a a")
        let finder = try await finder(host, "a")
        let toggles = [finder.bar.matchCase, finder.bar.wholeWords, finder.bar.expression, finder.bar.inSelection]
        // What VoiceOver reads is the cell: a toggle with its state.
        func states() -> [Int?] { toggles.map { ($0.cell?.accessibilityValue() as? NSNumber)?.intValue } }
        for toggle in toggles { #expect(toggle.cell?.accessibilitySubrole() == .toggle) }
        #expect(states() == [0, 0, 0, 0])
        let off = try toggles.map(isColored)
        #expect(off == [false, false, false, false])
        host.select(0, 3)
        finder.bar.inSelection.performClick(nil)
        finder.bar.wholeWords.performClick(nil)
        let on = try toggles.map(isColored)
        #expect(on == [false, true, false, true])
        #expect(states() == [0, 1, 0, 1])
        finder.bar.inSelection.performClick(nil)
        let offAgain = try isColored(finder.bar.inSelection)
        #expect(!offAgain)
        // Also when it is set from what was searched for last.
        host.editor.closeFind()
        let reopened = try isColored(open(host).bar.wholeWords)
        #expect(reopened)
    }

    /// As wide as a pane of a split window can get narrow.
    @Test func aNarrowPaneKeepsTheOptionsAndTheSteps() async throws {
        let host = EditorHost("a a", width: 340)
        let finder = try await finder(host, "a"), bar = finder.bar
        bar.isReplacing = true
        host.layOut()
        for control in [bar.field, bar.status, bar.matchCase, bar.wholeWords, bar.expression, bar.inSelection, bar.previous, bar.next] as [NSView] {
            #expect(control.window != nil && bar.bounds.contains(control.convert(control.bounds, to: bar)))
        }
        #expect(bar.field.frame.width >= 80 && bar.status.stringValue == "1 of 2")
        // A longer text is cut short and does not push the buttons out.
        bar.expression.performClick(nil)
        try type("(", into: bar.field)
        try await finish(finder)
        host.layOut()
        for control in [bar.status, bar.inSelection, bar.previous, bar.next] as [NSView] {
            #expect(control.window != nil && bar.bounds.contains(control.convert(control.bounds, to: bar)))
        }
        #expect(bar.status.stringValue == "Invalid expression" && bar.status.toolTip == "Invalid expression")
        #expect(bar.status.frame.width < bar.status.intrinsicContentSize.width)
    }

    /// The second row is narrower than the first and must not make it give
    /// up room that it has.
    @Test func aWidePaneShowsTheWholeStatus() async throws {
        let host = EditorHost("a a", width: 720)
        let bar = try await finder(host, "x").bar
        bar.isReplacing = true
        host.layOut()
        #expect(bar.status.stringValue == "No matches" && bar.status.frame.width >= bar.status.intrinsicContentSize.width)
    }

    @Test func aLongSearchSaysSoAndEndsWithItsEditor() async throws {
        let host = EditorHost(String(repeating: "a", count: 40) + "b")
        let finder = try open(host)
        // Each search has a limit that a busy machine cannot turn into the
        // other case: far away, or reached at once.
        finder.limit = .seconds(600)
        finder.bar.expression.performClick(nil)
        try type("(a+)+$", into: finder.bar.field)
        for _ in 0..<15_000 where finder.bar.status.stringValue.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(finder.isSearching && finder.bar.status.stringValue == "Searching…")
        finder.limit = .milliseconds(50)
        try type("(a+)+c", into: finder.bar.field)
        for _ in 0..<15_000 where finder.isSearching { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(!finder.isSearching && finder.bar.status.stringValue == "Search took too long")
        #expect(finder.matches.isEmpty && !finder.bar.replaceEvery.isEnabled)
        // The tab or the window closes while the next search runs.
        finder.limit = .seconds(600)
        try type("(a+)+$", into: finder.bar.field)
        #expect(finder.isSearching)
        SQLEditorTextView.dismantleNSView(host.editor, coordinator: host.coordinator)
        #expect(!finder.isSearching)
    }

    @Test func replaceGoesFromMatchToMatch() async throws {
        let host = EditorHost("aa aa aa")
        let finder = try await finder(host, "a")
        try type("aaa", into: finder.bar.replaceField)
        // What was put in is not replaced again, also while the search of the
        // changed text is still to come.
        for text in ["aaaa aa aa", "aaaaaa aa aa", "aaaaaa aaaa aa"] {
            try press(#selector(NSResponder.insertNewline(_:)), in: finder.bar.replaceField)
            #expect(host.text == text)
        }
        #expect(host.textView.selectedRange().location == 10)
        try await finish(finder)
        #expect(finder.bar.status.stringValue == "10 of 12")
    }

    @Test func onlyTheSelectionIsReplaced() async throws {
        let host = EditorHost("a a\na a\na a")
        host.select(4, 4)
        let finder = try await finder(host, "a")
        // Going to the first match took the selection away, but it is meant.
        #expect(host.textView.selectedRange().length == 0)
        finder.bar.inSelection.performClick(nil)
        try await finish(finder)
        host.layOut()
        #expect(finder.matches.map(\.location) == [4, 6] && finder.current == 0)
        #expect(frames(host, .scope).count == 1)
        // Around at the end of the selection, not of the text.
        for location in [6, 4] {
            host.editor.perform(.next)
            #expect(host.textView.selectedRange().location == location)
        }
        try type("bcd", into: finder.bar.replaceField)
        finder.replaceAll()
        try await finish(finder)
        #expect(host.text == "a a\nbcd bcd\na a")
        // The scope has grown with what was put in, and moves with the text.
        #expect(finder.scope == NSRange(location: 4, length: 8))
        host.select(0)
        host.type("xx")
        #expect(finder.scope == NSRange(location: 6, length: 8))
    }

    @Test func anEmptySelectionCannotBeSearched() throws {
        let host = EditorHost("a a")
        let finder = try open(host)
        #expect(!finder.bar.inSelection.isEnabled)
        host.select(0, 1)
        #expect(finder.bar.inSelection.isEnabled)
    }

    // MARK: Staying right

    @Test func matchesFollowTheTextWhileItIsTyped() async throws {
        let host = EditorHost("ab ab\nab")
        let finder = try await finder(host, "ab")
        #expect(finder.current == 0)
        host.select(2)
        host.type("x")
        // Moved at once, before the text has been searched again.
        #expect(finder.isSearching && finder.matches.map(\.location) == [0, 4, 7])
        #expect(host.textView.findHighlights.count == 3)
        host.select(5)
        host.type("\n")
        #expect(finder.matches.map(\.location) == [0, 8])
        try await finish(finder)
        #expect(finder.matches.map(\.location) == [0, 8] && finder.current == 0)
        // The caret stays with who types.
        #expect(host.textView.selectedRange().location == 6)
        host.textView.undoManager?.undo()
        try await finish(finder)
        #expect(finder.matches.count == 3)
    }

    @Test func findingErrorsAndColorsDoNotTouchEachOther() async throws {
        let host = EditorHost("SELECT nmae FROM t")
        let statement = try #require(ErrorMark(
            .init(sql: host.text, range: NSRange(location: 0, length: 18)), place: NSRange(location: 7, length: 4), among: [], in: host.text, driver: .sqlite
        ))
        host.editor.errorMark = statement
        host.layOut()
        let underlines = host.textView.errorUnderlines
        let color = host.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        try #require(!underlines.isEmpty && color == SQLSyntaxHighlighter.keywordColor)
        let finder = try await finder(host, "e")
        #expect(host.textView.errorUnderlines == underlines)
        #expect(host.textView.findHighlights.count == 3)
        host.coordinator.highlight(host.textView)
        host.editor.errorMark = nil
        host.layOut()
        #expect(host.textView.findHighlights.count == 3)
        host.editor.errorMark = statement
        host.layOut()
        finder.bar.field.stringValue = ""
        finder.queryChanged()
        #expect(host.textView.errorUnderlines == underlines)
        #expect(host.textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == color)
        #expect(host.textView.textStorage?.attribute(.backgroundColor, at: 7, effectiveRange: nil) == nil)
    }

    @Test(arguments: [false, true]) func anotherTabIsSearchedForTheSame(_ hasLeftTextKit2: Bool) async throws {
        let one = EditorDocument(title: "One", text: "a a"), two = EditorDocument(title: "Two", text: "a a a")
        let host = try PaneHost(one)
        if hasLeftTextKit2 { _ = host.editor.textView.layoutManager }
        host.editor.lastFind = LastFind()
        host.editor.perform(.find)
        let finder = try #require(host.editor.finder)
        try type("a", into: finder.bar.field)
        try await finish(finder)
        finder.bar.offersSelection = true
        try await host.show(two)
        try await host.wait { !finder.isSearching && finder.matches.count == 3 }
        #expect(finder.current == nil && finder.scope == nil)
        // Replacing changes the tab the way typing does.
        try type("b", into: finder.bar.replaceField)
        finder.replaceAll()
        try await host.wait { two.text == "b b b" }
        #expect(one.text == "a a")
        // The menu and the toolbar run what the tab holds as selected. With
        // TextKit 1 the undo that the text view records would select here.
        host.editor.textView.undoManager?.undo()
        try await host.wait { two.text == "a a a" }
        #expect(two.selectedRange.length == 0)
    }

    @Test func theSelectionOfOneTabIsNotTheScopeOfAnother() async throws {
        let one = EditorDocument(title: "One", text: "a a\na a"), two = EditorDocument(title: "Two", text: "a a\na a")
        let host = try PaneHost(one)
        host.editor.lastFind = LastFind()
        host.editor.textView.setSelectedRange(NSRange(location: 4, length: 3))
        host.editor.perform(.replace)
        let finder = try #require(host.editor.finder)
        try type("a", into: finder.bar.field)
        try await finish(finder)
        finder.bar.inSelection.performClick(nil)
        try await finish(finder)
        #expect(finder.scope == NSRange(location: 4, length: 3) && finder.bar.inSelection.state == .on)
        try await host.show(two)
        try await host.wait { !finder.isSearching && finder.matches.count == 4 }
        // The toggle says what Replace All is going to do.
        #expect(finder.scope == nil && finder.bar.inSelection.state == .off && !finder.bar.inSelection.isEnabled)
        try type("b", into: finder.bar.replaceField)
        finder.bar.replaceEvery.performClick(nil)
        try await host.wait { two.text == "b b\nb b" }
        #expect(one.text == "a a\na a" && two.isDirty && !one.isDirty)
    }

    /// The menu and the toolbar run what the tab holds as selected, and so
    /// does Command-R when the text view has only a caret.
    @Test(arguments: [false, true]) func theTabHoldsNoSelectionAfterReplacing(_ hasLeftTextKit2: Bool) async throws {
        let text = "DELETE FROM orders WHERE id = 7;\nDELETE FROM items;"
        let document = EditorDocument(title: "One", text: text)
        let host = try PaneHost(document), other = try PaneHost(document)
        for editor in [host.editor, other.editor] where hasLeftTextKit2 { _ = editor.textView.layoutManager }
        host.editor.lastFind = LastFind()
        host.window.makeFirstResponder(host.editor.textView)
        host.editor.perform(.replace)
        let finder = try #require(host.editor.finder)
        try type("orders", into: finder.bar.field)
        try type("sales", into: finder.bar.replaceField)
        try await finish(finder)
        // Selected after the search, around its only match.
        host.editor.textView.setSelectedRange(NSRange(location: 0, length: 18))
        #expect(document.selectedRange == NSRange(location: 0, length: 18))
        func expectCaret(_ expected: String, _ location: SourceLocation = #_sourceLocation) async throws {
            try await host.wait { document.text == expected && other.editor.textView.string == expected }
            #expect(document.selectedRange.length == 0, sourceLocation: location)
            #expect(host.editor.textView.selectedRange().length == 0 && other.editor.textView.selectedRange().length == 0, sourceLocation: location)
            // The other pane has the same tab and none of its steps.
            #expect(other.editor.textView.undoManager?.canUndo == false, sourceLocation: location)
        }
        finder.bar.replaceOne.performClick(nil)
        let once = text.replacingOccurrences(of: "orders", with: "sales")
        try await expectCaret(once)
        try type("DELETE FROM", into: finder.bar.field)
        try type("SELECT * FROM", into: finder.bar.replaceField)
        try await finish(finder)
        host.editor.textView.setSelectedRange(NSRange(location: 0, length: 17))
        finder.bar.replaceEvery.performClick(nil)
        let twice = once.replacingOccurrences(of: "DELETE FROM", with: "SELECT * FROM")
        try await expectCaret(twice)
        for expected in [once, text] {
            host.editor.textView.undoManager?.undo()
            try await expectCaret(expected)
        }
        for expected in [once, twice] {
            host.editor.textView.undoManager?.redo()
            try await expectCaret(expected)
        }
    }

    /// Replace All puts its text together on another thread. What it was
    /// making for one tab must not arrive in the next.
    @Test func aReplaceAllThatIsNotDoneStaysOutOfTheNextTab() async throws {
        let long = String(repeating: "SELECT id FROM orders WHERE id = 1; -- đơn\n", count: 20_000)
        let one = EditorDocument(title: "One", text: long), two = EditorDocument(title: "Two", text: "id id")
        let host = try PaneHost(one)
        host.editor.lastFind = LastFind()
        host.editor.perform(.replace)
        let finder = try #require(host.editor.finder)
        try type("id", into: finder.bar.field)
        try type("key", into: finder.bar.replaceField)
        try await finish(finder)
        finder.replaceAll()
        #expect(finder.isSearching)
        try await host.show(two)
        try await host.wait { !finder.isSearching }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(two.text == "id id" && host.editor.textView.string == "id id")
        #expect(one.text == long || one.text == long.replacingOccurrences(of: "id", with: "key"))
        #expect(two.selectedRange.length == 0 && host.editor.textView.undoManager?.canUndo == false)
    }

    // MARK: Which editor

    @Test func theBarOpensInTheHalfWithTheKeyboard() throws {
        let one = EditorHost("a"), two = EditorHost("a")
        let split = NSSplitView(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        split.isVertical = true
        let window = NSWindow(contentRect: split.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for host in [one, two] {
            host.window.contentView = nil
            split.addArrangedSubview(host.editor)
        }
        window.contentView = split
        window.makeFirstResponder(two.textView)
        EditorCommand.find.send(in: window)
        #expect(one.editor.finder == nil && two.editor.finder != nil)
        // The keyboard is in the bar now, which belongs to the same half.
        EditorCommand.replace.send(in: window)
        #expect(one.editor.finder == nil && two.editor.finder?.bar.isReplacing == true)
        window.makeFirstResponder(nil)
        EditorCommand.find.send(in: window)
        #expect(one.editor.finder != nil)
    }

    @Test func theFindCommandsTakeNoKeyThatIsInUse() {
        #expect(EditorCommand.useSelection.keyboardShortcut == nil)
        let store = ShortcutStore.shared
        #expect(store.isTaken(StoredShortcut(key: "f", modifiers: ["ctrl", "cmd"])))
        #expect(!store.isTaken(StoredShortcut(key: "f", modifiers: ["cmd"])))
        #expect(EditorCommand.allCases.filter { $0.keyboardShortcut == nil } == [.useSelection])
    }

    @Test func theBarIsTranslated() throws {
        func texts(_ language: String) throws -> [String] {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            return ["Find…", "No matches", "%@ of %@", "%lld replaced", "Only in the Selection", "Invalid expression", "Searching…", "Search took too long", "Font Size"].map {
                bundle.localizedString(forKey: $0, value: "missing", table: nil)
            }
        }
        let english = try texts("en"), vietnamese = try texts("vi")
        #expect(!(english + vietnamese).contains("missing"))
        #expect(Set(english).isDisjoint(with: vietnamese))
    }
}
