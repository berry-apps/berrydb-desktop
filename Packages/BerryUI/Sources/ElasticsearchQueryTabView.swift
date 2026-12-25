import BerryDataSourceKit
import SwiftUI

/// One Elasticsearch query tab: a JSON editor on
/// top, the result grid below — the search-engine sibling of
/// `QdrantQueryTabView`, minus the Form half (no vector-shaped field awkward
/// in JSON, so a form surface adds no value here). Reads stream into the
/// grid; writes (index/update/delete) go through `onApplyWrites` so the
/// danger-gate/confirm is never bypassed.
struct ElasticsearchQueryTabView: View {
    @Bindable var state: ElasticsearchQueryTabState
    let session: DataSourceSession?
    let isProduction: Bool
    let collections: [String]
    let onApplyWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onRefreshSchema: (() -> Void)? = nil
    var onSave: (() -> Void)? = nil

    @AppStorage("berry.showButtonLabels") private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                jsonEditor
                    .frame(minHeight: 140, maxHeight: .infinity)
                resultsPane
                    .frame(minHeight: 100, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        QueryTabToolbar(
            canRun: session != nil && !state.isRunning,
            isRunning: state.isRunning,
            isProduction: isProduction,
            onRun: run,
            onStop: { state.cancel() },
            leading: {
                if let onSave {
                    Button(action: onSave) {
                        Label(L("Save"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                    .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
                    .help(L("Save query"))
                }
            }
        )
    }

    // MARK: - Editor

    private var jsonEditor: some View {
        MongoShellTextView(
            text: $state.rawJSON,
            documentID: state.id,
            onCursorMove: { _ in },
            onRun: run,
            completionItems: { _, _ in [] },
            pendingFocus: state.pendingFocus,
            onDidFocus: { state.pendingFocus = false },
            pendingEdit: $state.pendingEdit
        )
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsPane: some View {
        if let failure = state.failure {
            QueryErrorView(failure: failure, query: session?.failedQuery(
                id: [state.ranText, failure.message], in: state, statement: state.ranText, failure: failure,
                collections: collections
            ))
        } else {
            VStack(spacing: 0) {
                DocumentGridView(buffer: state.buffer)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                DataSourceStatusBar(buffer: state.buffer, showsProductionBadge: isProduction)
            }
        }
    }

    private func run() {
        guard let session else { return }
        state.run(session: session, applyWrites: onApplyWrites, onComplete: onRefreshSchema)
    }
}
