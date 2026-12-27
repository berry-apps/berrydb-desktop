import AppKit
import BerryCore
import SwiftUI

/// The steps of a plan as a tree with columns: first what a step does, in
/// plain words, and last the step as the engine wrote it.
///
/// `NSOutlineView`, like the `NSTableView` behind the result grid, makes
/// views only for the rows in sight, and brings the keys, the selection and
/// the VoiceOver roles of a Mac outline with it.
struct PlanOutlineView: NSViewRepresentable {
    let outline: PlanOutline
    let engineName: String
    /// Called with the step the details are about: the selected one, or the
    /// last one of several.
    var onSelect: (PlanOutline.Item?) -> Void = { _ in }
    /// The step to go to, which another part of the tab asked for.
    var target: Target?

    struct Target: Equatable {
        var step: Int
        /// Tells a second request for the same step from the first.
        var request: Int
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CopyingOutlineView()
        view.style = .plain
        view.usesAlternatingRowBackgroundColors = true
        view.allowsMultipleSelection = true
        view.allowsColumnReordering = false
        view.autosaveExpandedItems = false
        view.rowHeight = 22
        // The usual 17 points between columns are missing in the words.
        view.intercellSpacing.width = 10
        view.columnAutoresizingStyle = .noColumnAutoresizing
        for column in Column.shown(for: outline) {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title(in: outline, engineName: engineName)
            tableColumn.headerToolTip = help(for: column)
            // Without numbers there is room for the engine's own line.
            tableColumn.width = column == .native && outline.basis == nil ? 195 : column.width(for: outline)
            tableColumn.minWidth = column.minimumWidth
            if column.isNumber { tableColumn.headerCell.alignment = .right }
            view.addTableColumn(tableColumn)
            if column == .action { view.outlineTableColumn = tableColumn }
        }
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.copiedText = { [weak coordinator = context.coordinator] rows in coordinator?.text(ofRows: rows) }
        let menu = NSMenu()
        menu.addItem(withTitle: L("Copy Step"), action: #selector(CopyingOutlineView.copy(_:)), keyEquivalent: "")
        view.menu = menu
        view.setAccessibilityLabel(L("Plan steps"))

        let scrollView = PlanScrollView()
        scrollView.documentView = view
        let wanted = Column.widthOfHeaviest(in: outline)
        scrollView.onWidth = { [weak view] width in
            if let view { Column.fit(view, in: width, heaviest: wanted) }
        }
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let view = scrollView.documentView as? NSOutlineView else { return }
        context.coordinator.onSelect = onSelect
        context.coordinator.show(outline, in: view)
        if let target { context.coordinator.go(to: target, in: view) }
    }

    private func help(for column: Column) -> String? {
        let hasTimes = outline.basis == .time
        if column == .rows, outline.countsExamined { return L("The documents or index entries the step gave to the one above.") }
        return switch column {
        case .action, .target, .native: nil
        case .documents: L("The documents the step looked at.")
        case .keys: L("The index keys the step looked at.")
        case .rows:
            outline.isMeasured
                ? L("Of all runs of the step together.") + "\n" + L("≠ marks a count that is far from what the server expected.")
                : L("The server's guess from its statistics, for one run of the step. It can be wrong for a new or recently changed table.")
        case .amount:
            hasTimes ? L("Of all runs of the step, with the steps below it.")
                : L("For one run of the step, with the steps below it. Cost is the server's own unit, not time.")
        case .share:
            (hasTimes ? L("This step only, without the steps below it.")
                : L("This step only, without the steps below it. Cost is the server's own unit, not time."))
                + "\n" + L("≈ marks a share that the plan does not state exactly.")
        }
    }

    enum Column: String, CaseIterable {
        case action, target, documents, keys, rows, amount, share, native

        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

        static func shown(for outline: PlanOutline) -> [Column] {
            allCases.filter { column in
                switch column {
                case .action, .target, .native: true
                case .documents, .keys: outline.countsExamined
                case .rows, .amount: outline.basis != nil
                case .share: outline.hasShares
                }
            }
        }

