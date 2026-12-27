import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

enum SessionColumn: String, CaseIterable, Sendable {
    case state, session, user, application, database, collection, reads, behind, wait, running, transaction, statement

    /// The statement comes last in all, where it gets the width the other
    /// columns leave.
    static let ofList: [SessionColumn] = [.state, .session, .user, .application, .database, .wait, .running, .transaction, .statement]
    static let ofOperations: [SessionColumn] = [.state, .session, .collection, .reads, .running, .wait, .user, .application, .statement]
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
        case .collection: L("Collection")
        case .reads: L("Reads")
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
        case .collection, .reads: 120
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
        case .collection: ProcessListText.collection(of: session)
        case .reads: session.operation.map(ProcessListText.reads) ?? ""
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

    /// What a row stands for, from one list to the next. In the tree a
    /// subject has one row below each of its blockers.
    enum ID: Hashable {
        case group(String)
        case session(ServerSessionKey)
        case blocking(BlockingTree.Subject, under: BlockingTree.Subject?)
    }

    let id: ID
    private(set) var content: Content
    let children: [SessionOutlineItem]

    init(_ content: Content, under blocker: BlockingTree.Subject? = nil, children: [SessionOutlineItem] = []) {
        self.content = content
        self.children = children
        id = switch content {
        case .group(let title): .group(title)
        case .session(let entry): .session(entry.session.key)
        case .blocking(let row, _): .blocking(row.subject, under: blocker)
        }
    }

    /// Takes over what a later list says when it has the same rows in the
    /// same places. False, with nothing changed, when it has others. Not by
    /// recursion, since a tree can be thousands of levels deep.
    static func update(_ items: [SessionOutlineItem], from later: [SessionOutlineItem]) -> Bool {
        var pairs: [(SessionOutlineItem, SessionOutlineItem)] = []
        var levels = [(items, later)]
        while let (old, new) = levels.popLast() {
            guard old.count == new.count else { return false }
            for (item, other) in zip(old, new) {
                guard item.id == other.id else { return false }
                pairs.append((item, other))
                if !item.children.isEmpty || !other.children.isEmpty { levels.append((item.children, other.children)) }
            }
        }
        for (item, other) in pairs { item.content = other.content }
        return true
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
            let blocker = row.parent.map { tree.rows[$0].subject }
            let item = SessionOutlineItem(.blocking(row, entry), under: blocker, children: (below[index] ?? []).reversed())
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
        case operations(SessionArrangement)
        case blocking(BlockingTree, [ServerSessionID: SessionEntry])

        var columns: [SessionColumn] {
            switch self {
            case .list: SessionColumn.ofList
            case .operations: SessionColumn.ofOperations
            case .blocking: SessionColumn.ofBlocking
            }
        }

        var hasOperations: Bool {
            if case .operations = self { true } else { false }
        }

        var hasTree: Bool {
            if case .blocking = self { true } else { false }
        }

        /// The tree indents its first column and says in two others what
        /// the list has no words for: "38 sessions, up to 12m 40s" and
        /// "the table public.orders, 3m 20s".
        func width(of column: SessionColumn) -> CGFloat {
            if hasOperations, column == .session { return 76 }
            guard hasTree else { return column.width }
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
            tableColumn.title = content.hasOperations && column == .session ? L("Operation") : column.title
            tableColumn.headerToolTip = column.help
            tableColumn.width = content.width(of: column)
            tableColumn.minWidth = 44
            if !content.hasTree {
                tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.rawValue, ascending: !column.isNumber || column == .session)
            }
            if column.isNumber { tableColumn.headerCell.alignment = .right }
            view.addTableColumn(tableColumn)
            if column == .state { view.outlineTableColumn = tableColumn }
        }
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        view.copiedText = { [weak coordinator = context.coordinator] rows in coordinator?.text(ofRows: rows) }
        view.isFormulaProtected = true
        let menu = NSMenu()
        menu.delegate = context.coordinator
        menu.autoenablesItems = false
        view.menu = menu
        view.setAccessibilityLabel(content.hasTree ? L("Who blocks whom") : content.hasOperations ? L("Operations") : L("Sessions"))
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
        /// What the person closed. It stays closed when the list is read
        /// again.
        private var closed: Set<SessionOutlineItem.ID> = []
        private weak var view: NSOutlineView?
        private var menuItems: [MenuItem] = []
        /// True while the view is filled, when a change of the selection is
        /// not the person's.
        private var isUpdating = false

        init(_ shown: SessionOutlineView) { self.shown = shown }

