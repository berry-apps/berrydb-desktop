import AppKit

/// The small box over the editor that takes a line number. Return goes there,
/// Escape closes it, and so does a click anywhere else.
@MainActor
final class GoToLineBox: NSView, NSTextFieldDelegate {
    /// Gets the line after Return and nothing after Escape.
    var onDone: ((Int?) -> Void)?
    /// The keyboard went elsewhere, where it has to stay.
    var onLeave: (() -> Void)?
    let field = NSTextField()
    private let total = NSTextField(labelWithString: "")
    private let stack: NSStackView

    init() {
        let title = NSTextField(labelWithString: L("Go to Line"))
        stack = NSStackView(views: [title, field, total])
        super.init(frame: .zero)
        title.textColor = .secondaryLabelColor
        total.textColor = .secondaryLabelColor
        total.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.font = total.font
        field.alignment = .right
        field.delegate = self
        field.setAccessibilityLabel(L("Go to Line"))
        field.widthAnchor.constraint(equalToConstant: 84).isActive = true
        stack.spacing = 8
        stack.alignment = .firstBaseline
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
        stack.topAnchor.constraint(equalTo: topAnchor).isActive = true
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.2)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        self.shadow = shadow
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    /// Shows the number of the current line, selected, so that typing
    /// replaces it. In an open box, selects what stands there.
    func open(line: Int, of count: Int) {
        total.stringValue = L("of \(count.formatted())")
        if field.currentEditor() == nil {
            field.stringValue = String(line)
            window?.makeFirstResponder(field)
        }
        field.currentEditor()?.selectAll(nil)
    }

    /// Centered at the top of `area`.
    func place(in area: NSRect) {
        let size = stack.fittingSize
        frame = NSRect(
            x: max(area.midX - size.width / 2, area.minX).rounded(), y: area.minY + 10,
            width: size.width, height: size.height
        )
    }

    /// The number in `text`, which may be grouped as in "50,000" or
    /// "50.000". One too long for an integer counts as the largest, which
    /// leads to the last line.
    static func line(from text: String) -> Int? {
        let digits = text.filter { !($0.isWhitespace || ",.".contains($0)) }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits) ?? .max
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            if let line = Self.line(from: field.stringValue) { onDone?(line) } else { NSSound.beep() }
            return true
        case #selector(cancelOperation(_:)):
            onDone?(nil)
            return true
        default:
            return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        // The window is still moving the keyboard to another view, and the
        // box must not disappear under it.
        DispatchQueue.main.async { [weak self] in
            guard let self, field.currentEditor() == nil else { return }
            onLeave?()
        }
    }
}
