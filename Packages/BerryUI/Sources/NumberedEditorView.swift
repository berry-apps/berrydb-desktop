import AppKit

/// A line of the text as it stands on screen, in the coordinates of the text
/// view. One that wraps is as high as all of its rows.
struct EditorLine: Equatable {
    /// Counted from 1.
    let number: Int
    let minY: CGFloat
    let height: CGFloat
    /// The baseline of its first row.
    let baseline: CGFloat

    var maxY: CGFloat { minY + height }
}

/// A text view with line numbers beside it, and the Find bar and the Go to
/// Line box above it.
///
/// Everything here reads the text layout TextKit 2 already made for what is
/// on screen. `NSTextView.layoutManager` must not be touched: reading it once
/// turns the view into a TextKit 1 view for good, which lays out the whole
/// text.
@MainActor
final class NumberedEditorView: NSView, @preconcurrency NSTextStorageDelegate {
    let textView: RunnableTextView
    let scrollView = NSScrollView()
    let gutter: EditorGutterView
    private(set) var goToLineBox: GoToLineBox?
    /// There while the Find bar is open.
    private(set) var finder: EditorFinder?
    var lastFind = LastFind.shared
    private(set) var lineStarts = LineStartIndex()
    /// Between an edit and the layout that follows it, the text layout does
    /// not describe the text.
    private var isAwaitingLayout = false
    /// The statement that failed, marked beside its numbers, and its place,
    /// which is underlined when it is known.
    var errorMark: ErrorMark? {
        didSet {
            guard errorMark != oldValue else { return }
            textView.errorNote = errorMark.map { ($0.target, L("Error") + ": " + $0.message) }
            updateLines()
        }
    }
    /// The statement that runs at the caret, marked beside its numbers.
    var statementAtCaret: NSRange? {
        didSet { if statementAtCaret != oldValue { updateLines() } }
    }
    private var errorTips: [(view: NSView, place: NSRect, tag: NSView.ToolTipTag)] = []

    private let settings: EditorSettings
    /// The tab whose text size is shown. A text without a tab has its own.
    private var tabID = UUID()
    private var style: EditorStyle?

