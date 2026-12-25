import AppKit
import SwiftUI
import Testing

@testable import BerryUI

/// A SQL editor in a window that is never shown.
@MainActor
final class EditorHost: NSObject {
    private final class Script {
        var text: String
        var runs: [NSRange?] = []
        init(_ text: String) { self.text = text }
    }

    private let script: Script
    let editor: NumberedEditorView
    let window: NSWindow
    let coordinator: SQLEditorTextView.Coordinator
    /// How often the text view left TextKit 2.
    private(set) var fallbacks = 0
    /// What the numbers are drawn into, kept so that measuring a drawing
    /// does not measure making the picture.
    private var picture: NSBitmapImageRep?

    /// The text as the rest of the app gets it.
    var text: String { script.text }
    var textView: RunnableTextView { editor.textView }
    var string: NSString { textView.string as NSString }

    init(_ text: String, width: CGFloat = 500, height: CGFloat = 300, settings: EditorSettings = .shared) {
        let script = Script(text)
        self.script = script
        let view = SQLEditorTextView(
            text: Binding(get: { script.text }, set: { script.text = $0 }),
            onCursorMove: { _ in }, onRunCurrent: { script.runs.append($0) }, onRunAll: {}, settings: settings
        )
        coordinator = view.makeCoordinator()
        editor = view.makeEditor(coordinator)
        editor.lastFind = LastFind()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = editor
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(didFallBack),
            name: NSTextView.didSwitchToNSLayoutManagerNotification, object: textView
        )
        layOut()
    }

    @objc private func didFallBack() { fallbacks += 1 }

    func layOut() {
        // A second pass, because scrolling to a far line corrects the place.
        for _ in 0..<2 { window.layoutIfNeeded() }
        drawGutter()
    }

    /// A window that is not on screen draws nothing by itself.
    func drawGutter() {
        let gutter = editor.gutter
        if picture?.size != gutter.bounds.size {
            picture = gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds)
        }
        picture.map { gutter.cacheDisplay(in: gutter.bounds, to: $0) }
    }

    func type(_ text: String) {
        textView.insertText(text, replacementRange: textView.selectedRange())
        layOut()
    }

    func select(_ location: Int, _ length: Int = 0) {
        textView.setSelectedRange(NSRange(location: location, length: length))
    }

    /// Presses Command-R in the text. Returns the part Run is given to send,
    /// which is nil for the whole text.
    func run() throws -> NSRange? {
        window.makeFirstResponder(textView)
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15
        ))
        let before = script.runs.count
        #expect(textView.performKeyEquivalent(with: key) && script.runs.count == before + 1)
        return script.runs.last ?? nil
    }

    /// Every key and every command is an event of its own in the app, and
    /// the end of the event ends the step of undo it made. Ending the step
    /// by hand instead leaves the undo manager unable to begin the next one.
    func endUndoStep() async throws {
        for _ in 0..<1_000 where textView.undoManager?.groupingLevel != 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        try #require(textView.undoManager?.groupingLevel == 0)
    }

    func scroll(to y: CGFloat) {
        editor.scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        editor.scrollView.reflectScrolledClipView(editor.scrollView.contentView)
        layOut()
    }

    /// The numbers the gutter last drew.
    var numbers: [Int] { editor.gutter.lines.map(\.number) }

    /// Compares every number with the character TextKit finds at the same
    /// height, counting the line breaks before it from the start, and checks
    /// that the numbers cover the screen.
    func expectNumbersBesideTheirLines(_ location: SourceLocation = #_sourceLocation) {
        let lines = editor.gutter.lines
        let visible = textView.visibleRect
        #expect(!lines.isEmpty, sourceLocation: location)
        for line in lines where line.minY + 2 > visible.minY && line.minY + 2 < visible.maxY {
            let index = textView.characterIndexForInsertion(at: NSPoint(x: 12, y: line.minY + 2))
            let expected = string.substring(to: index).components(separatedBy: "\n").count
            #expect(line.number == expected, sourceLocation: location)
        }
        guard let first = lines.first, let last = lines.last else { return }
        #expect(first.minY <= max(visible.minY, textView.textContainerOrigin.y), sourceLocation: location)
        #expect(last.maxY >= visible.maxY || last.number == editor.lineStarts.lineCount, sourceLocation: location)
        #expect(lines.map(\.number) == Array(first.number...last.number), sourceLocation: location)
    }

    func mouse(_ type: NSEvent.EventType, line: Int, shift: Bool = false) throws {
        let row = try #require(editor.visibleLines().first { $0.number == line })
        let point = editor.gutter.convert(NSPoint(x: 0, y: row.minY + row.height / 2), from: textView)
        let event = try #require(NSEvent.mouseEvent(
            with: type, location: editor.gutter.convert(NSPoint(x: 5, y: point.y), to: nil),
            modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        switch type {
        case .leftMouseDown: editor.gutter.mouseDown(with: event)
        case .leftMouseDragged: editor.gutter.mouseDragged(with: event)
        default: editor.gutter.mouseUp(with: event)
        }
    }

    func click(_ line: Int, shift: Bool = false) throws {
        try mouse(.leftMouseDown, line: line, shift: shift)
        try mouse(.leftMouseUp, line: line, shift: shift)
    }

    var selectedText: String { string.substring(with: textView.selectedRange()) }
}

