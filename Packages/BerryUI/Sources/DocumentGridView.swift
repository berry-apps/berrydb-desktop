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
    /// The order of the documents, as an arrow in the header of its column.
    var sortedBy: DocumentSort?
    /// Whether a click on the header of a column sorts by it.
    var canSort: ((String) -> Bool)?
    var onSort: ((DocumentSort) -> Void)?
    /// Asks for the documents whose field at a path holds the same value; nil
    /// stands for a document without the field.
    var onFilter: (([String], BerryDocument?) -> Void)?
    /// The store of the documents, which decides what a filter can compare.
    var kind: DataSourceKind = .document

    public init(
        buffer: DataSourceResultBuffer,
        onViewDocument: ((BerryDocument) -> Void)? = nil,
        onDelete: (([BerryDocument]) -> Void)? = nil
    ) {
        self.buffer = buffer
        self.onViewDocument = onViewDocument
        self.onDelete = onDelete
    }

    /// The grid of a collection, which can be filtered and sorted in place.
    init(
        browsing collection: CollectionTabState,
        onViewDocument: @escaping (BerryDocument) -> Void, onDelete: @escaping ([BerryDocument]) -> Void
    ) {
        self.init(buffer: collection.buffer, onViewDocument: onViewDocument, onDelete: onDelete)
        sortedBy = collection.shown.sort
        canSort = { collection.sortProblem($0) == nil }
        onSort = { collection.sort(by: $0) }
        onFilter = { collection.filter(by: $0, $1) }
        kind = collection.kind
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
        /// Drawn for every row that has no such field, which is not the same
        /// as one that holds null.
        private static let noField = L("No field")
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
            showSort(in: tableView)
        }

        private func showSort(in tableView: NSTableView) {
            guard parent?.onSort != nil else { return }
            let shown = (parent?.sortedBy).map { [NSSortDescriptor(key: $0.field, ascending: $0.ascending)] } ?? []
            if tableView.sortDescriptors != shown { tableView.sortDescriptors = shown }
        }

        public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first, let field = descriptor.key else { return }
            let sort = DocumentSort(field: field, ascending: descriptor.ascending)
            // Set by `showSort`, not by a click.
            if sort == parent?.sortedBy { return }
            DispatchQueue.main.async { [weak self] in
                // The click has turned the arrow already, while the documents
                // stay in their order until the new ones are there.
                self?.showSort(in: tableView)
                self?.parent?.onSort?(sort)
            }
        }

        private func columnsChanged(_ columns: [String], in tableView: NSTableView) -> Bool {
            guard tableView.tableColumns.count == columns.count else { return true }
            return zip(tableView.tableColumns, columns).contains { $0.0.title != $0.1 }
        }

        private func rebuildColumns(_ columns: [String], in tableView: NSTableView) {
            // A further page can only add fields. The columns that are there
            // keep the width they were given.
            let shown = tableView.tableColumns
            let keepsColumns = zip(shown, columns).allSatisfy { $0.0.title == $0.1 } && shown.count <= columns.count
            if !keepsColumns {
                for column in shown.reversed() { tableView.removeTableColumn(column) }
            }
            for (index, name) in columns.enumerated().dropFirst(keepsColumns ? shown.count : 0) {
                let column = NSTableColumn(identifier: .init("col\(index)"))
                column.title = name
                column.width = 160
                column.minWidth = 40
                if parent?.onSort != nil, parent?.canSort?(name) == true {
                    column.sortDescriptorPrototype = NSSortDescriptor(key: name, ascending: true)
                }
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
            let value = buffer.items[row][name]
            let isPointID = name == "id" && parent?.showsPoints == true
            let pointID = isPointID ? value.flatMap { PointID($0) } : nil
            cell.stringValue = pointID?.text ?? value?.gridCellString ?? Self.noField
            cell.textColor = (value ?? .null) == .null ? .tertiaryLabelColor : .labelColor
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

        addFilterItems(to: menu, document: buffer.items[tableView.clickedRow], column: tableView.clickedColumn)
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
        delete.toolTip = Self.gapOfDelete(in: parent.kind)
        menu.addItem(delete)
    }

    /// What a delete does not notice. A connection can be set to delete
    /// without a question, which would say it. Elasticsearch deletes only the
    /// version that was compared.
    static func gapOfDelete(in kind: DataSourceKind) -> String? {
        guard kind != .search else { return nil }
        let gap = L("The documents are compared with the server right before, and nothing is deleted if one has changed. A change made while the delete runs is not noticed.")
        return kind == .vector ? gap + " " + CollectionTabState.onlyLoadedVectors : gap
    }

    /// "Filter by This Value" for the clicked cell, and for a document in it
    /// each of its fields.
    private func addFilterItems(to menu: NSMenu, document: BerryDocument, column: Int) {
        guard let parent, parent.onFilter != nil, columns.indices.contains(column) else { return }
        let path = [columns[column]], value = document[columns[column]]
        if DocumentFilter.matching(path, value, kind: parent.kind) != nil {
            let isMissing = value == nil
            menu.addItem(filterItem(isMissing ? L("Filter by This Field Missing") : L("Filter by This Value"), path, value))
        }
        guard let value else { return }
        let fields = Self.fields(of: value, at: path).filter { DocumentFilter.matching($0.path, $0.value, kind: parent.kind) != nil }
        guard !fields.isEmpty else { return }
        let submenu = NSMenu()
        for field in fields {
            let name = field.path.dropFirst().joined(separator: "."), text = field.value.gridCellString
            let shown: String = text.count > 40 ? String(text.prefix(40)) + "…" : text
            submenu.addItem(filterItem("\(name) = \(shown)", field.path, field.value))
        }
        let item = NSMenuItem(title: L("Filter by a Field"), action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
    }

    private func filterItem(_ title: String, _ path: [String], _ value: BerryDocument?) -> NSMenuItem {
        ActionMenuItem(title, key: "", isEnabled: true) { [weak self] in self?.parent?.onFilter?(path, value) }
    }

    /// The single values in `value`, as many as a menu can hold.
    static func fields(of value: BerryDocument, at path: [String]) -> [(path: [String], value: BerryDocument)] {
        guard case .object(let fields) = value, path.count < 4 else { return [] }
        var found: [(path: [String], value: BerryDocument)] = []
        for (name, inner) in fields where found.count < 30 && DocumentFilter.isPathName(name) {
            switch inner {
            case .object: found += Self.fields(of: inner, at: path + [name])
            case .array, .vector: break
            default: found.append((path + [name], inner))
            }
        }
        return found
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
        // A BSON date can lie so far away that `Date.ISO8601FormatStyle` stops
        // the process: seen on macOS 15.8 with Int64.max milliseconds.
        case .date(let v): return ISODate.text(v) ?? ExtendedJSON.text(self)
        case .bson(let v): return v.displayText
        case .vector(let v): return "[\(v.count) dims]"
        case .array: return "[…]"
        case .object: return "{…}"
        }
    }
}
