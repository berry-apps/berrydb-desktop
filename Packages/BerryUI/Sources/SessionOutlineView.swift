import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

enum SessionColumn: String, CaseIterable, Sendable {
    case state, session, user, application, database, wait, running, transaction, statement

    var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

    var title: String {
        switch self {
        case .state: L("State")
        case .session: L("PID")
        case .user: L("User")
        case .application: L("Application")
        case .database: L("Database")
        case .wait: L("Waits for")
        case .running: L("Running")
        case .transaction: L("Transaction")
        case .statement: L("Statement")
        }
    }

    var help: String? {
        switch self {
        case .running: L("How long the statement has run. Marked after 1 minute.")
        case .transaction: L("How long the transaction has been open. Marked when the session sits idle in it for more than 5 minutes.")
        default: nil
        }
    }

    var width: CGFloat {
        switch self {
        case .state: 150
        case .session: 62
        case .user, .database: 90
        case .application, .wait: 120
        case .running, .transaction: 78
        case .statement: 240
        }
    }

    var isNumber: Bool { self == .running || self == .transaction || self == .session }

    func text(of entry: SessionEntry) -> String {
        let session = entry.session
        return switch self {
        case .state: entry.isConcealed ? L("Hidden by your privileges") : ProcessListText.name(of: session.state)
        case .session: session.id.text
        case .user: session.user
        case .application: session.ownRole.map(ProcessListText.label(for:)) ?? session.application ?? ""
        case .database: session.database
        case .wait: session.waitsForLock ? L("a lock") : session.wait ?? ""
        case .running: entry.runningFor.map(ProcessListText.age) ?? ""
        case .transaction: session.transactionAge.map(ProcessListText.age) ?? ""
        case .statement: entry.statement.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }
}

/// A row of `SessionOutlineView`. A class, since `NSOutlineView` tells its
/// items apart by identity.
final class SessionOutlineItem {
    enum Content {
        case group(String)
        case session(SessionEntry)
    }

    let content: Content
    let children: [SessionOutlineItem]

    init(_ content: Content, children: [SessionOutlineItem] = []) {
        self.content = content
        self.children = children
    }

    var entry: SessionEntry? {
        if case .session(let entry) = content { return entry }
        return nil
    }

    static func items(of arrangement: SessionArrangement) -> [SessionOutlineItem] {
        arrangement.groups.flatMap { group -> [SessionOutlineItem] in
            let rows = group.entries.map { SessionOutlineItem(.session($0)) }
            return group.title.map { [SessionOutlineItem(.group($0), children: rows)] } ?? rows
        }
    }
}

/// The sessions as a table, or as groups of them.
///
/// `NSOutlineView`, like the `NSTableView` behind the result grid, makes
/// views only for the rows in sight, and brings the keys, the selection and
/// the VoiceOver roles of a Mac outline with it.
struct SessionOutlineView: NSViewRepresentable {
    struct MenuItem {
        let title: String
        let isEnabled: Bool
        let run: @MainActor () -> Void
    }

    let arrangement: SessionArrangement
    let progress: [ServerSessionKey: SessionActionProgress]
    /// The selected session when the server lists it no more.
    let ended: ServerSessionKey?
    let order: SessionOrder?
    let selection: ServerSessionKey?
    let onSelect: (ServerSessionKey?) -> Void
    let onSort: (SessionOrder?) -> Void
    let menu: (SessionEntry) -> [MenuItem]

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CopyingOutlineView()
        view.style = .plain
        view.usesAlternatingRowBackgroundColors = true
        view.allowsColumnReordering = false
        view.rowHeight = 24
        view.intercellSpacing.width = 10
        view.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        view.floatsGroupRows = true
        for column in SessionColumn.allCases {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.headerToolTip = column.help
            tableColumn.width = column.width
            tableColumn.minWidth = 44
            tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: !column.isNumber || column == .session)
            if column.isNumber { tableColumn.headerCell.alignment = .right }
            view.addTableColumn(tableColumn)
            if column == .state { view.outlineTableColumn = tableColumn }
        }
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.copiedText = { [weak coordinator = context.coordinator] rows in coordinator?.text(ofRows: rows) }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        menu.autoenablesItems = false
        view.menu = menu
        view.setAccessibilityLabel(L("Sessions"))
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSOutlineView else { return }
        context.coordinator.show(self, in: view)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        private var shown: SessionOutlineView
        private var items: [SessionOutlineItem] = []
        private var closedGroups: Set<String> = []
        private weak var view: NSOutlineView?
        private var menuItems: [MenuItem] = []
        /// True while the view is filled, when a change of the selection is
        /// not the person's.
        private var isUpdating = false