@MainActor
@Suite("Line numbers in the SQL editor", .serialized)
struct EditorLineNumberTests {
    private func script(_ lines: Int, from first: Int = 1) -> String {
        (first..<first + lines).map { "SELECT id, name FROM orders WHERE id = \($0);" }.joined(separator: "\n")
    }

    // MARK: What is numbered

    @Test func everyLineHasItsNumber() {
        let host = EditorHost("select 1;\n\nselect 2;")
        #expect(host.numbers == [1, 2, 3])
        host.expectNumbersBesideTheirLines()
    }

    /// The caret can stand there, so the line needs a number.
    @Test(arguments: [("", 1), ("\n", 2), ("a\n", 2), ("a\n\n", 3)])
    func anEmptyLastLineHasANumber(_ text: String, _ count: Int) {
        let host = EditorHost(text)
        #expect(host.numbers == Array(1...count))
        let lines = host.editor.gutter.lines
        #expect(Set(lines.map(\.height)).count == 1)
        #expect(zip(lines, lines.dropFirst()).allSatisfy { $0.maxY == $1.minY })
    }

    /// TextKit starts another row after these, but no other line.
    @Test(arguments: ["a\u{2028}", "a\u{85}", "a\u{0C}", "a\n\u{2028}"])
    func aRowWithoutALineHasNoNumber(_ text: String) {
        let host = EditorHost(text)
        #expect(host.numbers == Array(1...host.editor.lineStarts.lineCount))
    }

    @Test func theFirstCharacterDoesNotMoveTheNumber() {
        let host = EditorHost("")
        let empty = host.editor.gutter.lines
        host.type("s")
        #expect(host.editor.gutter.lines == empty)
    }

    @Test func aWrappedLineHasOneNumber() throws {
        let host = EditorHost("a\n" + String(repeating: "word ", count: 60) + "\nb")
        let lines = host.editor.gutter.lines
        try #require(lines.map(\.number) == [1, 2, 3])
        #expect(lines[1].height >= 3 * lines[0].height)
        // The number stands at the first row of the wrapped line.
        #expect(lines[1].baseline - lines[1].minY == lines[0].baseline - lines[0].minY)
    }

    // MARK: Staying right

    @Test func numbersFollowTypingDeletingAndUndo() {
        let host = EditorHost(script(20))
        host.select(0)
        for _ in 0..<5 { host.type("x"); host.type("\n") }
        #expect(host.editor.lineStarts.lineCount == 25)
        host.expectNumbersBesideTheirLines()
        host.select(0, 9)
        host.textView.deleteBackward(nil)
        host.layOut()
        host.expectNumbersBesideTheirLines()
        while host.textView.undoManager?.canUndo == true { host.textView.undoManager?.undo() }
        host.layOut()
        #expect(host.string as String == script(20))
        #expect(host.editor.lineStarts.lineCount == 20)
        host.expectNumbersBesideTheirLines()
    }