    init(textView: RunnableTextView, gutter: EditorGutterView = EditorGutterView(), settings: EditorSettings = .shared) {
        self.textView = textView
        self.gutter = gutter
        self.settings = settings
        super.init(frame: .zero)
        lineStarts = LineStartIndex(textView.string as NSString)
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        gutter.editor = self
        addSubview(scrollView)
        addSubview(gutter)
        gutter.textFont = textView.font
        gutter.fit(lineCount: lineStarts.lineCount)

        textView.textStorage?.delegate = self
        textView.onLayout = { [weak self] in
            self?.isAwaitingLayout = false
            self?.updateLines()
        }
        textView.onEscape = { [weak self] in
            guard let self, finder != nil else { return false }
            closeFind()
            return true
        }
        textView.onFontChange = { [weak self] in
            guard let self else { return }
            gutter.textFont = self.textView.font
            gutter.fit(lineCount: lineStarts.lineCount)
            needsLayout = true
        }
        applyStyle()
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: EditorSettings.didChange, object: settings)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(textDidScroll),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = gutter.isHidden ? 0 : min(gutter.width, bounds.width)
        let place = scrollView.frame.minX == width ? nil : placeOnScreen()
        let barHeight = min(finder?.bar.fittingSize.height ?? 0, bounds.height)
        finder?.bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: barHeight)
        gutter.frame = NSRect(x: 0, y: barHeight, width: width, height: bounds.height - barHeight)
        scrollView.frame = NSRect(x: width, y: barHeight, width: bounds.width - width, height: bounds.height - barHeight)
        if let place { restore(place) }
        goToLineBox?.place(in: scrollView.frame)
    }

    /// The line to keep in place when a wider gutter makes the text narrower:
    /// the one with the caret, or the first on screen when the caret is
    /// elsewhere. Without it, every line above that now wraps once more
    /// would push the text down.
    private func placeOnScreen() -> (line: Int, distanceFromTop: CGFloat)? {
        guard scrollView.frame.width > 0 else { return nil }
        scrollView.layoutSubtreeIfNeeded()
        let lines = visibleLines()
        let caretLine = currentLines.lowerBound
        guard let line = lines.first(where: { $0.number == caretLine }) ?? lines.first else { return nil }
        return (line.number, line.minY - textView.visibleRect.minY)
    }

    private func restore(_ place: (line: Int, distanceFromTop: CGFloat)) {
        // The height of what is not on screen is an estimate that scrolling
        // there corrects, so one step can end a little beside the place.
        for _ in 0..<3 {
            scrollView.layoutSubtreeIfNeeded()
            guard let line = visibleLines().first(where: { $0.number == place.line }) else {
                textView.scrollRangeToVisible(NSRange(location: lineStarts.start(ofLine: place.line), length: 0))
                continue
            }
            let distance = line.minY - textView.visibleRect.minY - place.distanceFromTop
            guard abs(distance) >= 0.5 else { return }
            let y = textView.visibleRect.minY + distance
            textView.scroll(backingAlignedRect(NSRect(x: 0, y: y, width: 1, height: 1), options: .alignAllEdgesNearest).origin)
        }
        scrollView.layoutSubtreeIfNeeded()
    }

    // MARK: Font and layout

    @objc private func settingsChanged() {
        guard settings.style(in: tabID) != style else { return }
        let place = placeOnScreen()
        applyStyle()
        layoutSubtreeIfNeeded()
        if let place { restore(place) }
    }

    /// Takes the text size of a tab over.
    func show(tabID: UUID?) {
        self.tabID = tabID ?? UUID()
        applyStyle()
    }

    private func applyStyle() {
        let new = settings.style(in: tabID)
        guard new != style else { return }
        let wrapped = style?.wrapsLines ?? true
        style = new
        textView.set(new)
        if new.wrapsLines != wrapped { setWrapping(new.wrapsLines) }
    }

    private func setWrapping(_ wraps: Bool) {
        let unlimited: CGFloat = 10_000_000
        scrollView.hasHorizontalScroller = !wraps
        textView.maxSize = NSSize(width: unlimited, height: unlimited)
        textView.isHorizontallyResizable = !wraps
        textView.textContainer?.widthTracksTextView = wraps
        let width = scrollView.contentSize.width
        textView.textContainer?.size = NSSize(width: wraps ? max(width - 2 * textView.textContainerInset.width, 0) : unlimited, height: unlimited)
        guard wraps else { return }
        textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
        textView.scroll(NSPoint(x: 0, y: textView.visibleRect.minY))
    }

    /// Before the menu, whose key is only the plus sign and not the equals
    /// sign on the same key.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard (window?.firstResponder as? NSView)?.isDescendant(of: self) == true, let command = DiagramCanvasView.zoomCommand(of: event), command != .fit,
              !ShortcutStore.shared.isTaken(StoredShortcut(event)) else { return super.performKeyEquivalent(with: event) }
        settings.zoom(command, in: tabID)
        return true
    }

    @objc private func textDidScroll() {
        gutter.needsDisplay = true
        // Not here: until the layout that follows a jump, the lines are
        // counted from where the text was, through all those in between.
        if errorMark != nil || finder != nil { textView.needsLayout = true }
    }

    // MARK: Lines

    /// The text view holds the text of another tab from now on.
    func startOver(tabID: UUID?) {
        show(tabID: tabID)
        gutter.fit(lineCount: lineStarts.lineCount, isAnotherText: true)
        finder?.startOver()
        needsLayout = true
        // Moves the keyboard focus, which must not change while SwiftUI
        // updates its views.
        DispatchQueue.main.async { [weak self] in
            if self?.goToLineBox != nil { self?.hideGoToLine() }
        }
    }

    func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        // Coloring changes attributes only, over the whole text.
        guard editedMask.contains(.editedCharacters) else { return }
        // `mutableString` reads the characters in place; `string` can copy them.
        lineStarts.textChanged(in: editedRange, changeInLength: delta, of: textStorage.mutableString)
        finder?.textChanged(in: editedRange, changeInLength: delta)
        isAwaitingLayout = true
        textView.needsLayout = true
        if gutter.fit(lineCount: lineStarts.lineCount) { needsLayout = true }
    }

    /// The lines the selection touches. A line whose first place is only
    /// where the selection ends is not one of them.
    var currentLines: ClosedRange<Int> {
        let selection = textView.selectedRange()
        let first = lineStarts.line(at: selection.location)
        guard selection.length > 0 else { return first...first }
        return first...lineStarts.line(at: NSMaxRange(selection) - 1)
    }

    /// Draws the numbers, the band of the current line and what is found
    /// again if it changed. Costs as much as there are lines on screen.
    func updateLines() {
        guard !isAwaitingLayout else { return }
        highlightMatches()
        guard !gutter.isHidden else { return }
        let lines = visibleLines()
        let current = currentLines
        let hasCaret = textView.selectedRange().length == 0
        let error = errorMark.map {
            EditorGutterView.ErrorSpan(
                statement: lineStarts.line(at: $0.statement.location)...lineStarts.line(at: $0.statement.upperBound - 1),
                place: lineStarts.line(at: $0.target.location)
            )
        }
        // With a selection, that is what runs.
        let statement = hasCaret ? statementAtCaret.flatMap { $0.length > 0 ? $0 : nil } : nil
        gutter.show(
            lines, current: current, band: hasCaret, error: error,
            statement: statement.map { lineStarts.line(at: $0.location)...lineStarts.line(at: $0.upperBound - 1) }
        )
        underlineError(beside: lines.filter { error?.statement.contains($0.number) == true })
        let caretLine = hasCaret ? lines.first { $0.number == current.lowerBound } : nil
        textView.currentLineBand = caretLine.map {
            NSRect(x: 0, y: $0.minY, width: textView.bounds.width, height: $0.height)
        }
    }

    /// The lines at least partly on screen, from the layout that is there.
    func visibleLines() -> [EditorLine] {
        guard textView.textStorage?.length != 0 else {
            let origin = textView.textContainerOrigin.y
            // No text has no layout fragment, but it has a first line.
            let font = textView.font ?? .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            let height = (font.ascender - font.descender + font.leading).rounded(.up)
            return [EditorLine(number: 1, minY: origin, height: height, baseline: origin + font.ascender.rounded(.up))]
        }
        var lines: [EditorLine] = []
        forEachVisibleFragment { fragment, frame, location in
            guard let first = fragment.textLineFragments.first else { return }
            let number = lineStarts.line(at: location)
            // A text that ends with a line break has one more line. TextKit
            // puts it into the last fragment as an empty row, and does so
            // after a line separator too, which starts no line.
            let last = number == lineStarts.lineCount ? nil : fragment.textLineFragments.last.flatMap {
                $0.characterRange.length == 0 && fragment.textLineFragments.count > 1 ? $0 : nil
            }
            func line(_ number: Int, _ row: NSTextLineFragment, to maxY: CGFloat) -> EditorLine {
                let minY = frame.minY + row.typographicBounds.minY
                return EditorLine(
                    number: number, minY: minY, height: maxY - minY, baseline: minY + row.glyphOrigin.y
                )
            }
            lines.append(line(number, first, to: last.map { frame.minY + $0.typographicBounds.minY } ?? frame.maxY))
            if let last { lines.append(line(number + 1, last, to: frame.maxY)) }
        }
        return lines
    }

    /// The paragraphs at least partly on screen, with their frame in the text
    /// view and where they start in the text.
    private func forEachVisibleFragment(_ body: (NSTextLayoutFragment, NSRect, Int) -> Void) {
        guard let layout = textView.textLayoutManager, let content = layout.textContentManager,
              let start = layout.textViewportLayoutController.viewportRange?.location else { return }
        let visible = textView.visibleRect, origin = textView.textContainerOrigin
        layout.enumerateTextLayoutFragments(from: start, options: []) { fragment in
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: origin.x, dy: origin.y)
            guard frame.minY < visible.maxY else { return false }
            if frame.maxY > visible.minY {
                body(fragment, frame, content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location))
            }
            return true
        }
    }

    // MARK: Places in the text

    /// Goes through the rows on screen with the part of the text in each.
    /// Asking the layout for the segments of a place would lay out all of a
    /// long line.
    private func forEachVisibleRow(_ body: (NSRange, _ frame: (NSRange) -> NSRect) -> Void) {
        let visible = textView.visibleRect
        forEachVisibleFragment { fragment, frame, location in
            for row in fragment.textLineFragments {
                let bounds = row.typographicBounds.offsetBy(dx: frame.minX, dy: frame.minY)
                guard bounds.maxY > visible.minY, bounds.minY < visible.maxY else { continue }
                let inRow = NSRange(location: location + row.characterRange.location, length: row.characterRange.length)
                body(inRow) { part in
                    let left = row.locationForCharacter(at: part.location - location).x
                    let right = part.upperBound == inRow.upperBound
                        ? bounds.width : row.locationForCharacter(at: part.upperBound - location).x
                    return NSRect(x: bounds.minX + min(left, right), y: bounds.minY, width: abs(right - left), height: bounds.height)
                }
            }
        }
    }

    private func highlightMatches() {
        var highlights: [FindHighlight] = []
        if let finder {
            forEachVisibleRow { row, frame in
                for (place, kind) in finder.highlights(from: row.location, to: row.upperBound + 1) {
                    let part = NSIntersectionRange(row, place)
                    if part.length > 0 { highlights.append(FindHighlight(frame: frame(part), kind: kind)) }
                }
            }
        }
        textView.findHighlights = highlights
    }

    // MARK: The place of an error

    /// Underlines the place where it is on screen and gives the message to a
    /// pointer over it and over the signs beside `marked`.
    private func underlineError(beside marked: [EditorLine]) {
        var rows: [NSRect] = []
        if let place = errorMark?.place {
            forEachVisibleRow { row, frame in
                let part = NSIntersectionRange(row, place)
                if part.length > 0 { rows.append(frame(part)) }
            }
        }
        textView.errorUnderlines = rows.map { NSRect(x: $0.minX, y: $0.maxY - 2, width: $0.width, height: 2) }
        let signs = marked.map {
            let y = gutter.convert(NSPoint(x: 0, y: $0.minY), from: textView).y
            return NSRect(x: 0, y: y, width: EditorGutterView.markWidth, height: $0.height)
        }
        guard rows + signs != errorTips.map(\.place) else { return }
        for tip in errorTips { tip.view.removeToolTip(tip.tag) }
        errorTips = [(textView as NSView, rows), (gutter, signs)].flatMap { view, places in
            places.map { (view, $0, view.addToolTip($0, owner: self, userData: nil)) }
        }
    }

    /// The method of `NSViewToolTipOwner`, which AppKit finds by its selector.
    @objc(view:stringForToolTip:point:userData:)
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
        errorMark?.message ?? ""
    }

    /// Puts the caret in front of the place, or of the statement when the
    /// server named none.
    func goToError() {
        guard let errorMark else { return }
        window?.makeFirstResponder(textView)
        putCaret(at: errorMark.target.location)
    }

    // MARK: Selecting by number

    /// Selects whole lines with their line breaks, from the line of `anchor`
    /// to `line` or the other way round.
    func selectLines(from anchor: ClosedRange<Int>, to line: Int, stillSelecting: Bool) {
        let lines = min(anchor.lowerBound, line)...max(anchor.upperBound, line)
        let range = lineStarts.range(ofLines: lines)
        textView.setSelectedRange(
            range, affinity: line < anchor.lowerBound ? .upstream : .downstream, stillSelecting: stillSelecting
        )
        // The text view does not tell its delegate about a selection that
        // is still being dragged.
        updateLines()
    }

    // MARK: Find

    func perform(_ command: EditorCommand) {
        switch command {
        case .find: showFind()
        case .replace: showFind(replacing: textView.isEditable)
        case .larger: settings.zoom(.zoomIn, in: tabID)
        case .smaller: settings.zoom(.zoomOut, in: tabID)
        case .actualSize: settings.zoom(.actualSize, in: tabID)
        case .next, .previous:
            // Without a bar, it opens with what was searched for last.
            if finder == nil { showFind(takingKeyboard: lastFind.query.text.isEmpty) }
            finder?.go(command == .next ? .forward : .back)
        case .useSelection:
            let selected = textView.selectedRange()
            guard selected.length > 0 else { return NSSound.beep() }
            showFind(takingKeyboard: false)
            finder?.bar.find((textView.string as NSString).substring(with: selected))
        }
    }

    private func showFind(replacing: Bool = false, takingKeyboard: Bool = true) {
        let finder = finder ?? EditorFinder(self)
        if self.finder == nil {
            self.finder = finder
            finder.bar.canReplace = textView.isEditable
            addSubview(finder.bar)
            updateLines()
        }
        if replacing { finder.bar.isReplacing = true }
        needsLayout = true
        guard takingKeyboard else { return }
        layoutSubtreeIfNeeded()
        finder.bar.takeKeyboard()
    }

    /// Takes the bar away and gives the keyboard back to the text, where the
    /// caret stands at the last match.
    func closeFind() {
        finder?.close()
        finder = nil
        needsLayout = true
        updateLines()
        window?.makeFirstResponder(textView)
    }

    // MARK: Go to Line

    func showGoToLine() {
        if goToLineBox == nil {
            let box = GoToLineBox()
            box.onDone = { [weak self] line in
                self?.hideGoToLine()
                line.map { self?.goToLine($0) }
            }
            box.onLeave = { [weak self] in self?.removeGoToLine() }
            goToLineBox = box
            addSubview(box)
        }
        goToLineBox?.open(line: currentLines.lowerBound, of: lineStarts.lineCount)
        goToLineBox?.place(in: scrollView.frame)
    }

    /// Takes the box away and gives the keyboard back to the text.
    private func hideGoToLine() {
        removeGoToLine()
        window?.makeFirstResponder(textView)
    }

    private func removeGoToLine() {
        let box = goToLineBox
        goToLineBox = nil
        box?.removeFromSuperview()
    }

    /// Puts the caret in front of the first character of `line`, or of the
    /// last line when there are fewer.
    func goToLine(_ line: Int) {
        putCaret(at: lineStarts.start(ofLine: min(max(line, 1), lineStarts.lineCount)))
    }

    /// Selects nothing, because Run would then send only the selection.
    func putCaret(at location: Int, showing length: Int = 0) {
        textView.setSelectedRange(NSRange(location: location, length: 0))
        let place = NSRange(location: location, length: length)
        guard !isOnScreen(lineStarts.line(at: location)) else {
            // A line that does not wrap can go on beside what is shown.
            if style?.wrapsLines == false { textView.scrollRangeToVisible(place) }
            return
        }
        textView.scrollRangeToVisible(place)
        layoutSubtreeIfNeeded()
        textView.centerSelectionInVisibleArea(nil)
        layoutSubtreeIfNeeded()
    }

    private func isOnScreen(_ line: Int) -> Bool {
        let visible = textView.visibleRect
        return visibleLines().contains { $0.number == line && $0.minY >= visible.minY && $0.maxY <= visible.maxY }
    }
}
