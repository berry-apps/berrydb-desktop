import BerryCore
import BerryDataSourceKit
import SwiftUI

/// One collection or point-collection tab: filter and order, result grid
/// and write actions. Every write goes through `onWrite`
/// (`WorkspaceViewModel.applyCollectionWrites`), which approves the changes
/// it is given together, so nothing bypasses the protection gate. Mirrors
/// `TableTabView`'s shape, simplified: writes are single-shot, not staged
/// (see `CollectionTabState`). The filter only ever goes into a read.
struct CollectionTabView: View {
    @Bindable var state: CollectionTabState
    let session: DataSourceSession?
    let onWrite: DocumentEditor.Write
    /// Opens a query tab with a text, which runs when the person runs it.
    var onOpenQuery: ((String) -> Void)?

    /// The document in the sheet.
    @State private var editor: DocumentEditor?
    /// Reads the document that was chosen last.
    @State private var opening: Task<Void, Never>?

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
        .sheet(item: $editor) { editor in
            DocumentCellViewerSheet(editor: editor, session: session, canWrite: canWrite, write: onWrite)
        }
    }

    private func open(_ document: BerryDocument) {
        opening?.cancel()
        opening = Task {
            guard let whole = await state.whole(document), !Task.isCancelled else { return }
            editor = DocumentEditor(whole, isNew: false, canWrite: canWrite, collection: state)
        }
    }

    private func openNew() {
        opening?.cancel()
        editor = DocumentEditor(.object([]), isNew: true, canWrite: canWrite, collection: state)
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
                openNew()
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
                onViewDocument: { open($0) },
                onDelete: { documents in
                    Task { await state.delete(documents) { await onWrite($0, QueryService.writePrompter) } }
                }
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
