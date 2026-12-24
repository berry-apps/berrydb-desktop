import AppKit
import BerryDataSourceKit
import SwiftUI

/// Result grid for `DataSourceResultBuffer` — the NoSQL/vector sibling of
/// `DataGridView`. NSTableView-backed for the same
/// virtualization reasoning (large result sets) — not a plain SwiftUI
/// List/Table. Columns are the union of top-level `.object` keys in the
/// buffer's first batch (`DataSourceResultBuffer.columns`); a cell whose
/// value is a nested `.object`/`.array` shows a short placeholder. Read-only
/// in the grid itself: editing/inserting is document-granularity (a whole
/// `BerryDocument`, not a single field — Mongo's update wraps a whole `$set`
/// patch, Qdrant's needs vector+payload together), so a cell opens
/// `DocumentCellViewerSheet` on the WHOLE row instead of an inline per-cell
/// edit the way `DataGridView` supports for SQL.
public struct DocumentGridView: NSViewRepresentable {
    private let buffer: DataSourceResultBuffer
    var onViewDocument: ((BerryDocument) -> Void)?
    var onDelete: (([BerryDocument]) -> Void)?

    public init(
        buffer: DataSourceResultBuffer,
        onViewDocument: ((BerryDocument) -> Void)? = nil,
        onDelete: (([BerryDocument]) -> Void)? = nil
    ) {
        self.buffer = buffer
        self.onViewDocument = onViewDocument
        self.onDelete = onDelete
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSScrollView {
        let tableView = NSTableView()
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
        // Read the @Observable properties here so SwiftUI re-invokes this when the buffer changes.
        let columns = buffer.columns
        let rowCount = buffer.itemCount
        context.coordinator.parent = self
        context.coordinator.sync(buffer: buffer, columns: columns, rowCount: rowCount)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var tableView: NSTableView?
        var parent: DocumentGridView?
        private var buffer: DataSourceResultBuffer?
        /// The read of `buffer` that was drawn last. Within one read a
        /// document keeps its row.
        private var drawnRead = 0
        private var columnCount = 0
        /// Guards against SwiftUI re-invoking `updateNSView` (→ `sync` → `reloadData`)
        /// while a reload is already in flight — AppKit flags that as a "reentrant
        /// operation in its NSTableView delegate". The nested call is deferred to
        /// the next runloop tick, where it reloads with the latest buffer state.
        private var isReloading = false
        private var pendingSync: (buffer: DataSourceResultBuffer, columns: [String], rowCount: Int)?

        func sync(buffer: DataSourceResultBuffer, columns: [String], rowCount: Int) {
            self.buffer = buffer
            guard let tableView else { return }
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

            if columns.count != columnCount || columnsChanged(columns, in: tableView) {
                rebuildColumns(columns, in: tableView)
                columnCount = columns.count
            }
            drawnRead = buffer.readCount
            // Also for as many rows as before: another buffer, or the same one
            // read again, can hold other documents.
            tableView.reloadData()
        }

        private func columnsChanged(_ columns: [String], in tableView: NSTableView) -> Bool {
            guard tableView.tableColumns.count == columns.count else { return true }
            return zip(tableView.tableColumns, columns).contains { $0.0.title != $0.1 }
        }

        private func rebuildColumns(_ columns: [String], in tableView: NSTableView) {
            for column in tableView.tableColumns.reversed() {
                tableView.removeTableColumn(column)
            }
            for (index, name) in columns.enumerated() {
                let column = NSTableColumn(identifier: .init("col\(index)"))
                column.title = name
                column.width = 160
                column.minWidth = 40
                tableView.addTableColumn(column)
            }
        }

        // MARK: NSTableViewDataSource

        public func numberOfRows(in tableView: NSTableView) -> Int {
            buffer?.itemCount ?? 0
        }

        // MARK: NSTableViewDelegate

        public func tableView(
            _ tableView: NSTableView,
            viewFor tableColumn: NSTableColumn?,
            row: Int
        ) -> NSView? {
            guard let buffer, let tableColumn,
                  let columnIndex = Int(tableColumn.identifier.rawValue.dropFirst(3)), // "col<i>" → i, O(1)
                  row < buffer.items.count, columnIndex < buffer.columns.count
            else { return nil }

            let identifier = NSUserInterfaceItemIdentifier("cell")
            let cell: NSTextField
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField {
                cell = reused
            } else {
                cell = NSTextField(labelWithString: "")
                cell.identifier = identifier
                cell.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                cell.lineBreakMode = .byTruncatingTail
                cell.maximumNumberOfLines = 1
                cell.isBordered = false
                cell.drawsBackground = false
            }
            let key = buffer.columns[columnIndex]
            let value = buffer.items[row][key] ?? .null
            cell.stringValue = value.gridCellString
            cell.textColor = value == .null ? .tertiaryLabelColor : .labelColor
            return cell
        }

        // MARK: Context menu (View Document… / Delete)

        func installMenu(on tableView: NSTableView) {
            let menu = NSMenu()
            menu.delegate = self
            tableView.menu = menu
        }
    }
}

extension DocumentGridView.Coordinator: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Documents that were read after the last drawing are not the ones the
        // click was on.
        guard let parent, let tableView, let buffer, buffer.readCount == drawnRead,
              buffer.items.indices.contains(tableView.clickedRow)
        else { return }