    @Test func numbersFollowAPasteOfFiftyThousandLinesAndItsUndo() {
        let host = EditorHost(script(3))
        host.select(10)
        host.type(script(50_000) + "\n")
        #expect(host.editor.lineStarts.lineCount == 50_003)
        host.expectNumbersBesideTheirLines()
        for y in [400_000.0, 10, 799_000, 123_456.5] {
            host.scroll(to: y)
            host.expectNumbersBesideTheirLines()
        }
        host.textView.undoManager?.undo()
        host.layOut()
        #expect(host.numbers == [1, 2, 3])
        host.expectNumbersBesideTheirLines()
    }

    @Test func numbersFollowAReplacementOfEveryMatch() {
        let host = EditorHost(script(40))
        let ranges = (0..<40).map { line in
            NSRange(location: host.editor.lineStarts.start(ofLine: line + 1) + 14, length: 1)
        }
        let texts = ranges.map { _ in "\n  " }
        #expect(host.textView.shouldChangeText(inRanges: ranges.map { $0 as NSValue }, replacementStrings: texts))
        host.textView.textStorage?.beginEditing()
        for range in ranges.reversed() { host.textView.replaceCharacters(in: range, with: "\n  ") }
        host.textView.textStorage?.endEditing()
        host.textView.didChangeText()
        host.layOut()
        #expect(host.editor.lineStarts.lineCount == 80)
        host.expectNumbersBesideTheirLines()
    }

    @Test func numbersFollowATextSetFromOutside() {
        let host = EditorHost(script(5))
        host.textView.string = script(700)
        host.layOut()
        #expect(host.editor.lineStarts.lineCount == 700)
        host.expectNumbersBesideTheirLines()
    }

    @Test func numbersStayBesideTheirLinesAfterColoring() {
        let host = EditorHost(script(400) + "\n" + String(repeating: "word ", count: 90) + "\n" + script(400))
        host.scroll(to: 5_000)
        host.coordinator.highlight(host.textView)
        host.layOut()
        host.expectNumbersBesideTheirLines()
    }

    @Test func numbersGrowWithTheFontOfTheText() throws {
        let host = EditorHost(script(30))
        let width = host.editor.gutter.frame.width
        let height = try #require(host.editor.gutter.lines.first).height
        host.textView.font = .monospacedSystemFont(ofSize: 26, weight: .regular)
        host.layOut()
        #expect(host.editor.gutter.frame.width > width)
        #expect(try #require(host.editor.gutter.lines.first).height > 1.5 * height)
        host.expectNumbersBesideTheirLines()
    }

    @Test func twoEditorsKeepTheirOwnNumbers() {
        let one = EditorHost(script(300)), two = EditorHost(script(9))
        one.scroll(to: 2_000)
        #expect(two.numbers == Array(1...9))
        two.type("\n")
        two.expectNumbersBesideTheirLines()
        one.expectNumbersBesideTheirLines()
        #expect(one.editor.lineStarts.lineCount == 300)
        #expect(two.editor.lineStarts.lineCount == 10)
    }

