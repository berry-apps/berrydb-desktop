import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// Result grid — NSTableView wrapped in NSViewRepresentable because SwiftUI
/// Table cannot handle large tables (target 1M rows at 60fps).
/// View-based + virtualized: NSTableView only materializes visible rows.
///
/// Editing: when `isEditable`, cells accept inline edits and a
/// right-click menu offers Set NULL / Use DEFAULT / Delete Row; every action only STAGES a
/// change via the callbacks — nothing touches the DBMS here (06).
public struct DataGridView: NSViewRepresentable {
    private let buffer: ResultBuffer
    var isEditable: Bool = false
    /// The edits staged on the rows, for undoing them and for what a changed
    /// cell held before; nil for a grid that takes none.
    var staging: GridEditStaging?
    /// Staged-value display overlay: (row, columnIndex) → value.
    var overlay: ((Int, Int) -> BerryValue?)?
    var isRowDeleted: ((Int) -> Bool)?
    var onEdit: ((Int, Int, String) -> Void)?
    /// The text of a new row's cell that is left to the column's default, or
    /// nil for any other cell.
    var unsetText: ((Int, Int) -> String?)?
    var onSetNull: ((Int, Int) -> Void)?
    /// Leaves a new row's cell to the column's default, under the title its
    /// menu item has on the connected engine.
    var useDefault: (title: String, action: (Int, Int) -> Void)?
    var onDeleteRows: (([Int]) -> Void)?
    /// Paste clipboard rows as staged inserts; the handler reads NSPasteboard
    /// itself (mirrors how `onCopy` already writes to it via `GridCopy.copy`).
    var onPasteRows: (() -> Void)?
 /// Copy-as menu; formats are filtered by the host view.
    var copyFormats: [GridCopyFormat] = []
    var onCopy: (([Int], GridCopyFormat) -> Void)?
 /// Locally staged insert rows appended below the buffer; their
    /// values come exclusively through `overlay`.
    var appendedRowCount: Int = 0
    /// The order the rows were read in, which the arrow in the header shows.
    var sortedBy: (column: String, ascending: Bool)?
 /// Column-header sort: (columnName, ascending).
    var onSort: ((String, Bool) -> Void)?
    /// Cell viewer, opened from the context menu on the value the cell shows.
    var onViewCell: ((CellTarget) -> Void)?
    var onViewRow: ((Int) -> Void)?
    var onSelectRow: ((Int?) -> Void)?
    /// By column name. When there is one, the last column takes the rest of
    /// the room.
    var columnWidths: [String: CGFloat] = [:]
 /// FK jump: given a column index, returns the referenced table
    /// name when that column is a foreign key (for the menu title), else nil.
    var foreignKeyTarget: ((Int) -> String?)?
 /// FK jump: open the referenced row for (row, columnIndex).
    var onJumpToReference: ((Int, Int) -> Void)?

    public init(buffer: ResultBuffer) {
        self.buffer = buffer
    }

    init(
        buffer: ResultBuffer,
        isEditable: Bool,
        staging: GridEditStaging? = nil,
        overlay: ((Int, Int) -> BerryValue?)? = nil,
        isRowDeleted: ((Int) -> Bool)? = nil,
        onEdit: ((Int, Int, String) -> Void)? = nil,
        unsetText: ((Int, Int) -> String?)? = nil,
        onSetNull: ((Int, Int) -> Void)? = nil,
        useDefault: (title: String, action: (Int, Int) -> Void)? = nil,
        onDeleteRows: (([Int]) -> Void)? = nil,
        onPasteRows: (() -> Void)? = nil,
        copyFormats: [GridCopyFormat] = [],
        onCopy: (([Int], GridCopyFormat) -> Void)? = nil,
        appendedRowCount: Int = 0,
        sortedBy: (column: String, ascending: Bool)? = nil,
        onSort: ((String, Bool) -> Void)? = nil,
        onViewCell: ((CellTarget) -> Void)? = nil,
        foreignKeyTarget: ((Int) -> String?)? = nil,
        onJumpToReference: ((Int, Int) -> Void)? = nil
    ) {
        self.buffer = buffer
        self.isEditable = isEditable
        self.staging = staging
        self.overlay = overlay
        self.isRowDeleted = isRowDeleted
        self.onEdit = onEdit
        self.unsetText = unsetText
        self.onSetNull = onSetNull
        self.useDefault = useDefault
        self.onDeleteRows = onDeleteRows
        self.onPasteRows = onPasteRows
        self.copyFormats = copyFormats
        self.onCopy = onCopy
        self.appendedRowCount = appendedRowCount
        self.sortedBy = sortedBy
        self.onSort = onSort
        self.onViewCell = onViewCell
        self.foreignKeyTarget = foreignKeyTarget
        self.onJumpToReference = onJumpToReference
    }

