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
    /// Whether the documents are the points of a vector store.
    var showsPoints = false
    /// For a store of vectors, once its vectors are known.
    var points: PointGrid?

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
        _ = (buffer.columns, buffer.itemCount)
        context.coordinator.parent = self
        context.coordinator.sync(buffer: buffer)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var tableView: NSTableView?
        var parent: DocumentGridView?
        /// Holds the documents the table view shows. The coordinator keeps no
        /// copy of the array: the buffer would then copy all of it for each
        /// batch that arrives.
        private var buffer: DataSourceResultBuffer?
        /// The read of `buffer` that was drawn last. Within one read a
        /// document keeps its row.
        private var drawnRead = 0
        private var columns: [String] = []
        /// Shown after `columns`, in place of the field that holds them.
        private var vectors: [VectorField] = []
        /// Guards against SwiftUI re-invoking `updateNSView` (→ `sync` → `reloadData`)
        /// while a reload is already in flight — AppKit flags that as a "reentrant
        /// operation in its NSTableView delegate". The nested call is deferred to
        /// the next runloop tick, where it reloads with the latest buffer state.
        private var isReloading = false
        private var pendingSync: DataSourceResultBuffer?

        func sync(buffer: DataSourceResultBuffer) {
            guard let tableView else { return }
            if isReloading {
                let shouldSchedule = pendingSync == nil
                pendingSync = buffer
                if shouldSchedule {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let latest = self.pendingSync else { return }
                        self.pendingSync = nil
                        self.sync(buffer: latest)
                    }
                }
                return
            }
            isReloading = true
            defer { isReloading = false }

            self.buffer = buffer
            drawnRead = buffer.readCount
            // The answer to a write has no points.
            vectors = buffer.columns.contains("id") ? parent?.points?.fields ?? [] : []
            columns = buffer.columns.filter { $0 != PointGrid.key || vectors.isEmpty }
            let titles = columns + vectors.map(PointGrid.title(of:))
            if columnsChanged(titles, in: tableView) { rebuildColumns(titles, in: tableView) }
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
            guard let tableColumn,
                  let columnIndex = Int(tableColumn.identifier.rawValue.dropFirst(3)), // "col<i>" → i, O(1)
                  let buffer, row < buffer.itemCount, columnIndex < columns.count + vectors.count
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
            if columnIndex >= columns.count {
                let text = PointGrid.text(of: vectors[columnIndex - columns.count], in: buffer.items[row])
                cell.stringValue = text ?? L("not loaded")
                cell.textColor = text == nil ? .tertiaryLabelColor : .labelColor
                cell.toolTip = text == nil ? parent?.points.map { L("To see the vectors, turn on “\($0.loadingControl)”.") } : nil
                return cell
            }
            cell.toolTip = nil
            let name = columns[columnIndex]
            let value = buffer.items[row][name] ?? .null
            let isPointID = name == "id" && parent?.showsPoints == true
            cell.stringValue = (isPointID ? PointID(value)?.text : nil) ?? value.gridCellString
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

        let clicked = tableView.clickedColumn - columns.count
        let vector = vectors.indices.contains(clicked) ? vectors[clicked] : nil
        for item in parent.points?.menuItems(for: buffer.items[tableView.clickedRow], field: vector) ?? [] {
            menu.addItem(item)
        }

        guard parent.onDelete != nil else { return }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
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
    /// One-line grid-cell rendering — nested containers collapse to a short
    /// placeholder; the full value opens in `DocumentCellViewerSheet`.
    var gridCellString: String {
        switch self {
        case .null: return "NULL"
        case .bool(let v): return v ? "true" : "false"
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        case .string(let v): return v
        case .binary(let v): return BSONValue.hexPreview(v)
        case .objectID(let v): return v
        case .date(let v): return ISODate.text(v) ?? v.formatted(.iso8601)
        case .bson(let v): return v.displayText
        case .vector(let v): return "[\(v.count) dims]"
        case .array: return "[…]"
        case .object: return "{…}"
        }
    }
}
