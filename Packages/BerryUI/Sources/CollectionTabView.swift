import BerryDataSourceKit
import SwiftUI

/// One collection or point-collection tab: query parameters, result grid
/// and write actions. Every write goes through `onWrite`
/// (`WorkspaceViewModel.applyDataSourceWrite`), which approves the changes
/// it is given together, so nothing bypasses the protection gate. Mirrors
/// `TableTabView`'s shape, simplified: writes are single-shot, not staged
/// (see `CollectionTabState`).
struct CollectionTabView: View {
    @Bindable var state: CollectionTabState
    let session: DataSourceSession?
    let isProduction: Bool
    let onWrite: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome

    @State private var viewerTarget: DocumentTarget?
    @State private var showInsertSheet = false
    @State private var writeError: String?

 /// Label mode for the exec cluster — shared app-wide setting,
    /// matches `EditorTabView`/`MongoShellTabView`'s toolbar.
    @AppStorage("berry.showButtonLabels") private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            grid
            statusBar
        }
        .sheet(item: $viewerTarget) { target in
            DocumentCellViewerSheet(
                title: state.ref.name,
                document: target.document,
                kind: state.kind,
                collection: state,
                onSave: target.editable ? { edited in
                    await state.save(edited, opened: target.document, write: onWrite)
                } : nil
            )
        }
        .sheet(isPresented: $showInsertSheet) {
            DocumentCellViewerSheet(
                title: L("Insert Document"),
                document: .object([]),
                kind: state.kind,
                collection: state,
                onSave: { document in await state.save(document, opened: nil, write: onWrite) }
            )
        }
    }

    private var canWrite: Bool { session?.capabilities.write == true }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button {
                state.run()
            } label: {
                Label(L("Reload"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .keyboardShortcut("r", modifiers: .command)

            if state.buffer.state == .running {
                ProgressView().controlSize(.small)
                Button {
                    state.cancel()
                } label: {
                    Label(L("Stop"), systemImage: "stop.fill")
                }
                .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            }

            Button {
                showInsertSheet = true
            } label: {
                Label(L("Insert…"), systemImage: "plus")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(!canWrite)

            Spacer()
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(.bar)
    }



    @ViewBuilder
    private var grid: some View {
        if case .failed(let message) = state.buffer.state {
            QueryErrorView(message: message)
        } else {
            DocumentGridView(
                buffer: state.buffer,
                onViewDocument: { row in
                    guard row < state.buffer.items.count else { return }
                    let doc = state.buffer.items[row]
                    viewerTarget = DocumentTarget(
                        id: CollectionTabState.id(of: doc, kind: state.kind),
                        document: doc,
                        editable: canWrite
                    )
                },
                onDeleteRows: { rows in
                    // The write model carries one id per `.delete`, so the
                    // selected rows become one change each, approved
                    // together: one confirmation for the selection, not one
                    // per row.
                    Task {
                        let deletes = rows.sorted(by: >).filter { $0 < state.buffer.items.count }.map { row in
                            DataSourceChangeSet.delete(
                                collection: state.ref.name,
                                id: CollectionTabState.id(of: state.buffer.items[row], kind: state.kind)
                            )
                        }
                        guard !deletes.isEmpty else { return }
                        if case .failed(let message) = await onWrite(deletes).outcome {
                            writeError = message
                        } else {
                            writeError = nil
                        }
                        state.run()
                    }
                }
            )
        }
    }

    private var statusBar: some View {
        DataSourceStatusBar(buffer: state.buffer, showsProductionBadge: isProduction, writeError: writeError)
    }
}

private struct DocumentTarget: Identifiable {
    let id: BerryDocument
    let document: BerryDocument
    let editable: Bool
}
