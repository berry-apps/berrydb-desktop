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
    let onWrite: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onFindSimilar: ((PointID, VectorField, String) -> Void)?

    @State private var viewerTarget: DocumentTarget?
    @State private var showInsertSheet = false

 /// Label mode for the exec cluster — shared app-wide setting,
    /// matches `EditorTabView`/`MongoShellTabView`'s toolbar.
    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            grid
            statusBar
        }
        .task(id: state.buffer.state) {
            if state.buffer.state == .complete { await state.readVectorFields() }
        }
        .onChange(of: state.loadsVectors) { state.run() }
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

    @Environment(\.isReadOnlyConnection) private var isReadOnly
    private var canWrite: Bool { session?.capabilities.write == true && !isReadOnly }

    private var headerBar: some View {
        HStack(spacing: 8) {
            ReloadButton { state.run() }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))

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
            .startsWrite()

            if state.kind == .vector {
                Toggle(L("Load Vectors"), isOn: $state.loadsVectors)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help(L("Shows the vectors of the points, which can take much longer to read"))
            }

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
            documents
        }
    }

    private var documents: DocumentGridView {
        var grid = DocumentGridView(
            buffer: state.buffer,
            onViewDocument: { document in Task { await open(document) } },
            onDelete: { documents in Task { await state.delete(documents, write: onWrite) } }
        )
        grid.showsPoints = state.kind == .vector
        if let onFindSimilar, !state.vectorFields.isEmpty {
            grid.points = PointGrid(
                fields: state.vectorFields,
                onFindSimilar: { id, field in onFindSimilar(id, field, state.ref.name) },
                onCopyVector: { document, field in Task { await state.copyVector(field, of: document) } }
            )
        }
        return grid
    }

    private func open(_ document: BerryDocument) async {
        guard let whole = await state.whole(document) else { return }
        viewerTarget = DocumentTarget(
            id: CollectionTabState.id(of: whole, kind: state.kind), document: whole, editable: canWrite
        )
    }

    private var statusBar: some View {
        DataSourceStatusBar(
            buffer: state.buffer, writeError: state.writeError, isBrowsing: true
        )
    }
}

private struct DocumentTarget: Identifiable {
    let id: BerryDocument
    let document: BerryDocument
    let editable: Bool
}