        func title(in outline: PlanOutline, engineName: String) -> String {
            // A measurement without a clock has rows, but only costs to share.
            let hasTimes = outline.basis == .time
            return switch self {
            case .action: L("What it does")
            case .target: L("On")
            case .documents: L("Docs examined")
            case .keys: L("Keys examined")
            case .rows: outline.countsExamined ? L("Returned") : outline.isMeasured ? L("Rows") : L("Est. rows")
            case .amount: hasTimes ? L("Time") : L("Cost")
            case .share: hasTimes ? L("% of time") : L("% of cost")
            case .native: outline.basis == nil ? L("\(engineName) step") : engineName
            }
        }

        func text(of item: PlanOutline.Item) -> String {
            switch self {
            case .action: item.text.action
            case .target: item.text.target
            case .documents: item.step.examined?.documents.map { PlanNumberText.count($0) } ?? ""
            case .keys: item.step.examined?.keys.map { PlanNumberText.count($0) } ?? ""
            case .rows: (item.numbers?.isFarOff == true ? "≠ " : "") + (item.numbers?.rows ?? "")
            case .amount: item.numbers?.amount ?? ""
            case .share: (item.numbers?.isHeaviest == true ? "▲ " : "") + (item.numbers?.shareText ?? "")
            case .native: item.text.native
            }
        }

        var isNumber: Bool { [.documents, .keys, .rows, .amount, .share].contains(self) }

        var width: CGFloat {
            switch self {
            case .action: 300
            case .target: 100
            case .rows, .amount: 78
            case .documents, .keys, .share: 100
            case .native: 120
            }
        }