        func show(_ next: SessionOutlineView, in view: NSOutlineView) {
            let isNew = self.view == nil
            let changed = isNew || next.content != shown.content || next.progress != shown.progress
                || next.ended != shown.ended
            shown = next
            self.view = view
            isUpdating = true
            defer { isUpdating = false }
            let descriptors = next.order.map { [NSSortDescriptor(key: $0.column.rawValue, ascending: $0.ascending)] } ?? []
            if view.sortDescriptors != descriptors { view.sortDescriptors = descriptors }
            if changed {
                let later = switch next.content {
                case .list(let arrangement), .operations(let arrangement): SessionOutlineItem.items(of: arrangement)
                case .blocking(let tree, let entries): SessionOutlineItem.items(of: tree, entries: entries)
                }
                if !items.isEmpty, SessionOutlineItem.update(items, from: later) {
                    refreshRows(of: view)
                } else {
                    replaceRows(of: view, with: later)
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
            // A list that comes back after a plan was shown in its place. It
            // has its size only once it is laid out.
            if isNew, let row { Task { view.scrollRowToVisible(row) } }
        }

        /// The same rows with other words in them: only the cells that exist
        /// are filled again, and everything else stays as it is.
        private func refreshRows(of view: NSOutlineView) {
            var rows = IndexSet()
            view.enumerateAvailableRowViews { rowView, row in
                rows.insert(row)
                self.describe(rowView, row, in: view)
            }
            view.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(view.tableColumns.indices))
        }

        /// Other rows, or the same in another order. The selected row, or
        /// else the list, stays where it is in sight.
        private func replaceRows(of view: NSOutlineView, with later: [SessionOutlineItem]) {
            let selected = item(atRow: view.selectedRow)?.id
            let scroll = view.enclosingScrollView
            let origin = scroll?.contentView.bounds.origin
            let isSelectionInSight = view.rows(in: view.visibleRect).contains(view.selectedRow)
            let place = isSelectionInSight ? view.rect(ofRow: view.selectedRow).minY : nil
            items = later
            view.reloadData()
            for item in items where !item.children.isEmpty { view.expandItem(item, expandChildren: !item.isGroup) }
            if !closed.isEmpty {
                // From the last row up, since closing one takes away those
                // below it.
                for row in (0..<view.numberOfRows).reversed() {
                    if let item = self.item(atRow: row), closed.contains(item.id) { view.collapseItem(item) }
                }
            }
            let row = selected.flatMap { selected in (0..<view.numberOfRows).first { item(atRow: $0)?.id == selected } }
            view.selectRowIndexes(row.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
            guard let scroll, let origin else { return }
            let moved = row.flatMap { row in place.map { view.rect(ofRow: row).minY - $0 } } ?? 0
            let clip = scroll.contentView
            let wanted = NSRect(origin: NSPoint(x: origin.x, y: origin.y + moved), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(wanted).origin)
            scroll.reflectScrolledClipView(clip)
        }

        private func item(atRow row: Int) -> SessionOutlineItem? {
            row < 0 ? nil : view?.item(atRow: row) as? SessionOutlineItem
        }

        private func entry(atRow row: Int) -> SessionEntry? { item(atRow: row)?.entry }

        /// One line for each row, for a spreadsheet. Other users of the server
        /// choose what is in the cells: each stays one cell, and none runs as
        /// a formula.
        func text(ofRows rows: IndexSet) -> String? {
            let lines = rows.compactMap(item(atRow:)).map { item in
                shown.content.columns.map { column in
                    let words = Self.text(of: item, column).split(whereSeparator: \.isWhitespace)
                    return CSVFormulaProtection.protect(words.joined(separator: " "))
                }.joined(separator: "\t")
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
                let count = ProcessListText.count(item.children.count, ofOperations: shown.content.hasOperations)
                cell.show("\(title)  ·  \(count)", font: .systemFont(ofSize: 12, weight: .semibold))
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
            case .session: return row.subject.sessionID?.text ?? ""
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
                if let status = ProcessListText.status(of: session, isEnded: isEnded, shown.progress[session.key]) {
                    text = ProcessListText.label(for: status, of: session)
                    symbol = ProcessListText.symbol(of: status)
                }
            case .running: isMarked = entry.isRunningLong && !isEnded
            case .transaction: isMarked = entry.isIdleInTransactionLong && !isEnded
            case .reads:
                isMarked = session.operation?.readsWholeCollection == true && !isEnded
                if session.operation?.planSummary == nil, !isMarked { color = .secondaryLabelColor }
            case .application where session.isOwnSession, .wait where !session.waitsForLock: color = .secondaryLabelColor
            case .session, .user, .application, .database, .collection, .behind, .wait, .statement: break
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
            describe(rowView, row, in: view)
        }

        private func describe(_ rowView: NSTableRowView, _ row: Int, in view: NSOutlineView) {
            guard let item = view.item(atRow: row) as? SessionOutlineItem else { return }
            if case .blocking(let place, let entry) = item.content {
                rowView.setAccessibilityLabel(ProcessListText.spoken(place, entry, level: view.level(forRow: row) + 1))
                return
            }
            guard let entry = item.entry else { return }
            let session = entry.session
            let status = ProcessListText.status(of: session, isEnded: session.key == shown.ended, shown.progress[session.key])
            rowView.setAccessibilityLabel(ProcessListText.spoken(entry, progress: status))
        }

        func outlineViewItemDidCollapse(_ notification: Notification) { remember(notification, isClosed: true) }

        func outlineViewItemDidExpand(_ notification: Notification) { remember(notification, isClosed: false) }

        private func remember(_ notification: Notification, isClosed: Bool) {
            guard !isUpdating, let id = (notification.userInfo?["NSObject"] as? SessionOutlineItem)?.id else { return }
            if isClosed { closed.insert(id) } else { closed.remove(id) }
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
