import BerryDataSourceKit
import SwiftUI

/// One collection or point-collection tab: filter and order, result grid
/// and write actions. Every write goes through `onWrite`
/// (`WorkspaceViewModel.applyDataSourceWrite`), which approves the changes
/// it is given together, so nothing bypasses the protection gate. Mirrors
/// `TableTabView`'s shape, simplified: writes are single-shot, not staged
/// (see `CollectionTabState`). The filter only ever goes into a read.
struct CollectionTabView: View {
    @Bindable var state: CollectionTabState
    let session: DataSourceSession?
    let onWrite: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    /// Opens a query tab with a text, which runs when the person runs it.
    var onOpenQuery: ((String) -> Void)?

    @State private var viewerTarget: DocumentTarget?
    @State private var showInsertSheet = false

 /// Label mode for the exec cluster — shared app-wide setting,
    /// matches `EditorTabView`/`MongoShellTabView`'s toolbar.
    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            CollectionFilterBar(state: state, openQuery: onOpenQuery)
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
                    await save(edited, of: target.document)
                } : nil
            )
        }
        .sheet(isPresented: $showInsertSheet) {
            DocumentCellViewerSheet(
                title: L("Insert Document"),
                document: .object([]),
                kind: state.kind,
                collection: state,
                onSave: { document in await save(document, of: nil) }
            )
        }
    }

    /// Nil when the document was saved or did not change, else the reason.
    private func save(_ edited: BerryDocument, of opened: BerryDocument?) async -> String? {
        do {
            guard let edit = try state.edit(edited, of: opened) else { return nil }
            switch await state.save(edit, of: opened, write: onWrite) {
            case .saved: return nil
            case .refused(let reason): return reason
            case .changedMeanwhile:
                return L("Someone else changed this document after you opened it, so nothing was saved.")
            case .deletedMeanwhile:
                return L("This document was deleted after you opened it. It was not created again.")
            }
        } catch {
            return error.localizedDescription
        }
    }

    @Environment(\.isReadOnlyConnection) private var isReadOnly
    private var canWrite: Bool { session?.capabilities.write == true && !isReadOnly }

    private var headerBar: some View {
        HStack(spacing: 8) {
            ReloadButton { state.run() }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))

            if state.buffer.isReading {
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
            .startsWrite()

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
        } else if state.buffer.state == .complete, state.buffer.itemCount == 0 {
            nothingToShow
        } else {
            DocumentGridView(
                browsing: state,
                onViewDocument: { document in
                    viewerTarget = DocumentTarget(
                        id: CollectionTabState.id(of: document, kind: state.kind), document: document, editable: canWrite
                    )
                },
                onDelete: { documents in Task { await state.delete(documents, write: onWrite) } }
            )
        }
    }

    @ViewBuilder
    private var nothingToShow: some View {
        if state.shown.filter == nil {
            ContentUnavailableView(L("This collection is empty"), systemImage: "tray")
        } else {
            ContentUnavailableView {
                Label(L("No records match"), systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text(L("The collection has no record with these values."))
            } actions: {
                Button(L("Clear Filter")) { state.clearFilter() }
            }
        }
    }

    private var statusBar: some View {
        DataSourceStatusBar(buffer: state.buffer, writeError: state.writeError, collection: state)
    }
}

private struct DocumentTarget: Identifiable {
    let id: BerryDocument
    let document: BerryDocument
    let editable: Bool
}