        /// Wider for numbers that the usual width would cut off: a digit less
        /// is another number. Names get what they need within limits, and
        /// leave the rest to the words.
        @MainActor
        func width(for outline: PlanOutline) -> CGFloat {
            func needed(_ texts: [String], _ font: NSFont) -> CGFloat {
                let longest = texts.max { $0.utf16.count < $1.utf16.count } ?? ""
                return (longest as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 10
            }
            switch self {
            case .action, .share: return width
            case .rows, .documents, .keys: return max(width, needed(outline.items.map(text), PlanCell.numberFont))
            case .amount: return max(width, needed(outline.items.compactMap(\.numbers?.amount), PlanCell.numberFont))
            case .target:
                guard outline.basis != nil else { return width }
                return min(max(minimumWidth, needed(outline.items.map(\.text.target), .systemFont(ofSize: 12))), 120)
            case .native:
                return min(max(minimumWidth, needed(outline.items.map(\.text.native), PlanCell.nativeFont)), 125)
            }
        }

        var minimumWidth: CGFloat {
            switch self {
            case .action: 160
            case .target: 60
            case .rows, .amount: 60
            case .documents, .keys, .share: 90
            case .native: 90
            }
        }

        /// The columns that a narrow table can do without, the first to go
        /// first. The details have what they show.
        private static let spare: [Column] = [.keys, .amount, .rows, .native, .documents]
        /// With less the words of most steps are cut off.
        private static let wordsWidth: CGFloat = 215

        /// What the words of the step to look at first take.
        @MainActor
        static func widthOfHeaviest(in outline: PlanOutline) -> CGFloat {
            guard let item = outline.start, item.numbers?.isHeaviest == true else { return 0 }
            let text = (item.text.action as NSString).size(withAttributes: [.font: PlanCell.heaviestFont]).width
            // The triangle and the symbol stand before the words.
            return text.rounded(.up) + CGFloat(item.step.depth) * outline.indentation + 45
        }

        /// Gives the words what the other columns leave, and hides columns
        /// before the words become too narrow. The cost goes already when the
        /// words of the heaviest step need its room. Without numbers there is
        /// nothing to hide.
        @MainActor
        static func fit(_ view: NSOutlineView, in width: CGFloat, heaviest: CGFloat) {
            func column(_ column: Column) -> NSTableColumn? { view.tableColumn(withIdentifier: column.identifier) }
            let hasNumbers = column(.rows) != nil
            for spare in spare where hasNumbers { column(spare)?.isHidden = false }
            func left(_ widthOf: (NSTableColumn) -> CGFloat) -> CGFloat {
                let others = view.tableColumns.filter { !$0.isHidden && $0.identifier != Column.action.identifier }
                return width - others.reduce(0) { $0 + widthOf($1) + view.intercellSpacing.width }
                    - view.intercellSpacing.width
            }
            // Long numbers take room from the words, but do not hide a column.
            func usualWidth(_ column: NSTableColumn) -> CGFloat {
                Column(rawValue: column.identifier.rawValue).map { min(column.width, $0.width) } ?? column.width
            }
            if hasNumbers, column(.share) != nil, left(\.width) < heaviest { column(.amount)?.isHidden = true }
            for spare in spare where hasNumbers && left(usualWidth) < wordsWidth { column(spare)?.isHidden = true }
            column(.action)?.width = max(left(\.width), Column.action.minimumWidth)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        private var outline: PlanOutline?
        private weak var view: NSOutlineView?
        var onSelect: (PlanOutline.Item?) -> Void = { _ in }

        func show(_ outline: PlanOutline, in view: NSOutlineView) {
            // SwiftUI updates the view for reasons of its own as well. A
            // reload then would close what was opened and lose the selection.
            guard outline !== self.outline else { return }
            self.outline = outline
            self.view = view
            view.indentationPerLevel = outline.indentation
            view.reloadData()
            // From the top down, one call for each step that has others below
            // it: `expandChildren` calls itself for every level.
            view.beginUpdates()
            for item in outline.items where !item.children.isEmpty && outline.isOpenAtFirst(item) {
                view.expandItem(item)
            }
            view.endUpdates()
            // Only a plan with numbers has a step that comes first and
            // details to show for it.
            guard outline.hasDetails, let start = outline.start else { return }
            let row = view.row(forItem: start)
            guard row >= 0 else { return }
            view.selectRowIndexes([row], byExtendingSelection: false)
            view.scrollRowToVisible(row)
        }

        private var lastTarget: Target?

        func go(to target: Target, in view: NSOutlineView) {
            guard target != lastTarget, let outline, outline.items.indices.contains(target.step) else { return }
            lastTarget = target
            let item = outline.items[target.step]
            // A row exists only when everything above it is open.
            var above: [PlanOutline.Item] = [], next = item.step.parent
            while let id = next {
                above.append(outline.items[id])
                next = outline.items[id].step.parent
            }
            for parent in above.reversed() { view.expandItem(parent) }
            let row = view.row(forItem: item)
            guard row >= 0 else { return }
            view.selectRowIndexes([row], byExtendingSelection: false)
            view.scrollRowToVisible(row)
        }

        func text(ofRows rows: IndexSet) -> String? {
            let items = rows.compactMap { view?.item(atRow: $0) as? PlanOutline.Item }
            guard !items.isEmpty else { return nil }
            return PlanOutline.copiedText(of: items)
        }

        // MARK: NSOutlineViewDataSource

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            children(of: item).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            children(of: item)[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            !children(of: item).isEmpty
        }

        private func children(of item: Any?) -> [PlanOutline.Item] {
            guard let item else { return outline?.roots ?? [] }
            return (item as? PlanOutline.Item)?.children ?? []
        }

        // MARK: NSOutlineViewDelegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let item = item as? PlanOutline.Item, let tableColumn,
                  let column = Column(rawValue: tableColumn.identifier.rawValue) else { return nil }
            let cell = outlineView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? PlanCell
                ?? PlanCell(column: column)
            cell.show(item, column: column)
            // The words can be cut off, and the server's own line is shown
            // whole and unchanged.
            cell.toolTip = switch column {
            case .action: "\(item.text.action)\n\(item.text.native)"
            case .rows: item.farOff ?? item.text.native
            default: item.text.native
            }
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
            guard let item = outlineView.item(atRow: row) as? PlanOutline.Item else { return }
            rowView.setAccessibilityLabel(item.spokenText(basis: outline?.basis ?? .cost))
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard let view else { return }
            let item = view.selectedRow < 0 ? nil : view.item(atRow: view.selectedRow) as? PlanOutline.Item
            // A selection made while SwiftUI updates the view must not change
            // the state of another one within that update.
            Task { @MainActor [onSelect] in onSelect(item) }
        }
    }
}

/// An outline that copies its selected rows as text with Command-C.
final class CopyingOutlineView: NSOutlineView, NSMenuItemValidation {
    var copiedText: ((IndexSet) -> String?)?
    /// Whether the cells of the text carry `CSVFormulaProtection`.
    var isFormulaProtected = false