        if parent.onViewDocument != nil {
            let view = NSMenuItem(
                title: String(localized: "View Document…", bundle: berryModuleBundle),
                action: #selector(viewDocumentAction(_:)), keyEquivalent: ""
            )
            view.target = self
            view.representedObject = buffer.items[tableView.clickedRow]
            menu.addItem(view)
        }

        guard parent.onDelete != nil else { return }
        if parent.onViewDocument != nil { menu.addItem(.separator()) }
        let selected = tableView.selectedRowIndexes
        let rows = selected.contains(tableView.clickedRow) ? selected : [tableView.clickedRow]
        let documents = rows.filter(buffer.items.indices.contains).map { buffer.items[$0] }
        let delete = NSMenuItem(
            title: String(localized: "Delete \(documents.count) row(s)", bundle: berryModuleBundle),
            action: #selector(deleteRowsAction(_:)), keyEquivalent: ""
        )
        delete.target = self
        delete.representedObject = documents
        menu.addItem(delete)
    }

    // The documents are those the menu was opened on: the collection can be
    // read again before an item is chosen.

    @objc private func viewDocumentAction(_ item: NSMenuItem) {
        guard let document = item.representedObject as? BerryDocument else { return }
        parent?.onViewDocument?(document)
    }

    @objc private func deleteRowsAction(_ item: NSMenuItem) {
        guard let documents = item.representedObject as? [BerryDocument] else { return }
        parent?.onDelete?(documents)
    }
}

extension BerryDocument {
    /// Shared across every date cell — `ISO8601DateFormatter()` is costly to
    /// allocate and `gridCellString` runs per visible cell while scrolling.
    /// `nonisolated(unsafe)`: only ever read on the main actor (the table
    /// delegate) and `ISO8601DateFormatter.string(from:)` is read-only here.
    nonisolated(unsafe) fileprivate static let gridDateFormatter = ISO8601DateFormatter()

    /// One-line grid-cell rendering — nested containers collapse to a short
    /// placeholder; the full value opens in `DocumentCellViewerSheet`.
    var gridCellString: String {
        switch self {
        case .null: return "NULL"
        case .bool(let v): return v ? "true" : "false"
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .string(let v): return v
        case .binary(let v):
            let hex = v.prefix(8).map { String(format: "%02x", $0) }.joined()
            return "0x" + hex + (v.count > 8 ? "…" : "")
        case .objectID(let v): return v
        case .date(let v): return Self.gridDateFormatter.string(from: v)
        case .vector(let v): return "[\(v.count) dims]"
        case .array: return "[…]"
        case .object: return "{…}"
        }
    }
}
