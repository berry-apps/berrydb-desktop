import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

enum SessionColumn: String, CaseIterable, Sendable {
    case state, session, user, application, database, behind, wait, running, transaction, statement

    /// The statement comes last in both, where it gets the width the other
    /// columns leave.
    static let ofList = allCases.filter { $0 != .behind }
    /// Who waits, for whom and for what comes first, then who it is and how
    /// long its transaction has been open, which is what tells a blocker.
    static let ofBlocking: [SessionColumn] = [.state, .session, .behind, .wait, .user, .application, .transaction, .statement]

    var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

    var title: String {
        switch self {
        case .state: L("State")
        case .session: L("PID")
        case .user: L("User")
        case .application: L("Application")
        case .database: L("Database")
        case .behind: L("Blocks")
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
        case .state: 144
        case .session: 56
        case .user: 80
        case .database: 70
        case .application, .wait, .behind: 96
        case .running: 66
        case .transaction: 76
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
        // Only a row of the tree has it.
        case .behind: ""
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
        /// The entry is nil for what is no session of the list.
        case blocking(BlockingTree.Row, SessionEntry?)
    }

    let content: Content
    let children: [SessionOutlineItem]

    init(_ content: Content, children: [SessionOutlineItem] = []) {
        self.content = content
        self.children = children
    }

    var entry: SessionEntry? {
        switch content {
        case .group: nil
        case .session(let entry): entry
        case .blocking(_, let entry): entry
        }
    }

    var isGroup: Bool {
        if case .group = content { return true }
        return false
    }

    /// The rows of the tree name their parents, which come before them, so
    /// the last row has all its children when its turn comes.
    static func items(of tree: BlockingTree, entries: [ServerSessionID: SessionEntry]) -> [SessionOutlineItem] {
        var below: [Int: [SessionOutlineItem]] = [:]
        var roots: [SessionOutlineItem] = []
        for (index, row) in tree.rows.enumerated().reversed() {
            var entry: SessionEntry?
            if case .session(let id) = row.subject { entry = entries[id] }
            let item = SessionOutlineItem(.blocking(row, entry), children: (below[index] ?? []).reversed())
            if let parent = row.parent { below[parent, default: []].append(item) } else { roots.append(item) }
        }
        return roots.reversed()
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

    enum Content: Equatable {
        case list(SessionArrangement)
        case blocking(BlockingTree, [ServerSessionID: SessionEntry])

        var columns: [SessionColumn] {
            if case .list = self { SessionColumn.ofList } else { SessionColumn.ofBlocking }
        }

        /// The tree indents its first column and says in two others what
        /// the list has no words for: "38 sessions, up to 12m 40s" and
        /// "the table public.orders, 3m 20s".
        func width(of column: SessionColumn) -> CGFloat {
            guard case .blocking = self else { return column.width }
            return switch column {
            case .state: 150
            case .behind: 165
            case .wait: 190
            case .user, .transaction: 72
            case .application: 84
            default: column.width
            }
        }
    }

    let content: Content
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
        for column in content.columns {
            let tableColumn = NSTableColumn(identifier: column.identifier)
            tableColumn.title = column.title
            tableColumn.headerToolTip = column.help
            tableColumn.width = content.width(of: column)
            tableColumn.minWidth = 44
            if case .list = content {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: !column.isNumber || column == .session)
            }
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
        view.setAccessibilityLabel(content.columns.contains(.behind) ? L("Who blocks whom") : L("Sessions"))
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
            let changed = self.view == nil || next.content != shown.content || next.progress != shown.progress
                || next.ended != shown.ended
            shown = next
            self.view = view
            isUpdating = true
            defer { isUpdating = false }
            let descriptors = next.order.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
            if view.sortDescriptors != descriptors { view.sortDescriptors = descriptors }
            if changed {
                switch next.content {
                case .list(let arrangement): items = SessionOutlineItem.items(of: arrangement)
                case .blocking(let tree, let entries): items = SessionOutlineItem.items(of: tree, entries: entries)
                }
                view.reloadData()
                for item in items where !item.children.isEmpty {
                    if case .group(let title) = item.content, closedGroups.contains(title) { continue }
                    view.expandItem(item, expandChildren: !item.isGroup)
                }
            }
            // One session can have several rows, and the one that was clicked
            // stays selected. So does a row that is no session, which stands
            // for no selection.
            if let item = item(atRow: view.selectedRow), !item.isGroup, item.entry?.session.key == next.selection { return }
            let row = next.selection.flatMap { key in
                (0..<view.numberOfRows).first { entry(atRow: $0)?.session.key == key }
            }
            let rows = row.map { IndexSet(integer: $0) } ?? []
            if view.selectedRowIndexes != rows { view.selectRowIndexes(rows, byExtendingSelection: false) }
        }

        private func item(atRow row: Int) -> SessionOutlineItem? {
            row < 0 ? nil : view?.item(atRow: row) as? SessionOutlineItem
        }

        private func entry(atRow row: Int) -> SessionEntry? { item(atRow: row)?.entry }

        func text(ofRows rows: IndexSet) -> String? {
            let lines = rows.compactMap(item(atRow:)).map { item in
                shown.content.columns.map { Self.text(of: item, $0) }.joined(separator: "\t")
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

        func outlineView(_ view: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? SessionOutlineItem)?.isGroup == true }

        func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? SessionOutlineItem)?.isGroup == false }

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
            case .blocking(let row, let entry):
                guard let column = SessionColumn(rawValue: identifier.rawValue) else { return nil }
                if let entry { show(entry, column, in: cell) }
                let isLead = column == .state
                if entry == nil || column == .behind || column == .wait {
                    cell.show(
                        Self.text(of: item, column), font: .systemFont(ofSize: 12, weight: row.parent == nil && !isLead ? .semibold : .regular),
                        symbol: isLead ? ProcessListText.symbol(of: row.subject) : nil
                    )
                    cell.toolTip = Self.text(of: item, column)
                }
            }
            return cell
        }

        /// What a cell says. A row that is no session of the list says in its
        /// place what it is and why it is there.
        static func text(of item: SessionOutlineItem, _ column: SessionColumn) -> String {
            guard case .blocking(let row, let entry) = item.content else { return item.entry.map(column.text(of:)) ?? "" }
            switch column {
            case .behind: return ProcessListText.behind(row)
            case .wait: return ProcessListText.waits(row)
            default: break
            }
            if let entry { return column.text(of: entry) }
            switch column {
            case .state: return ProcessListText.name(of: row.subject)
            case .statement: return ProcessListText.explanation(of: row.subject)
            case .session:
                if case .session(let id) = row.subject { return id.text }
                return ""
            default: return ""
            }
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
            case .session, .user, .application, .database, .behind, .wait, .statement: break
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
            guard let item = view.item(atRow: row) as? SessionOutlineItem else { return }
            if case .blocking(let place, let entry) = item.content {
                rowView.setAccessibilityLabel(ProcessListText.spoken(place, entry, level: view.level(forRow: row) + 1))
                return
            }
            guard let entry = item.entry else { return }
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
