import AppKit

/// The line numbers of a `NumberedEditorView`, drawn for the lines on screen
/// only. They are no part of the text, so copying never picks them up.
@MainActor
class EditorGutterView: NSView {
    /// Kept free in front of the numbers for a mark that belongs to a line.
    static let markWidth: CGFloat = 16
    private static let trailingSpace: CGFloat = 4
    /// Room for this many digits from the start, so the text of a short
    /// script keeps its place while the script grows.
    private static let fewestDigits = 3

    weak var editor: NumberedEditorView?
    /// The font of the text. The numbers are a little smaller.
    var textFont: NSFont? {
        didSet {
            digitLines = Self.digitLines(for: textFont)
            digitWidth = CTLineGetTypographicBounds(digitLines[0], nil, nil, nil)
            needsDisplay = true
        }
    }
    /// The digits 0 to 9, laid out once. Every new line and every scrolling
    /// changes all numbers on screen, and drawing 45 of them as strings took
    /// 2 ms instead of 1.
    private var digitLines = EditorGutterView.digitLines(for: nil)
    private var digitWidth: CGFloat = 0
    private var digits = EditorGutterView.fewestDigits
    private(set) var lines: [EditorLine] = []
    private(set) var current = 1...1
    /// Whether the band of the current line goes on behind its number.
    private var hasBand = false
    /// The lines of the failed statement, and the one with the place or its
    /// first.
    struct ErrorSpan: Equatable {
        let statement: ClosedRange<Int>
        let place: Int
    }
    private(set) var error: ErrorSpan?
    /// The lines of the statement that runs at the caret.
    private(set) var statement: ClosedRange<Int>?
    /// The sign the error has in the results pane.
    private static let errorSign = NSImage(systemSymbolName: "xmark.octagon.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular).applying(.init(paletteColors: [.white, .systemRed])))

    /// The width that fits every number.
    var width: CGFloat {
        (Self.markWidth + CGFloat(digits) * digitWidth + Self.trailingSpace).rounded(.up)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Since macOS 14 a view may draw outside its bounds, which here is
        // over the text.
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private static func digitLines(for textFont: NSFont?) -> [CTLine] {
        let size = textFont?.pointSize ?? NSFont.systemFontSize
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: max((size * 0.85).rounded(), 9), weight: .regular),
            // The color is set when a number is drawn.
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        return (0...9).map {
            CTLineCreateWithAttributedString(NSAttributedString(string: String($0), attributes: attributes))
        }
    }

    /// Makes room for the numbers up to `lineCount` and reports whether the
    /// width changed. It gets narrower for another text only, so deleting and
    /// undoing around a power of ten does not move the text back and forth.
    @discardableResult
    func fit(lineCount: Int, isAnotherText: Bool = false) -> Bool {
        let needed = max(String(lineCount).utf8.count, isAnotherText ? Self.fewestDigits : digits)
        guard needed != digits else { return false }
        digits = needed
        return true
    }

    func show(
        _ lines: [EditorLine], current: ClosedRange<Int>, band: Bool, error: ErrorSpan?, statement: ClosedRange<Int>? = nil
    ) {
        guard lines != self.lines || current != self.current || band != hasBand || error != self.error
            || statement != self.statement else { return }
        self.error = error
        self.statement = statement
        self.lines = lines
        self.current = current
        hasBand = band
        needsDisplay = true
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard let editor, let context = NSGraphicsContext.current?.cgContext else { return }
        // Core Text draws upwards, this view counts downwards.
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        // Scrolling moves the lines without a new text layout in between, so
        // what `show` was given last can be out of date.
        lines = editor.visibleLines()
        let textView = editor.textView
        for line in lines {
            let y = convert(NSPoint(x: 0, y: line.minY), from: textView).y
            let band = NSRect(x: 0, y: y, width: bounds.width, height: line.height)
            guard band.intersects(dirtyRect) else { continue }
            let isCurrent = current.contains(line.number)
            if isCurrent, hasBand {
                EditorColors.currentLine.setFill()
                band.fill(using: .sourceOver)
            }
            if let error, error.statement.contains(line.number) {
                drawError(at: band, baseline: y + line.baseline - line.minY, isPlace: line.number == error.place)
            } else if statement?.contains(line.number) == true {
                EditorColors.statementAtCaret.setFill()
                NSRect(x: Self.markWidth - 3, y: y, width: 2, height: line.height).fill()
            }
            (isCurrent ? EditorColors.currentLineNumber : EditorColors.lineNumber).setFill()
            var x = bounds.width - Self.trailingSpace
            var rest = line.number
            while rest > 0 {
                x -= digitWidth
                context.textPosition = CGPoint(x: x, y: y + line.baseline - line.minY)
                CTLineDraw(digitLines[rest % 10], context)
                rest /= 10
            }
        }
    }

    /// A bar along the statement, and the sign beside the line of the place.
    private func drawError(at line: NSRect, baseline: CGFloat, isPlace: Bool) {
        NSColor.systemRed.setFill()
        NSRect(x: Self.markWidth - 3, y: line.minY, width: 2, height: line.height).fill()
        guard isPlace, let sign = Self.errorSign else { return }
        let frame = NSRect(x: 1, y: baseline - sign.size.height + 2, width: sign.size.width, height: sign.size.height)
        sign.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    // MARK: Selecting lines

    /// The lines a drag started from, or a Shift-click extends.
    private var anchor: ClosedRange<Int>?
    /// What the last click or drag selected. Another selection since then
    /// means that the anchor is no longer what the user extends.
    private var ownSelection: NSRange?
    private var autoscroll: Timer?
    private var lastDrag: NSEvent?

    /// The line at `point` of this view. Above the first and below the last
    /// one on screen, that line.
    private func line(at point: NSPoint) -> Int? {
        guard let editor else { return nil }
        let y = editor.textView.convert(point, from: self).y
        let lines = editor.visibleLines()
        return (lines.last { $0.minY <= y } ?? lines.first)?.number
    }

    override func mouseDown(with event: NSEvent) {
        guard let editor, let line = line(at: convert(event.locationInWindow, from: nil)) else { return }
        editor.textView.completionPopup?.hide()
        window?.makeFirstResponder(editor.textView)
        if event.modifierFlags.contains(.shift) {
            if anchor == nil || ownSelection != editor.textView.selectedRange() { anchor = editor.currentLines }
        } else {
            anchor = line...line
        }
        select(to: line, stillSelecting: true)
    }

    override func mouseDragged(with event: NSEvent) {
        lastDrag = event
        let y = convert(event.locationInWindow, from: nil).y
        if y < 0 || y > bounds.height {
            startAutoscroll()
        } else {
            stopAutoscroll()
            line(at: NSPoint(x: 0, y: y)).map { select(to: $0, stillSelecting: true) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        stopAutoscroll()
        guard let line = line(at: convert(event.locationInWindow, from: nil)) else { return }
        select(to: line, stillSelecting: false)
    }

    private func select(to line: Int, stillSelecting: Bool) {
        guard let editor, let anchor else { return }
        editor.selectLines(from: anchor, to: line, stillSelecting: stillSelecting)
        ownSelection = editor.textView.selectedRange()
    }

    /// Scrolls on while the pointer rests above or below the numbers, when no
    /// further event arrives.
    private func startAutoscroll() {
        guard autoscroll == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.scrollOn() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoscroll = timer
        scrollOn()
    }

    private func scrollOn() {
        guard let lastDrag, let editor, window != nil else { return stopAutoscroll() }
        editor.textView.autoscroll(with: lastDrag)
        editor.layoutSubtreeIfNeeded()
        line(at: convert(lastDrag.locationInWindow, from: nil)).map { select(to: $0, stillSelecting: true) }
    }

    private func stopAutoscroll() {
        autoscroll?.invalidate()
        autoscroll = nil
    }

    override func scrollWheel(with event: NSEvent) {
        editor?.scrollView.scrollWheel(with: event)
    }
}

/// The colors of the numbers, of the line that holds the caret and of what is
/// found.
enum EditorColors {
    /// With "Increase contrast" turned on in macOS, views have an appearance
    /// of its own.
    private static func look(_ appearance: NSAppearance) -> NSAppearance.Name {
        appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) ?? .aqua
    }

    /// A color for text, from hexadecimal numbers.
    static func text(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { text(light: light, dark: dark, in: look($0)) }
    }

    /// Increased contrast takes the color further from the background.
    static func text(light: Int, dark: Int, in look: NSAppearance.Name) -> NSColor {
        switch look {
        case .darkAqua: NSColor(rgb: dark)
        case .accessibilityHighContrastAqua: NSColor(rgb: light).blended(withFraction: 0.4, of: .black) ?? .labelColor
        case .accessibilityHighContrastDarkAqua: NSColor(rgb: dark).blended(withFraction: 0.4, of: .white) ?? .labelColor
        default: NSColor(rgb: light)
        }
    }

    static let lineNumber = NSColor(name: nil) { appearance in
        switch look(appearance) {
        case .darkAqua: return NSColor(srgbRed: 0.60, green: 0.60, blue: 0.60, alpha: 1)
        case .accessibilityHighContrastAqua: return NSColor(srgbRed: 0.25, green: 0.25, blue: 0.25, alpha: 1)
        case .accessibilityHighContrastDarkAqua: return NSColor(srgbRed: 0.80, green: 0.80, blue: 0.80, alpha: 1)
        default: return NSColor(srgbRed: 0.42, green: 0.42, blue: 0.42, alpha: 1)
        }
    }
    static let currentLineNumber = NSColor.labelColor
    static let statementAtCaret = NSColor.controlAccentColor.withAlphaComponent(0.45)
    static let currentLine = NSColor(name: nil) { appearance in
        switch look(appearance) {
        case .darkAqua: NSColor(white: 1, alpha: 0.07)
        case .accessibilityHighContrastAqua: NSColor(white: 0, alpha: 0.10)
        case .accessibilityHighContrastDarkAqua: NSColor(white: 1, alpha: 0.15)
        default: NSColor(white: 0, alpha: 0.045)
        }
    }
    static let match = NSColor.systemYellow.withAlphaComponent(0.35)
    static let currentMatch = NSColor.systemOrange.withAlphaComponent(0.45)
    static let findScope = NSColor.systemBlue.withAlphaComponent(0.10)
}