    /// The selection, or the row under the menu when that is another one.
    private var rowsToCopy: IndexSet {
        clickedRow < 0 || selectedRowIndexes.contains(clickedRow) ? selectedRowIndexes : [clickedRow]
    }

    @objc func copy(_ sender: Any?) {
        guard let text = copiedText?(rowsToCopy) else { return }
        GridCopy.write(text, formulaProtected: isFormulaProtected)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(copy(_:)) else { return true }
        return !rowsToCopy.isEmpty
    }
}

/// Tells how much room the table has.
final class PlanScrollView: NSScrollView {
    var onWidth: ((CGFloat) -> Void)?
    private var width: CGFloat = 0

    override func tile() {
        super.tile()
        guard contentSize.width != width else { return }
        width = contentSize.width
        onWidth?(width)
    }
}

/// A bar as long as the share of the step.
private final class PlanShareBar: NSView {
    var share = 0.0 { didSet { needsDisplay = true } }
    var isHeaviest = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard share > 0 else { return }
        let bar = NSRect(x: 0, y: bounds.midY - 4, width: max(2, bounds.width * share), height: 8)
        (isHeaviest ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
    }
}

private final class PlanCell: NSTableCellView {
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    static let heaviestFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    static let nativeFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private var bar: PlanShareBar?

    init(column: PlanOutlineView.Column) {
        super.init(frame: .zero)
        identifier = column.identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        if column == .native {
            label.font = Self.nativeFont
            label.textColor = .secondaryLabelColor
        } else {
            label.font = .systemFont(ofSize: 12)
        }
        if column.isNumber {
            label.font = Self.numberFont
            label.alignment = .right
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        var leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        if column == .action {
            let image = NSImageView()
            image.contentTintColor = .secondaryLabelColor
            image.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            image.translatesAutoresizingMaskIntoConstraints = false
            // The words beside it say the same.
            image.setAccessibilityElement(false)
            addSubview(image)
            imageView = image
            NSLayoutConstraint.activate([
                image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                image.widthAnchor.constraint(equalToConstant: 16),
                image.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            leading = label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 5)
        }
        if column == .share {
            let bar = PlanShareBar()
            bar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(bar)
            self.bar = bar
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                bar.topAnchor.constraint(equalTo: topAnchor),
                bar.bottomAnchor.constraint(equalTo: bottomAnchor),
                // `▲ ≈82%` in bold.
                label.widthAnchor.constraint(equalToConstant: 60),
            ])
            leading = label.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 4)
        }
        NSLayoutConstraint.activate([
            leading,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func show(_ item: PlanOutline.Item, column: PlanOutlineView.Column) {
        let isHeaviest = item.numbers?.isHeaviest ?? false
        textField?.stringValue = column.text(of: item)
        switch column {
        case .action:
            textField?.font = isHeaviest ? Self.heaviestFont : .systemFont(ofSize: 12)
            imageView?.image = NSImage(systemSymbolName: item.text.symbolName, accessibilityDescription: nil)
        case .target, .native, .amount, .documents, .keys: break
        case .rows:
            textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: item.numbers?.isFarOff == true ? .semibold : .regular)
        case .share:
            textField?.font = .monospacedDigitSystemFont(ofSize: 12, weight: isHeaviest ? .semibold : .regular)
            bar?.share = item.numbers?.share ?? 0
            bar?.isHeaviest = isHeaviest
        }
    }
}