    /// Counts what asks for a drawing, because a window without a screen, as
    /// on a build server, may draw nothing.
    @Test func theNumbersAreDrawnAgainForAChangeAndNotForOtherKeys() {
        final class CountingGutter: EditorGutterView {
            var requests = 0
            override var needsDisplay: Bool { willSet { if newValue { requests += 1 } } }
        }
        let textView = RunnableTextView(usingTextLayoutManager: true)
        textView.isRichText = false
        textView.string = script(100)
        let gutter = CountingGutter()
        let editor = NumberedEditorView(textView: textView, gutter: gutter)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = editor
        for _ in 0..<2 { window.layoutIfNeeded() }
        func isDrawn(after change: () -> Void) -> Bool {
            gutter.requests = 0
            change()
            window.layoutIfNeeded()
            return gutter.requests > 0
        }
        func type(_ text: String) { textView.insertText(text, replacementRange: textView.selectedRange()) }
        func select(_ length: Int) {
            textView.setSelectedRange(NSRange(location: 5, length: length))
            editor.updateLines()
        }
        #expect(isDrawn { select(0) })
        for _ in 0..<5 { #expect(!isDrawn { type("x") }) }
        // A selection within the line takes the band away, a caret brings it back.
        #expect(isDrawn { select(3) })
        #expect(isDrawn { select(0) })
        #expect(isDrawn { type("\n") })
        #expect(isDrawn { textView.scroll(NSPoint(x: 0, y: 300)) })
    }

    // MARK: Width

    @Test func theWidthChangesOnlyWhenADigitIsAdded() {
        let host = EditorHost("")
        var widths: [CGFloat] = [host.editor.gutter.frame.width]
        for count in [9, 10, 99, 100, 999, 1_000, 9_999, 10_000, 9_999, 3] {
            host.textView.string = String(repeating: "\n", count: count - 1)
            host.layOut()
            widths.append(host.editor.gutter.frame.width)
        }
        #expect(Set(widths[0...5]).count == 1)
        #expect(widths[6] > widths[5])
        #expect(widths[7] == widths[6])
        #expect(widths[8] > widths[7])
        #expect(Set(widths[8...]).count == 1)
    }

    /// Many wrapped lines stand above the caret, and all of them can break
    /// at another place when the text gets narrower.
    @Test func theLineBeingTypedStaysWhereItIsWhenADigitIsAdded() throws {
        let host = EditorHost((1...999).map { "SELECT \($0), " + String(repeating: "name, ", count: $0 % 40) }.joined(separator: "\n"))
        host.editor.goToLine(700)
        host.layOut()
        func distanceFromTop() throws -> CGFloat {
            let line = try #require(host.editor.gutter.lines.first { $0.number == 700 })
            return line.minY - host.textView.visibleRect.minY
        }
        let before = try distanceFromTop()
        let width = host.editor.gutter.frame.width
        host.textView.moveToEndOfParagraph(nil)
        host.type("\n")
        #expect(host.editor.gutter.frame.width > width)
        #expect(abs(try distanceFromTop() - before) <= 1)
        host.expectNumbersBesideTheirLines()
    }

    // MARK: Current line

    @Test func theCurrentLineFollowsTheCaretAndTheSelection() throws {
        let host = EditorHost("ab\ncd\n")
        try #require(host.numbers == [1, 2, 3])
        host.select(0)
        #expect(host.editor.currentLines == 1...1)
        host.select(6)
        #expect(host.editor.gutter.current == 3...3)
        #expect(host.textView.currentLineBand?.minY == host.editor.gutter.lines[2].minY)
        // Up to the start of the second line, which holds none of it.
        host.select(0, 3)
        #expect(host.editor.gutter.current == 1...1)
        #expect(host.textView.currentLineBand == nil)
        host.select(1, 3)
        #expect(host.editor.gutter.current == 1...2)
    }

    @Test func theBandIsAsHighAsAWrappedLine() throws {
        let host = EditorHost("a\n" + String(repeating: "word ", count: 60))
        try #require(host.numbers == [1, 2])
        host.select(200)
        #expect(host.textView.currentLineBand?.height == host.editor.gutter.lines[1].height)
        host.type("x")
        #expect(host.textView.currentLineBand?.minY == host.editor.gutter.lines[1].minY)
    }

    // MARK: Selecting by number

    @Test func aClickSelectsTheWholeLine() throws {
        let host = EditorHost("ab\ncd\nef")
        try host.click(2)
        #expect(host.selectedText == "cd\n")
        #expect(host.window.firstResponder === host.textView)
        try host.click(3)
        #expect(host.selectedText == "ef")
    }

    @Test func aDragSelectsEveryLineItPassesInBothDirections() throws {
        let host = EditorHost("1\n2\n3\n4\n5")
        try host.mouse(.leftMouseDown, line: 3)
        try host.mouse(.leftMouseDragged, line: 5)
        #expect(host.selectedText == "3\n4\n5")
        #expect(host.editor.gutter.current == 3...5)
        try host.mouse(.leftMouseDragged, line: 2)
        try host.mouse(.leftMouseUp, line: 2)
        #expect(host.selectedText == "2\n3\n")
    }

    @Test func aShiftClickExtendsTheSelection() throws {
        let host = EditorHost("1\n2\n3\n4\n5")
        try host.click(3)
        try host.click(5, shift: true)
        #expect(host.selectedText == "3\n4\n5")
        try host.click(1, shift: true)
        #expect(host.selectedText == "1\n2\n3\n")
        // From a caret set in the text instead of on a number.
        host.select(6)
        try host.click(2, shift: true)
        #expect(host.selectedText == "2\n3\n4\n")
    }

    @Test func copiedTextHoldsNoNumbers() throws {
        let host = EditorHost("select 1;\nselect 2;")
        host.textView.selectAll(nil)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(host.textView.writeSelection(to: pasteboard, types: host.textView.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == "select 1;\nselect 2;")
    }

    // MARK: Go to Line

    @Test(arguments: [1, 25_000, 49_999, 50_000])
    func goToLinePutsTheCaretInViewAtItsStart(_ line: Int) throws {
        let host = EditorHost(script(50_000))
        host.select(400_000)
        host.editor.goToLine(line)
        host.layOut()
        #expect(host.textView.selectedRange() == NSRange(location: host.editor.lineStarts.start(ofLine: line), length: 0))
        let place = try #require(host.editor.gutter.lines.first { $0.number == line })
        #expect(place.minY >= host.textView.visibleRect.minY)
        #expect(place.maxY <= host.textView.visibleRect.maxY)
        host.expectNumbersBesideTheirLines()
    }

    @Test func aLineThatIsInViewDoesNotScroll() throws {
        let host = EditorHost(script(500))
        host.scroll(to: 1_000)
        let place = host.textView.visibleRect
        try #require(host.numbers.count > 3)
        host.editor.goToLine(host.numbers[3])
        host.layOut()
        #expect(host.textView.visibleRect == place)
    }

    @Test func returnGoesToTheLineAndGivesTheKeyboardBack() throws {
        let host = EditorHost("ab\ncd\nef")
        for (typed, location) in [("2", 3), ("999", 6), ("0", 0), ("99999999999999999999999", 6), (" 3 ", 6)] {
            host.editor.showGoToLine()
            let box = try #require(host.editor.goToLineBox)
            #expect(box.field.currentEditor() != nil)
            box.field.currentEditor()?.insertText(typed)
            box.field.currentEditor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(host.textView.selectedRange() == NSRange(location: location, length: 0))
            #expect(host.editor.goToLineBox == nil)
            #expect(host.window.firstResponder === host.textView)
        }
        #expect(host.text == "ab\ncd\nef")
    }

    @Test func escapeClosesTheBoxAndLeavesTheCaret() throws {
        let host = EditorHost("ab\ncd\nef")
        host.select(4)
        host.editor.showGoToLine()
        let box = try #require(host.editor.goToLineBox)
        #expect(box.field.stringValue == "2")
        box.field.currentEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(host.editor.goToLineBox == nil)
        #expect(host.window.firstResponder === host.textView)
        #expect(host.textView.selectedRange() == NSRange(location: 4, length: 0))
    }

    /// The way the menu, the palette and the keys take: a request on the
    /// document, which the editor view answers.
    @Test func aRequestOnTheDocumentOpensTheBox() async throws {
        let document = EditorDocument(title: "Script", text: script(20))
        let root = NSHostingView(rootView: EditorTabView(document: document, session: nil, isProduction: false, confirmReread: { $0() }))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        func editor(in view: NSView) -> NumberedEditorView? {
            (view as? NumberedEditorView) ?? view.subviews.lazy.compactMap(editor).first
        }
        let editor = try #require(editor(in: root))
        #expect(editor.goToLineBox == nil)
        document.goToLineRequestID += 1
        for _ in 0..<200 where editor.goToLineBox == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        let box = try #require(editor.goToLineBox)
        #expect(box.field.currentEditor() != nil)
        window.contentView = nil
    }

    /// The editor gets every key first and must leave this one to the menu.
    @Test func theFocusedEditorLeavesCommandLToTheMenu() throws {
        let host = EditorHost("ab")
        host.window.makeFirstResponder(host.textView)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: host.window.windowNumber, context: nil, characters: "l",
            charactersIgnoringModifiers: "l", isARepeat: false, keyCode: 37
        ))
        #expect(!host.textView.performKeyEquivalent(with: event))
    }

