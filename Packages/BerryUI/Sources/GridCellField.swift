import AppKit

/// What a cell shows besides its value about an edit that is not saved yet.
struct GridCellMarks: Equatable {
    var isChanged = false
    /// The first cell of a new row, which carries the row's sign.
    var startsNewRow = false
    var isInNewRow = false
    var isDeleted = false

    /// What VoiceOver reads before the value.
    var label: String? {
        if isDeleted { return L("Marked for deletion") }
        if isInNewRow { return L("New row") }
        return isChanged ? L("Changed") : nil
    }
}

/// Cell field that remembers its grid position for edit callbacks, and shows
/// the marks of an unsaved edit. They are drawn over it and not part of the
/// text, which is what the user edits and copies. Only a marked cell has the
/// view that draws them: nearly all cells have none, and scrolling makes and
/// draws cells all the time.
final class EditableCellField: NSTextField {
    var row = 0
    var columnIndex = 0
    var stamp: GridEditStaging.RowStamp?
    /// The text the grid last drew here; nil before it drew any.
    var shownText: String?
    /// Whether the text is a word for a value that is none, such as `NULL`.
    private var isPlaceholder = false
    private(set) var marks = GridCellMarks()
    /// The value is chosen or typed in an input that opens at the cell.
    var hasInput = false {
        didSet { setAccessibilityHelp(hasInput ? L("Press Return to choose a value") : nil) }
    }
    private var signs: GridCellSigns?

    /// At least 4.5 to 1 against both row colors and against a selected row of
    /// a grid without the keyboard
    /// (https://www.w3.org/TR/WCAG22/#contrast-minimum).
    static let changedShades = StatusMark.uncertain.shades
    static let quietShades = (light: 0x5F5F5F, dark: 0xB4B4B4)
    private static let changedColor = EditorColors.text(light: changedShades.light, dark: changedShades.dark)
    private static let quietColor = EditorColors.text(light: quietShades.light, dark: quietShades.dark)

    override class var cellClass: AnyClass? {
        get { GridTextCell.self }
        set {}
    }

    func show(_ text: String, isPlaceholder: Bool, marks: GridCellMarks) {
        stringValue = text
        shownText = text
        self.isPlaceholder = isPlaceholder
        if marks != self.marks {
            self.marks = marks
            (cell as? GridTextCell)?.leadingInset = marks.startsNewRow ? 14 : 0
            setAccessibilityLabel(marks.label)
            showSigns()
        }
        colorText()
    }

    /// The row view sets this when the row is selected or the window loses the
    /// keyboard.
    @objc var backgroundStyle: NSView.BackgroundStyle = .normal {
        didSet {
            guard backgroundStyle != oldValue else { return }
            colorText()
            showSigns()
        }
    }

    private func showSigns() {
        guard marks.isChanged || marks.startsNewRow else {
            signs?.isHidden = true
            return
        }
        let view = signs ?? GridCellSigns(frame: bounds)
        if signs == nil {
            view.autoresizingMask = [.width, .height]
            addSubview(view)
            signs = view
        }
        view.isHidden = false
        view.marks = marks
        view.color = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : Self.changedColor
        view.needsDisplay = true
    }

    private func colorText() {
        let color: NSColor
        if backgroundStyle == .emphasized {
            color = .alternateSelectedControlTextColor
        } else if marks.isDeleted {
            color = Self.quietColor
        } else if marks.isChanged {
            color = Self.changedColor
        } else {
            color = isPlaceholder ? Self.quietColor : .labelColor
        }
        textColor = color
        guard marks.isDeleted, currentEditor() == nil else { return }
        attributedStringValue = NSAttributedString(string: stringValue, attributes: [
            .font: font as Any, .foregroundColor: color, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
        ])
    }
}

/// A filled corner for a changed cell and a plus sign for a new row.
private final class GridCellSigns: NSView {
    var marks = GridCellMarks()
    var color = NSColor.labelColor

    override var isFlipped: Bool { true }

    /// A click is for the cell below.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.set()
        if marks.startsNewRow {
            // The text is at the top of its field and not in the middle.
            let font = (superview as? NSTextField)?.font
            let middle = font.map { (($0.ascender - $0.descender) / 2).rounded(.up) } ?? bounds.midY
            let plus = NSBezierPath()
            plus.move(to: NSPoint(x: 4, y: middle))
            plus.line(to: NSPoint(x: 12, y: middle))
            plus.move(to: NSPoint(x: 8, y: middle - 4))
            plus.line(to: NSPoint(x: 8, y: middle + 4))
            plus.lineWidth = 2
            plus.stroke()
        }
        if marks.isChanged {
            let corner = NSBezierPath()
            corner.move(to: NSPoint(x: bounds.maxX - 7, y: 0))
            corner.line(to: NSPoint(x: bounds.maxX, y: 0))
            corner.line(to: NSPoint(x: bounds.maxX, y: 7))
            corner.close()
            corner.fill()
        }
    }
}

/// Leaves room before the text, also while it is edited.
private final class GridTextCell: NSTextFieldCell {
    var leadingInset: CGFloat = 0

    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var rect = super.drawingRect(forBounds: rect)
        rect.origin.x += leadingInset
        rect.size.width = max(0, rect.width - leadingInset)
        return rect
    }
}
