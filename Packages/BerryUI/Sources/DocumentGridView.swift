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
        let documents = buffer.items
        context.coordinator.parent = self
        context.coordinator.sync(documents: documents, columns: columns)
    }

    @MainActor
    public final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var tableView: NSTableView?
        var parent: DocumentGridView?
        /// The documents and columns the table view shows. View and Delete
        /// take a document from here, so they never act on one that has come
        /// in its place since.
        private var documents: [BerryDocument] = []
        private var columns: [String] = []
        /// Guards against SwiftUI re-invoking `updateNSView` (→ `sync` → `reloadData`)
        /// while a reload is already in flight — AppKit flags that as a "reentrant
        /// operation in its NSTableView delegate". The nested call is deferred to
        /// the next runloop tick, where it reloads with the latest buffer state.
        private var isReloading = false
        private var pendingSync: (documents: [BerryDocument], columns: [String])?

        func sync(documents: [BerryDocument], columns: [String]) {
            guard let tableView else { return }
            if isReloading {
                let shouldSchedule = pendingSync == nil
                pendingSync = (documents, columns)
                if shouldSchedule {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let latest = self.pendingSync else { return }
                        self.pendingSync = nil
                        self.sync(documents: latest.documents, columns: latest.columns)
                    }
                }
                return
            }
            isReloading = true
            defer { isReloading = false }

            self.documents = documents
            self.columns = columns
            if columnsChanged(columns, in: tableView) { rebuildColumns(columns, in: tableView) }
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
            documents.count
        }

        // MARK: NSTableViewDelegate

        public func tableView(
            _ tableView: NSTableView,
            viewFor tableColumn: NSTableColumn?,
            row: Int
        ) -> NSView? {
            guard let tableColumn,
                  let columnIndex = Int(tableColumn.identifier.rawValue.dropFirst(3)), // "col<i>" → i, O(1)
                  row < documents.count, columnIndex < columns.count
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
            let value = documents[row][columns[columnIndex]] ?? .null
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
        guard let parent, let tableView, tableView.clickedRow >= 0 else { return }

        if parent.onViewDocument != nil {
            let view = NSMenuItem(
                title: String(localized: "View Document…", bundle: berryModuleBundle),
                action: #selector(viewDocumentAction), keyEquivalent: ""
            )
            view.target = self
            menu.addItem(view)
        }

        guard parent.onDelete != nil else { return }
        if parent.onViewDocument != nil { menu.addItem(.separator()) }
        let selectedCount = max(tableView.selectedRowIndexes.count, 1)
        let delete = NSMenuItem(
            title: String(localized: "Delete \(selectedCount) row(s)", bundle: berryModuleBundle),
            action: #selector(deleteRowsAction), keyEquivalent: ""
        )
        delete.target = self
        menu.addItem(delete)
    }

    private func targetDocuments() -> [BerryDocument] {
        guard let tableView else { return [] }
        var rows = IndexSet(tableView.selectedRowIndexes)
        if tableView.clickedRow >= 0, !rows.contains(tableView.clickedRow) {
            rows = IndexSet(integer: tableView.clickedRow)
        }
        return rows.filter(documents.indices.contains).map { documents[$0] }
    }

    @objc private func viewDocumentAction() {
        guard let tableView, documents.indices.contains(tableView.clickedRow) else { return }
        parent?.onViewDocument?(documents[tableView.clickedRow])
    }

    @objc private func deleteRowsAction() {
        parent?.onDelete?(targetDocuments())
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
