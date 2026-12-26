import AppKit

/// The bar over a query editor that takes what to find and what to put in
/// its place. Return goes to the next match, Shift-Return to the one before,
/// and Escape closes the bar.
@MainActor
final class FindBar: NSView, NSTextFieldDelegate {
    weak var finder: EditorFinder?
    let field = NSSearchField()
    let replaceField = NSTextField()
    let status = NSTextField(labelWithString: "")
    private(set) lazy var disclosure = button("", L("Show Replace"), #selector(toggleReplace))
    private(set) lazy var matchCase = toggle("Aa", L("Match Case"))
    private(set) lazy var wholeWords = toggle("W", L("Whole Words"))
    private(set) lazy var expression = toggle(".*", L("Regular Expression"))
    private static let selectionSymbol = "text.viewfinder"
    private(set) lazy var inSelection = toggle("", L("Only in the Selection"), symbol: Self.selectionSymbol, #selector(selectionToggled))
    private(set) lazy var previous = button("", L("Find Previous"), symbol: "chevron.left", #selector(goBack))
    private(set) lazy var next = button("", L("Find Next"), symbol: "chevron.right", #selector(goForward))
    private lazy var done = button("", L("Close the Find Bar"), symbol: "xmark", #selector(close))
    private(set) lazy var replaceOne = button(L("Replace"), L("Replace and Find Next"), #selector(replaceCurrent))
    private(set) lazy var replaceEvery = button(L("Replace All"), L("Replace All"), #selector(replaceAll))
    private lazy var grid: NSGridView = {
        let first = NSStackView(views: [status, matchCase, wholeWords, expression, inSelection, previous, next, done])
        let second = NSStackView(views: [replaceOne, replaceEvery])
        for stack in [first, second] {
            stack.spacing = 2
            stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
            stack.setHuggingPriority(.defaultHigh, for: .horizontal)
        }
        // The second row is the narrower one. Hugging it as firmly as the
        // first, the column would take from the status what it can give.
        second.setHuggingPriority(.init(100), for: .horizontal)
        // In a narrow pane the fields give way first, then the status, then
        // this button: Escape does the same.
        first.setVisibilityPriority(.detachOnlyIfNecessary, for: done)
        // One width for all, so that the row fits a pane of 340 points
        // whatever the letters on them are.
        for view in first.views.dropFirst() { view.widthAnchor.constraint(equalToConstant: 26).isActive = true }
        return NSGridView(views: [[disclosure, field, first], [NSGridCell.emptyContentView, replaceField, second]])
    }()

    init() {
        super.init(frame: .zero)
        // Without it the background is drawn over the text below the bar.
        clipsToBounds = true
        disclosure.bezelStyle = .disclosure
        disclosure.setButtonType(.pushOnPushOff)
        for (field, name) in [(field as NSTextField, L("Find")), (replaceField, L("Replace with"))] {
            field.placeholderString = name
            field.setAccessibilityLabel(name)
            field.delegate = self
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 86).isActive = true
            field.controlSize = .small
            field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            field.setContentHuggingPriority(.init(1), for: .horizontal)
            field.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        }
        // The button that empties the field tells the delegate nothing.
        field.target = self
        field.action = #selector(queryChanged)
        status.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        status.lineBreakMode = .byTruncatingTail
        status.alignment = .right
        // Keeps the buttons in place while the numbers change.
        status.widthAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        // Weaker than what keeps the row from being clipped: in a narrow
        // pane this text is cut short before a button is pushed out.
        status.setContentCompressionResistancePriority(.init(200), for: .horizontal)

        grid.rowSpacing = 6
        grid.columnSpacing = 4
        grid.rowAlignment = .none
        for row in 0..<2 { grid.row(at: row).yPlacement = .center }
        grid.column(at: 2).xPlacement = .leading
        grid.row(at: 1).isHidden = true
        addSubview(grid)
        grid.translatesAutoresizingMaskIntoConstraints = false
        // The frame can be narrower than what fits while the pane is resized.
        let trailing = grid.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        trailing.priority = .init(999)
        NSLayoutConstraint.activate([
            trailing, grid.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            grid.topAnchor.constraint(equalTo: topAnchor, constant: 6), heightAnchor.constraint(equalTo: grid.heightAnchor, constant: 13),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel(L("Find"))

        // SwiftUI has no order for the views of an editor.
        let order: [NSView] = [
            field, replaceField, matchCase, wholeWords, expression, inSelection, previous, next, done, replaceOne, replaceEvery, disclosure,
        ]
        for (view, following) in zip(order, order.dropFirst() + [field]) { view.nextKeyView = following }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    private func button(_ title: String, _ help: String, symbol: String? = nil, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        if let symbol {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
        }
        button.toolTip = help
        button.setAccessibilityLabel(help)
        return button
    }

    private func toggle(_ title: String, _ help: String, symbol: String? = nil, _ action: Selector = #selector(queryChanged)) -> NSButton {
        let button = self.button(title, help, symbol: symbol, action)
        button.setButtonType(.pushOnPushOff)
        return button
    }

    /// A toggle that is on is drawn in the accent color: its darker bezel
    /// alone is hard to tell from one that is off. The color is put into the
    /// title and the symbol, because this bezel draws no `contentTintColor`
    /// (seen on macOS 27.3).
    func showToggles() {
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        for toggle in [matchCase, wholeWords, expression] {
            let color: NSColor = toggle.state == .on ? .controlAccentColor : .controlTextColor
            toggle.attributedTitle = NSAttributedString(
                string: toggle.title, attributes: [.foregroundColor: color, .font: toggle.font as Any, .paragraphStyle: centered]
            )
        }
        // Off, the symbol is a template again, which is dimmed with its button.
        let symbol = NSImage(systemSymbolName: Self.selectionSymbol, accessibilityDescription: nil)
        inSelection.image = inSelection.state == .on ? symbol?.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor])) : symbol
    }

    // MARK: What the finder reads and sets

    var query: FindQuery {
        FindQuery(
            text: field.stringValue, matchesCase: matchCase.state == .on, wholeWords: wholeWords.state == .on, isExpression: expression.state == .on
        )
    }
    var replacement: String { replaceField.stringValue }

    func set(_ query: FindQuery, replacement: String) {
        field.stringValue = query.text
        matchCase.state = query.matchesCase ? .on : .off
        wholeWords.state = query.wholeWords ? .on : .off
        expression.state = query.isExpression ? .on : .off
        replaceField.stringValue = replacement
        showToggles()
    }

    /// Searches for exactly this text.
    func find(_ text: String) {
        field.stringValue = text
        expression.state = .off
        queryChanged()
    }

    var isReplacing: Bool {
        get { !grid.row(at: 1).isHidden }
        set {
            grid.row(at: 1).isHidden = !newValue
            disclosure.state = newValue ? .on : .off
            superview?.needsLayout = true
        }
    }

    /// False over a text that can only be read.
    var canReplace = true {
        didSet {
            disclosure.isHidden = !canReplace
            if !canReplace { isReplacing = false }
        }
    }

    var offersSelection = false {
        didSet { inSelection.isEnabled = offersSelection }
    }

    /// Reports whether the text is another one than before.
    func show(_ text: String, isInvalid: Bool, canStep: Bool) -> Bool {
        for button in [previous, next, replaceOne, replaceEvery] { button.isEnabled = canStep }
        defer { status.stringValue = text }
        status.textColor = isInvalid ? .systemRed : canStep ? .secondaryLabelColor : .labelColor
        status.toolTip = text
        return status.stringValue != text
    }

    func takeKeyboard() { field.selectText(nil) }

    // MARK: Actions

    @objc private func queryChanged() { finder?.queryChanged() }
    @objc private func selectionToggled() { finder?.searchSelection(inSelection.state == .on) }
    @objc private func goForward() { finder?.go(.forward) }
    @objc private func goBack() { finder?.go(.back) }
    @objc private func replaceCurrent() { finder?.replace() }
    @objc private func replaceAll() { finder?.replaceAll() }
    @objc private func close() { (superview as? NumberedEditorView)?.closeFind() }

    @objc private func toggleReplace() {
        isReplacing.toggle()
        window?.makeFirstResponder(isReplacing ? replaceField : field)
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === field { finder?.queryChanged() } else { finder?.replacementChanged() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            if control === replaceField {
                finder?.replace()
            } else {
                finder?.go(NSApp?.currentEvent?.modifierFlags.contains(.shift) == true ? .back : .forward)
            }
        case #selector(cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}