        init(_ shown: SessionOutlineView) { self.shown = shown }

        func show(_ next: SessionOutlineView, in view: NSOutlineView) {
            let changed = self.view == nil || next.arrangement != shown.arrangement || next.progress != shown.progress
                || next.ended != shown.ended
            shown = next
            self.view = view
            isUpdating = true
            defer { isUpdating = false }
            let descriptors = next.order.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
            if view.sortDescriptors != descriptors { view.sortDescriptors = descriptors }
            if changed {
                items = SessionOutlineItem.items(of: next.arrangement)
                view.reloadData()
                for item in items where !item.children.isEmpty {
                    if case .group(let title) = item.content, closedGroups.contains(title) { continue }
                    view.expandItem(item)
                }
            }
            let row = next.selection.flatMap { key in
                (0..<view.numberOfRows).first { entry(atRow: $0)?.session.key == key }
            }
            let rows = row.map { IndexSet(integer: $0) } ?? []
            if view.selectedRowIndexes != rows { view.selectRowIndexes(rows, byExtendingSelection: false) }
        }

        private func entry(atRow row: Int) -> SessionEntry? {
            row < 0 ? nil : (view?.item(atRow: row) as? SessionOutlineItem)?.entry
        }

        func text(ofRows rows: IndexSet) -> String? {
            let lines = rows.compactMap(entry(atRow:)).map { entry in
                SessionColumn.allCases.map { $0.text(of: entry) }.joined(separator: "\t")
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }

        // MARK: Rows

        private func children(of item: Any?) -> [SessionOutlineItem] {
            item == nil ? items : (item as? SessionOutlineItem)?.children ?? []
        }

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }

        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(of: item)[index] }

        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(of: item).isEmpty }

        func outlineView(_ view: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? SessionOutlineItem)?.entry == nil }

        func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? SessionOutlineItem)?.entry != nil }

        func outlineView(_ view: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let item = item as? SessionOutlineItem else { return nil }
            let identifier = tableColumn?.identifier ?? .init("group")
            let cell = view.makeView(withIdentifier: identifier, owner: nil) as? SessionCell ?? SessionCell(identifier: identifier)
            switch item.content {
            case .group(let title):
                cell.show("\(title)  ·  \(ProcessListText.count(item.children.count))", font: .systemFont(ofSize: 12, weight: .semibold))
            case .session(let entry):
                guard let column = SessionColumn(rawValue: identifier.rawValue) else { return nil }
                show(entry, column, in: cell)
            }
            return cell
        }

        private func show(_ entry: SessionEntry, _ column: SessionColumn, in cell: SessionCell) {
            let session = entry.session
            let isEnded = session.key == shown.ended
            var text = column.text(of: entry)
            var symbol: String?
            var color: NSColor = isEnded ? .tertiaryLabelColor : .labelColor
            var isMarked = false
            switch column {
            case .state:
                let look = ProcessListText.look(of: session.state)
                symbol = entry.isConcealed ? "eye.slash" : look.symbol
                color = isEnded || entry.isConcealed ? .secondaryLabelColor : look.color
                let status: SessionActionProgress? = isEnded ? .ended : shown.progress[session.key]
                if let status {
                    text = ProcessListText.label(for: status)
                    symbol = ProcessListText.symbol(of: status)
                }
            case .running: isMarked = entry.isRunningLong && !isEnded
            case .transaction: isMarked = entry.isIdleInTransactionLong && !isEnded
            case .application where session.isOwnSession, .wait where !session.waitsForLock: color = .secondaryLabelColor
            case .session, .user, .application, .database, .wait, .statement: break
            }
            let font: NSFont = switch column {
            case .session, .running, .transaction: .monospacedDigitSystemFont(ofSize: 12, weight: isMarked ? .semibold : .regular)
            case .statement: .monospacedSystemFont(ofSize: 11, weight: .regular)
            default: .systemFont(ofSize: 12)
            }
            cell.show(text, font: font, color: column == .state || !isMarked ? color : .systemOrange, symbol: symbol, isRight: column.isNumber)
            cell.toolTip = column == .statement ? String(entry.statement.prefix(2000)) : text
        }

        func outlineView(_ view: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
            guard let entry = entry(atRow: row) else { return }
            let status: SessionActionProgress? = entry.session.key == shown.ended ? .ended : shown.progress[entry.session.key]
            rowView.setAccessibilityLabel(ProcessListText.spoken(entry, progress: status))
        }

        func outlineViewItemDidCollapse(_ notification: Notification) { remember(notification, isClosed: true) }

        func outlineViewItemDidExpand(_ notification: Notification) { remember(notification, isClosed: false) }

        private func remember(_ notification: Notification, isClosed: Bool) {
            guard !isUpdating, case .group(let title)? = (notification.userInfo?["NSObject"] as? SessionOutlineItem)?.content else { return }
            if isClosed { closedGroups.insert(title) } else { closedGroups.remove(title) }
        }

        // MARK: What the person does

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let view else { return }
            let key = entry(atRow: view.selectedRow)?.session.key
            // Not within an update of SwiftUI's.
            Task { @MainActor [onSelect = shown.onSelect] in onSelect(key) }
        }

        func outlineView(_ view: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard !isUpdating else { return }
            let order = view.sortDescriptors.first.flatMap { descriptor in
                descriptor.key.flatMap(SessionColumn.init(rawValue:)).map { SessionOrder(column: $0, ascending: descriptor.ascending) }
            }
            Task { @MainActor [onSort = shown.onSort] in onSort(order) }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let view, let entry = entry(atRow: view.clickedRow >= 0 ? view.clickedRow : view.selectedRow) else { return }
            menuItems = shown.menu(entry)
            for (index, action) in menuItems.enumerated() {
                let item = NSMenuItem(title: action.title, action: #selector(runMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.tag = index
                item.isEnabled = action.isEnabled
                menu.addItem(item)
            }
        }

        @objc private func runMenuItem(_ sender: NSMenuItem) {
            guard menuItems.indices.contains(sender.tag) else { return }
            menuItems[sender.tag].run()
        }
    }
}

private final class SessionCell: NSTableCellView {
    private let symbolView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var labelStart: NSLayoutConstraint?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        symbolView.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        // The words beside it say the same.
        symbolView.setAccessibilityElement(false)
        for view in [symbolView, label] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        textField = label
        imageView = symbolView
        let start = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        labelStart = start
        NSLayoutConstraint.activate([
            start,
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            symbolView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            symbolView.widthAnchor.constraint(equalToConstant: 16),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used from a nib") }

    func show(_ text: String, font: NSFont, color: NSColor = .labelColor, symbol: String? = nil, isRight: Bool = false) {
        label.stringValue = text
        label.font = font
        // The words keep the colour of text, which is readable on every
        // background; the symbol carries the colour of the state.
        label.textColor = symbol == nil || color == .secondaryLabelColor ? color : .labelColor
        label.alignment = isRight ? .right : .left
        symbolView.isHidden = symbol == nil
        symbolView.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        symbolView.contentTintColor = color
        labelStart?.constant = symbol == nil ? 2 : 22
    }
}