    func cellTarget(row: Int, column: Int) -> CellTarget? {
        CellTarget.from(
            buffer: buffer, row: row, column: column, overlayValue: overlay?(row, column), stamp: staging?.stamp(ofRow: row)
        )
    }

    func inspectingRows(isOpen: Binding<Bool>) -> some View {
        RowDetailGrid(buffer: buffer, grid: self, isOpen: isOpen)
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let tableView = GridTableView()
        tableView.style = .plain
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsColumnReordering = false
        tableView.allowsMultipleSelection = true
        tableView.rowHeight = 22
        tableView.gridStyleMask = [.solidVerticalGridLineMask]
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        context.coordinator.tableView = tableView
        context.coordinator.installMenu(on: tableView)

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        return scrollView
    }

    public func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let columns = buffer.columns
        let rowCount = buffer.rowCount
        context.coordinator.parent = self
        context.coordinator.sync(buffer: buffer, columns: columns, rowCount: rowCount)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        weak var tableView: NSTableView?
        var parent: DataGridView?
        private var buffer: ResultBuffer?
        private var columnCount = 0
        private var lastRowCount = 0
        private var pendingVersion = 0
        private var selectionUpdateScheduled = false

        public func tableViewSelectionDidChange(_ notification: Notification) {
            guard !selectionUpdateScheduled else { return }
            selectionUpdateScheduled = true
            // Selection can change during reloadData; defer SwiftUI state updates
            // until AppKit has finished its delegate callback.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.selectionUpdateScheduled = false
                guard let tableView = self.tableView else { return }
                let rows = tableView.selectedRowIndexes
                self.parent?.onSelectRow?(rows.count == 1 ? rows.first : nil)
            }
        }
        /// Guards against SwiftUI re-invoking `updateNSView` (→ `sync` → `reloadData`)
        /// while a reload is already in flight — AppKit flags that as a "reentrant
        /// operation in its NSTableView delegate". The nested call is deferred to
        /// the next runloop tick, where it reloads with the latest buffer state.
        private var isReloading = false
        private var pendingSync: (buffer: ResultBuffer, columns: [ColumnMeta], rowCount: Int)?

        func sync(buffer: ResultBuffer, columns: [ColumnMeta], rowCount: Int) {
            self.buffer = buffer
            guard let tableView else { return }
            (tableView as? GridTableView)?.staging = parent?.isEditable == true ? parent?.staging : nil
            if isReloading {
                let shouldSchedule = pendingSync == nil
                pendingSync = (buffer, columns, rowCount)
                if shouldSchedule {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let latest = self.pendingSync else { return }
                        self.pendingSync = nil
                        self.sync(buffer: latest.buffer, columns: latest.columns, rowCount: latest.rowCount)
                    }
                }
                return
            }
            isReloading = true
            defer { isReloading = false }
            endEditingOfMovedRow(in: tableView)

            let totalRows = rowCount + (parent?.appendedRowCount ?? 0)
            if columns.count != columnCount || columnsChanged(columns, in: tableView) {
                rebuildColumns(columns, in: tableView)
                columnCount = columns.count
                lastRowCount = totalRows
                tableView.reloadData()
            } else if totalRows != lastRowCount {
                lastRowCount = totalRows
                tableView.reloadData()
            } else {
                // Same row count but overlay may have changed — refresh visible rows.
                let visibleRows = tableView.rows(in: tableView.visibleRect)
                if visibleRows.location != NSNotFound && visibleRows.length > 0 {
                    tableView.reloadData(
                        forRowIndexes: IndexSet(integersIn: visibleRows.lowerBound ..< (visibleRows.lowerBound + visibleRows.length)),
                        columnIndexes: IndexSet(0..<max(columnCount, 0))
                    )
                }
            }
            showSort(in: tableView)
            if let place = parent?.staging?.takeReveal() { (tableView as? GridTableView)?.show(place) }
        }

        /// Takes the text out of a cell whose row is not at its place any more,
        /// before the cell is made again for another row: what was typed still
        /// has the stamp of its own row now, and is not staged on the other.
        private func endEditingOfMovedRow(in tableView: NSTableView) {
            guard let staging = parent?.staging, let window = tableView.window,
                  let cell = GridEditStaging.cellInEditing(in: window), cell.isDescendant(of: tableView),
                  cell.stamp != staging.stamp(ofRow: cell.row)
            else { return }
            window.makeFirstResponder(tableView)
        }

        private func showSort(in tableView: NSTableView) {
            let shown = (parent?.sortedBy).map { [NSSortDescriptor(key: $0.column, ascending: $0.ascending)] } ?? []
            if tableView.sortDescriptors != shown { tableView.sortDescriptors = shown }
        }

        private func columnsChanged(_ columns: [ColumnMeta], in tableView: NSTableView) -> Bool {
            guard tableView.tableColumns.count == columns.count else { return true }
            return zip(tableView.tableColumns, columns).contains { $0.title != $1.name }
        }

        private func rebuildColumns(_ columns: [ColumnMeta], in tableView: NSTableView) {
            for column in tableView.tableColumns.reversed() {
                tableView.removeTableColumn(column)
            }
            for (index, meta) in columns.enumerated() {
                let column = NSTableColumn(identifier: .init("col\(index)"))
                column.title = meta.name
                column.width = parent?.columnWidths[meta.name] ?? 140
                column.minWidth = 40
                if parent?.onSort != nil {
 // Header-click sort via the standard sort-descriptor flow.
                    column.sortDescriptorPrototype = NSSortDescriptor(key: meta.name, ascending: true)
                }
                tableView.addTableColumn(column)
            }
            if parent?.columnWidths.isEmpty == false { tableView.sizeLastColumnToFit() }
        }

        public func tableView(
            _ tableView: NSTableView,
            sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]
        ) {
            guard let descriptor = tableView.sortDescriptors.first,
                  let column = descriptor.key else { return }
            // Set by `showSort`, not by a click.
            if let shown = parent?.sortedBy, shown == (column, descriptor.ascending) { return }
            DispatchQueue.main.async { [weak self] in
                // The click has turned the arrow already, and the question
                // about staged changes can keep the rows in their order.
                self?.showSort(in: tableView)
                self?.parent?.onSort?(column, descriptor.ascending)
            }
        }

        // MARK: Context menu (Set NULL / Delete Row)

        func installMenu(on tableView: NSTableView) {
            let menu = NSMenu()
            menu.delegate = self
            tableView.menu = menu
        }

        // MARK: NSTableViewDataSource

        public func numberOfRows(in tableView: NSTableView) -> Int {
            (buffer?.rowCount ?? 0) + (parent?.appendedRowCount ?? 0)
        }

        // MARK: NSTableViewDelegate

        public func tableView(
            _ tableView: NSTableView,
            viewFor tableColumn: NSTableColumn?,
            row: Int
        ) -> NSView? {
            guard let buffer, let parent, let tableColumn,
                  let columnIndex = Int(tableColumn.identifier.rawValue.dropFirst(3)), // "col<i>" → i, O(1)
                  row < buffer.rowCount + parent.appendedRowCount,
                  columnIndex < buffer.columns.count
            else { return nil }

            let identifier = NSUserInterfaceItemIdentifier("cell")
            let cell: EditableCellField
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? EditableCellField {
                cell = reused
            } else {
                cell = EditableCellField(labelWithString: "")
                cell.identifier = identifier
                cell.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                cell.lineBreakMode = .byTruncatingTail
                cell.maximumNumberOfLines = 1
                cell.delegate = self
            }
            cell.row = row
            cell.columnIndex = columnIndex
            cell.stamp = parent.staging?.stamp(ofRow: row)
            cell.isBordered = false
            cell.drawsBackground = false

 // Appended (inserted) rows live only in the overlay.
            let isAppended = row >= buffer.rowCount
            let staged = parent.overlay?(row, columnIndex)
            let value = staged ?? (isAppended ? .null : buffer.rows[row][columnIndex])
            let deleted = parent.isRowDeleted?(row) ?? false
            // An edit of a row that is to be deleted would be saved after it is
            // gone.
            cell.isEditable = parent.isEditable && !deleted
            let original = staged == nil ? nil : parent.staging?.originalValue(row: row, column: columnIndex)
            cell.toolTip = original.map { L("Original value: \(RowValuePreview($0, limit: 500).shown)") }

            if isAppended, let text = parent.unsetText?(row, columnIndex) {
                cell.stringValue = text
                cell.textColor = .tertiaryLabelColor
            } else if let text = value.displayString {
                cell.stringValue = text
                cell.textColor = staged != nil ? .systemOrange : .labelColor
            } else {
 // NULL is clearly distinguished from an empty string.
                cell.stringValue = "NULL"
                cell.textColor = staged != nil ? .systemOrange : .tertiaryLabelColor
            }
            cell.shownText = cell.stringValue
            cell.alphaValue = deleted ? 0.35 : 1.0
            return cell
        }

        // MARK: NSTextFieldDelegate (inline edit → stage)

        public func controlTextDidEndEditing(_ notification: Notification) {
            // A grid whose rows are being read again takes no edits, but the text
            // typed before that has to be accounted for.
            guard let field = notification.object as? EditableCellField, let parent else { return }
            let row = field.row
            let col = field.columnIndex
            let val = field.stringValue
            let stamp = field.stamp
            // AppKit ends the editing of a cell that was only entered and
            // left as well. Its text is what the grid drew, such as `NULL`,
            // `DEFAULT` or the start of a binary value, and saving that would
            // change the value.
            let isChanged = val != field.shownText
            // AppKit leaves the text selected and in editing after Return, where
            // Undo would go on being about the text.
            let isReturn = notification.userInfo?["NSTextMovement"] as? Int == NSTextMovement.return.rawValue
            guard isChanged || isReturn else { return }
            DispatchQueue.main.async { [weak self] in
                if isReturn, field.currentEditor() != nil {
                    field.abortEditing()
                    field.window?.makeFirstResponder(self?.tableView)
                }
                guard isChanged else { return }
                if parent.staging?.isStill(stamp, row: row) != false { parent.onEdit?(row, col, val) }
                self?.reloadCell(row: row, column: col)
            }
        }

        /// Redraws one cell from the overlay and buffer. An edit the state
        /// refuses, such as `1--` in a decimal cell, stages nothing, and a
        /// refusal that repeats the previous error message changes no
        /// observed property, so SwiftUI does not call `updateNSView` and
        /// the cell would keep showing the refused text.
        private func reloadCell(row: Int, column: Int) {
            guard let tableView, row < tableView.numberOfRows else { return }
            let tableColumn = tableView.column(withIdentifier: .init("col\(column)"))
            guard tableColumn >= 0 else { return }
            tableView.reloadData(
                forRowIndexes: IndexSet(integer: row),
                columnIndexes: IndexSet(integer: tableColumn)
            )
        }
    }
}