    @Test func theBoxAndTheCommandAreTranslated() throws {
        func texts(_ language: String) throws -> [String] {
            let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            return ["Go to Line…", "Go to Line", "of %@", "Move to a line in the SQL editor"].map {
                bundle.localizedString(forKey: $0, value: "missing", table: nil)
            }
        }
        let english = try texts("en"), vietnamese = try texts("vi")
        #expect(!english.contains("missing"))
        #expect(!vietnamese.contains("missing"))
        #expect(Set(english).isDisjoint(with: vietnamese))
    }

    @Test func aWordIsNoLineNumber() {
        #expect(["", " ", "x", "-3", "2x"].allSatisfy { GoToLineBox.line(from: $0) == nil })
        #expect(["50,000", "50.000", "50 000"].allSatisfy { GoToLineBox.line(from: $0) == 50_000 })
    }

    @Test func aClickElsewhereClosesTheBox() async throws {
        let host = EditorHost("ab")
        host.editor.showGoToLine()
        host.window.makeFirstResponder(host.textView)
        for _ in 0..<100 where host.editor.goToLineBox != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(host.editor.goToLineBox == nil)
        #expect(host.window.firstResponder === host.textView)
    }

    @Test func commandLIsFreeForGoToLine() {
        let action = ShortcutAction.goToLine.defaultShortcut
        #expect(action == StoredShortcut(key: "l", modifiers: ["cmd"]))
        #expect(ShortcutAction.allCases.filter { $0.defaultShortcut == action } == [.goToLine])
    }

