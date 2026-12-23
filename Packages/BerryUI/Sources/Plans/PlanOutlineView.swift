import AppKit
import BerryCore
import SwiftUI

/// The steps of a plan as a tree with columns.
///
/// `NSOutlineView`, like the `NSTableView` behind the result grid, makes
/// views only for the rows in sight, and brings the keys, the selection and
/// the VoiceOver roles of a Mac outline with it.
struct PlanOutlineView: NSViewRepresentable {
    let outline: PlanOutline

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CopyingOutlineView()
        view.style = .plain
        view.usesAlternatingRowBackgroundColors = true
        view.allowsMultipleSelection = true
        view.allowsColumnReordering = false
        view.autosaveExpandedItems = false
        view.rowHeight = 22
        view.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        for (column, title, width, minimum) in [
            (Column.step, L("Step"), 265.0, 160.0), (.target, L("On"), 115, 80), (.reading, L("How it reads"), 260, 160),
        ] {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = title
            tableColumn.width = width
            tableColumn.minWidth = minimum
            view.addTableColumn(tableColumn)
            if column == .step { view.outlineTableColumn = tableColumn }
        }
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.copiedText = { [weak coordinator = context.coordinator] rows in coordinator?.text(ofRows: rows) }
        let menu = NSMenu()
        menu.addItem(withTitle: L("Copy Step"), action: #selector(CopyingOutlineView.copy(_:)), keyEquivalent: "")
        view.menu = menu
        view.setAccessibilityLabel(L("Plan steps"))

        let scrollView = NSScrollView()
        scrollView.documentView = view
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let view = scrollView.documentView as? NSOutlineView else { return }
        context.coordinator.show(outline, in: view)
    }

    enum Column: String {
        case step, target, reading

        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        private var outline: PlanOutline?
        private weak var view: NSOutlineView?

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
            for item in outline.items where !item.children.isEmpty { view.expandItem(item) }
            view.endUpdates()
        }

        func text(ofRows rows: IndexSet) -> String? {
            let items = rows.compactMap { view?.item(atRow: $0) as? PlanOutline.Item }
            guard !items.isEmpty else { return nil }
            return items.map(\.nativeName).joined(separator: "\n")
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
            cell.show(item.text, column: column)
            // The server's own line, whole and unchanged.
            cell.toolTip = item.nativeName
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
            guard let item = outlineView.item(atRow: row) as? PlanOutline.Item else { return }
            rowView.setAccessibilityLabel(item.spokenText)
        }
    }
}

/// An outline that copies its selected rows as text with Command-C.
final class CopyingOutlineView: NSOutlineView, NSMenuItemValidation {
    var copiedText: ((IndexSet) -> String?)?

    /// The selection, or the row under the menu when that is another one.
    private var rowsToCopy: IndexSet {
        clickedRow < 0 || selectedRowIndexes.contains(clickedRow) ? selectedRowIndexes : [clickedRow]
    }

    @objc func copy(_ sender: Any?) {
        guard let text = copiedText?(rowsToCopy) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(copy(_:)) || !rowsToCopy.isEmpty
    }
}

private final class PlanCell: NSTableCellView {
    init(column: PlanOutlineView.Column) {
        super.init(frame: .zero)
        identifier = column.identifier
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.font = column == .step ? .monospacedSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 12)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        var leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        if column == .step {
            let image = NSImageView()
            image.contentTintColor = .secondaryLabelColor
            image.symbolConfiguration = .init(pointSize: 11, weight: .regular)
            image.translatesAutoresizingMaskIntoConstraints = false
            // The words of the third column say the same.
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
        NSLayoutConstraint.activate([
            leading,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func show(_ text: PlanStepText, column: PlanOutlineView.Column) {
        switch column {
        case .step:
            textField?.stringValue = text.step
            imageView?.image = NSImage(systemSymbolName: text.symbolName, accessibilityDescription: nil)
        case .target: textField?.stringValue = text.target
        case .reading: textField?.stringValue = text.reading
        }
    }
}
