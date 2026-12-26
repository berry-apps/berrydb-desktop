import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// One table tab: editable grid + pending-changes bar. The bar's button opens
/// the staged edits as SQL (`ReviewChangesSheet`), and only that sheet runs
/// them.
struct TableTabView: View {
    @Bindable var state: TableTabState
    let session: Session?
 /// FK jump: open the referenced row in another table tab.
    var onOpenReference: ((ForeignKeyInfo, BerryValue) -> Void)?
    /// How the rows are found that a foreign key can refer to.
    var references: ((ForeignKeyInfo) -> ReferenceSource?)?
    /// Runs a read that replaces the rows, after a question when changes are
    /// staged on them.
    let confirmReread: (@escaping @MainActor () -> Void) -> Void
    var onOpenDiagram: () -> Void = {}
    /// The window has no menu item for the review shortcut, so the button of
    /// the pending-changes bar has it.
    var reviewsWithShortcut = false

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = true
    @State private var showSQLExport = false
    @State private var showFilterBuilder = false
    @State private var showExport = false
    @State private var viewerTarget: CellTarget?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            grid
            BufferStatusBar(
                buffer: state.buffer,
                pendingCount: state.pendingCount,
                isApplying: state.isApplying,
                applyError: state.editError ?? state.applyError,
                readOnlyReason: readOnlyReason,
                canEdit: state.canEdit,
                onDiscard: { GridEditStaging.endAnyCellEditing(in: NSApp.keyWindow) { state.discard() } },
                onReview: {
                    guard let session else { return }
                    state.staging.endCellEditing(in: NSApp.keyWindow) { state.openReview(session: session) }
                },
                reviewShortcut: reviewsWithShortcut ? ShortcutStore.shared.keyboardShortcut(for: .saveSQL) : nil,
                rowInspectorOpen: $state.isRowInspectorOpen,
                onLoadMore: session.map { session in { state.loadMore(session: session) } },
                canLoadMore: state.canLoadMore,
                savesOneByOne: session?.supportsTransactions == false,
                applyProgress: state.applyProgress,
                onUndoSave: state.staging.lastSave.map { _ in
                    { if let session { state.openUndo(session: session) } }
                },
                isPreparingUndo: state.staging.undoPreparation != nil,
                savedRowsNote: state.staging.savedRowsNote
            )
        }
        .reviewSheet(for: state.staging)
        .sheet(item: $viewerTarget) { state.viewer(of: $0) }
        .sheet(isPresented: $showExport) {
            ExportSheet(source: state.exportSource(session: session))
        }
        .sheet(isPresented: $showSQLExport) {
            SQLExportSheet(
                source: state.exportSource(session: session),
                load: { await .read(of: state.object, rowsIn: state.buffer.timestampZones, on: session) },
                chooseDestination: { batchSize, definition in
                    guard let session else { return nil }
                    return ExportPanel.chooseSQLDestination(
                        table: definition.target(for: state.object.ref, driver: session.config.driver),
                        dialect: session.dialect,
                        batchSize: batchSize,
                        ddlHeader: definition.ddl,
                        rules: definition.rules
                    )
                }
            )
        }
    }

    private var readOnlyReason: String? {
        if state.isReadOnlyConnection { return ReadOnlyText.reason }
        return state.detailLoaded && !state.canInsert ? L("Read-only: table has no primary key") : nil
    }

    /// Reads the rows again with the filter as it is typed.
    private func reload() {
        guard let session else { return }
        confirmReread { state.reload(session: session) }
    }

    private var headerBar: some View {
        HStack(spacing: 4) {
            ReloadButton { reload() }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(session == nil || state.isApplying)

            Button {
                state.addInsertRow()
            } label: {
                Label(L("Add Row"), systemImage: "plus")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(!state.canInsert || state.buffer.isAppending)
            .help(L("Add Row"))
            .startsWrite()

            Button {
                showExport = true
            } label: {
                Label(L("Export…"), systemImage: "square.and.arrow.up")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(state.buffer.rowCount == 0)
            .help(L("Export…"))

            Button {
                showSQLExport = true
            } label: {
                Label(L("Export SQL…"), systemImage: "curlybraces.square")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(state.buffer.rowCount == 0 || session == nil)
            .help(L("Export SQL…"))

            if state.object.kind == .table, let session, WorkspaceViewModel.hasDiagrams(session.config.driver) {
                Button(action: onOpenDiagram) {
                    Label(L("Diagram"), systemImage: DiagramText.systemImage)
                }
                .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
                .help(L("Show the tables that foreign keys connect to this one"))
            }

            // In a narrow window the field gives way before the buttons'
            // titles are cut.
            Spacer().layoutPriority(-2)

 // Raw WHERE filter — user-authored, same trust as the editor.
            HStack(spacing: 4) {
                Text(verbatim: "WHERE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.secondary)
                TextField(L("filter…"), text: $state.filterClause)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .disabled(state.isApplying)
                    .onSubmit { reload() }
            }
            .padding(.horizontal, 6)
            .frame(minWidth: 120, maxWidth: 220)
            .frame(height: 20)
            .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15), lineWidth: 1))
            .layoutPriority(-1)

            Button {
                showFilterBuilder = true
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(IconButtonStyle(showsLabel: false))
            .help(L("Filter rows"))
            .accessibilityLabel(L("Filter rows"))
            .disabled(state.buffer.columns.isEmpty || state.isApplying)
            .popover(isPresented: $showFilterBuilder, arrowEdge: .bottom) {
                if let session {
                    FilterBuilderPopover(
                        columns: state.buffer.columns.map(\.name),
                        inputs: state.staging.inputs(of: state.buffer.columns),
                        dialect: session.dialect
                    ) { clause in
                        state.filterClause = clause
                        reload()
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(.bar)
    }

    private var grid: some View {
        DataGridView(
            buffer: state.buffer,
            isEditable: state.canInsert,
            staging: state.staging,
            overlay: { row, column in state.displayValue(row: row, column: column) },
            isRowDeleted: { row in state.isRowDeleted(row) },
            onEdit: { row, column, text in state.stageEdit(row: row, column: column, text: text) },
            unsetText: { row, column in
                state.isUnset(row: row, column: column) ? NewCell.unsetText(on: session?.config.driver) : nil
            },
            onSetNull: { row, column in state.stageNull(row: row, column: column) },
            useDefault: (NewCell.unsetAction(on: session?.config.driver), { row, column in
                state.useDefault(row: row, column: column)
            }),
            onDeleteRows: { rows in state.stageDeleteRows(rows) },
            onPasteRows: {
                guard let paste = GridCopy.pasteText() else { return }
                state.pasteRows(paste.text, removingFormulaProtection: paste.formulaProtected)
            },
            copyFormats: GridCopyFormat.allCases,
            onCopy: { rows, format in
                GridCopy.copy(
                    format: format,
                    buffer: state.buffer,
                    rowIndexes: rows,
                    tableRef: state.object.ref,
                    dialect: session?.dialect,
                    in: state.staging
                )
            },
            appendedRowCount: state.staging.newRows.count,
            sortedBy: state.loadedSort,
            onSort: { column, ascending in
                guard let session else { return }
                confirmReread { state.sort(by: column, ascending: ascending, session: session) }
            },
            onViewCell: { viewerTarget = $0 },
            foreignKeyTarget: { column in
                state.foreignKey(forColumnIndex: column)?.referencedTable
            },
            onJumpToReference: { row, column in
                guard let fk = state.foreignKey(forColumnIndex: column),
                      let target = CellTarget.from(
                          buffer: state.buffer,
                          row: row,
                          column: column,
                          overlayValue: state.displayValue(row: row, column: column)
                      )
                else { return }
                onOpenReference?(fk, target.value)
            },
            references: references.map { source in { column in state.foreignKey(forColumnIndex: column).flatMap(source) } }
        )
        .inspectingRows(isOpen: $state.isRowInspectorOpen)
    }
}
