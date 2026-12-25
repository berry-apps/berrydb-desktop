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
        #expect(try replaced(FindQuery(text: "^", isExpression: true), "a\nb", "-- ") == "-- a\n-- b")
        #expect(try replaced(FindQuery(text: "a"), "a a a a", "b", scope: NSRange(location: 2, length: 3)) == "a b b a")
        #expect(try FindQuery(text: "z").replacingAll(in: "a", with: "b") == nil)
    }

    /// Inside a match it goes to the start of what was put there.
    @Test(arguments: [(0, 0), (1, 0), (2, 3), (4, 5), (5, 6), (6, 6), (9, 11)])
    func theCaretKeepsItsPlace(_ before: Int, _ after: Int) throws {
        let result = try #require(try FindQuery(text: "aa").replacingAll(in: "aa b aa b", with: "ccc", caret: before))
        #expect(result.caret == after)
    }
}

@MainActor
@Suite("Find bar of the editors", .serialized)
struct EditorFindTests {
    private func open(_ host: EditorHost, _ command: EditorCommand = .find) throws -> EditorFinder {
        host.editor.perform(command)
        host.layOut()
        return try #require(host.editor.finder)
    }

    private func finish(_ finder: EditorFinder, _ location: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<1_000 where finder.isSearching { try await Task.sleep(nanoseconds: 5_000_000) }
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

    /// Run sends a selection in place of the whole text, and the undo of a
    /// text view selects what it puts back: a statement without its WHERE.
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

    /// Also with TextKit 1, where the undo that the text view records
    /// selects the text it puts back.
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
            return ["Find…", "No matches", "%@ of %@", "%lld replaced", "Only in the Selection", "Invalid expression"].map {
                bundle.localizedString(forKey: $0, value: "missing", table: nil)
            }
        }
        let english = try texts("en"), vietnamese = try texts("vi")
        #expect(!(english + vietnamese).contains("missing"))
        #expect(Set(english).isDisjoint(with: vietnamese))
    }
}