    // MARK: TextKit 2

    /// Reading `layoutManager` once anywhere would bring the view back to
    /// TextKit 1, which lays out the whole text on every change of width.
    @Test func theEditorStaysOnTextKit2() throws {
        let host = EditorHost(script(200))
        #expect(host.textView.textLayoutManager != nil)
        host.type("x")
        host.type(script(2_000) + "\n")
        host.textView.undoManager?.undo()
        host.coordinator.performFormat()
        host.coordinator.performToggleComment()
        host.textView.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        host.layOut()
        host.editor.goToLine(150)
        host.layOut()
        // Without TextKit 2 there are no numbers to click.
        try #require(host.fallbacks == 0)
        try host.click(150)
        host.editor.showGoToLine()
        let picture = try #require(host.editor.bitmapImageRepForCachingDisplay(in: host.editor.bounds))
        host.editor.cacheDisplay(in: host.editor.bounds, to: picture)
        #expect(host.textView.textLayoutManager != nil)
        #expect(host.fallbacks == 0)
        // The notification is what tells, so it has to arrive.
        _ = host.textView.layoutManager
        #expect(host.fallbacks == 1)
    }

    // MARK: Accessibility and colors

    @Test func voiceOverDoesNotReadTheNumbers() {
        let host = EditorHost(script(30))
        #expect(!host.editor.gutter.isAccessibilityElement())
        #expect(host.editor.gutter.accessibilityChildren()?.isEmpty != false)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
    func theNumbersCanBeRead(_ name: NSAppearance.Name) throws {
        func luminance(_ color: NSColor) throws -> CGFloat {
            let rgb = try #require(color.usingColorSpace(.sRGB))
            func linear(_ part: CGFloat) -> CGFloat {
                part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        var contrast: CGFloat = 0
        try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            let number = (try? luminance(EditorColors.lineNumber)) ?? 0
            let ground = (try? luminance(NSColor.textBackgroundColor)) ?? 0
            contrast = (max(number, ground) + 0.05) / (min(number, ground) + 0.05)
        }
        #expect(contrast >= 4.5)
    }
}