/// Cell field that remembers its grid position for edit callbacks.
final class EditableCellField: NSTextField {
    var row = 0
    var columnIndex = 0
    var stamp: GridEditStaging.RowStamp?
    /// The text the grid last drew here; nil before it drew any.
    var shownText: String?
}

extension DataGridView.Coordinator: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let parent, let tableView, tableView.clickedRow >= 0 else { return }

 // Cell viewer — every grid.
        if parent.onViewCell != nil {
            let view = NSMenuItem(
                title: String(localized: "View Cell…", bundle: berryModuleBundle),
                action: #selector(viewCellAction), keyEquivalent: ""
            )
            view.target = self
            menu.addItem(view)
            menu.addItem(.separator())
        }

        if parent.onViewRow != nil {
            let view = NSMenuItem(
                title: String(localized: "View Row Details…", bundle: berryModuleBundle),
                action: #selector(viewRowAction), keyEquivalent: ""
            )
            view.target = self
            menu.addItem(view)
            menu.addItem(.separator())
        }

 // FK jump — only when the clicked column is a foreign key.
        if tableView.clickedColumn >= 0,
           let referenced = parent.foreignKeyTarget?(tableView.clickedColumn) {
            let jump = NSMenuItem(
                title: String(localized: "Jump to \(referenced)", bundle: berryModuleBundle),
                action: #selector(jumpToReferenceAction), keyEquivalent: ""
            )
            jump.target = self
            menu.addItem(jump)
            menu.addItem(.separator())
        }

 // Copy-as — available on every grid, table tabs and editor
        // results alike.
        for (index, format) in parent.copyFormats.enumerated() {
            let item = NSMenuItem(title: format.title, action: #selector(copyAction(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }

        guard parent.isEditable else { return }
        if !parent.copyFormats.isEmpty {
            menu.addItem(.separator())
        }

        if parent.isRowDeleted?(tableView.clickedRow) != true {
            let setNull = NSMenuItem(
                title: String(localized: "Set NULL", bundle: berryModuleBundle),
                action: #selector(setNullAction), keyEquivalent: ""
            )
            setNull.target = self
            menu.addItem(setNull)
        }

        // Only a new row can leave a column to its default.
        if let useDefault = parent.useDefault, tableView.clickedRow >= parent.buffer.rowCount {
            let item = NSMenuItem(title: useDefault.title, action: #selector(useDefaultAction), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }

        if let staging = parent.staging {
            if tableView.clickedColumn >= 0,
               staging.originalValue(row: tableView.clickedRow, column: tableView.clickedColumn) != nil {
                menu.addItem(withTitle: L("Revert Cell"), action: #selector(revertCellAction), keyEquivalent: "").target = self
            }
            let rows = staging.revertible(targetRows()).count
            if rows > 0 {
                let title = rows == 1 ? L("Revert Row") : L("Revert \(rows) Rows")
                menu.addItem(withTitle: title, action: #selector(revertRowsAction), keyEquivalent: "").target = self
            }
        }

        let selectedCount = max(tableView.selectedRowIndexes.count, 1)
        let delete = NSMenuItem(
            title: String(localized: "Delete \(selectedCount) row(s)", bundle: berryModuleBundle),
            action: #selector(deleteRowsAction), keyEquivalent: ""
        )
        delete.target = self
        menu.addItem(delete)

        if parent.onPasteRows != nil, NSPasteboard.general.string(forType: .string) != nil {
            menu.addItem(.separator())
            let paste = NSMenuItem(
                title: String(localized: "Paste Rows", bundle: berryModuleBundle),
                action: #selector(pasteRowsAction), keyEquivalent: ""
            )
            paste.target = self
            menu.addItem(paste)
        }
    }

    private func targetRows() -> [Int] {
        guard let tableView else { return [] }
        var rows = IndexSet(tableView.selectedRowIndexes)
        if tableView.clickedRow >= 0, !rows.contains(tableView.clickedRow) {
            rows = IndexSet(integer: tableView.clickedRow)
        }
        return Array(rows)
    }

    @objc private func copyAction(_ sender: NSMenuItem) {
        guard let parent, sender.tag < parent.copyFormats.count else { return }
        parent.onCopy?(targetRows(), parent.copyFormats[sender.tag])
    }

    @objc private func viewRowAction() {
        guard let tableView, tableView.clickedRow >= 0 else { return }
        parent?.onViewRow?(tableView.clickedRow)
    }

    /// Runs `action` once the text of a cell still being edited is staged: the
    /// action may remove a new row, and the text would then be staged on the
    /// one that takes its number.
    private func afterEditing(_ action: @escaping @MainActor () -> Void) {
        GridEditStaging.endAnyCellEditing(in: tableView?.window, then: action)
    }

    private func onClickedCell(_ action: @escaping @MainActor (DataGridView, Int, Int) -> Void) {
        guard let parent, let tableView, tableView.clickedRow >= 0, tableView.clickedColumn >= 0 else { return }
        let (row, column) = (tableView.clickedRow, tableView.clickedColumn)
        afterEditing { action(parent, row, column) }
    }

    @objc private func viewCellAction() {
        onClickedCell { grid, row, column in
            if let target = grid.cellTarget(row: row, column: column) { grid.onViewCell?(target) }
        }
    }

    @objc private func jumpToReferenceAction() {
        guard let tableView, tableView.clickedRow >= 0, tableView.clickedColumn >= 0 else { return }
        parent?.onJumpToReference?(tableView.clickedRow, tableView.clickedColumn)
    }

    @objc private func setNullAction() { onClickedCell { $0.onSetNull?($1, $2) } }

    @objc private func useDefaultAction() { onClickedCell { $0.useDefault?.action($1, $2) } }

    @objc private func revertCellAction() { onClickedCell { $0.staging?.revertCell(row: $1, column: $2) } }

    @objc private func revertRowsAction() {
        let rows = targetRows()
        afterEditing { [parent] in parent?.staging?.revertRows(rows) }
    }

    @objc private func deleteRowsAction() {
        let rows = targetRows()
        afterEditing { [parent] in parent?.onDeleteRows?(rows) }
    }

    @objc private func pasteRowsAction() {
        parent?.onPasteRows?()
    }
}
