import AppKit
import BerryCore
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
    let collections: [String]
    let onApplyWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onRefreshSchema: (() -> Void)? = nil
    var onSave: (() -> Void)? = nil

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                jsonEditor
                    .frame(minHeight: 80, maxHeight: .infinity)
                resultsPane
                    .frame(minHeight: 80, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        QueryTabToolbar(
            canRun: session != nil && !state.isRunning,
            isRunning: state.isRunning,
            onRun: run,
            onStop: { state.cancel() },
            leading: {
                if let onSave {
                    Button(action: onSave) {
                        Label(L("Save"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                    .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
                    .iconName(L("Save query"))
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
                id: state.runID, in: state, statement: state.ranText, failure: failure,
                collections: collections
            ))
        } else {
            VStack(spacing: 0) {
                if let aggregations = state.buffer.stats?.aggregations {
                    partsBar(aggregations)
                    Divider()
                    if state.shownPart == .aggregations {
                        AggregationsView(source: aggregations, onRun: run)
                    } else {
                        documents
                    }
                } else {
                    documents
                }
                DataSourceStatusBar(buffer: state.buffer, isRunning: state.isRunning)
            }
        }
    }

    private var documents: some View {
        DocumentGridView(buffer: state.buffer)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func partsBar(_ aggregations: String) -> some View {
        HStack {
            Picker(L("Result"), selection: Binding { state.shownPart } set: { state.chosenPart = $0 }) {
                Text(L("Documents")).tag(ElasticsearchQueryTabState.ResultPart.documents)
                Text(L("Aggregations")).tag(ElasticsearchQueryTabState.ResultPart.aggregations)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            if state.shownPart == .aggregations {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(JSONText.laidOut(aggregations, .indented) ?? aggregations, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.iconAction).iconName(L("Copy Aggregations"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }

    private func run() {
        guard let session else { return }
        state.run(session: session, applyWrites: onApplyWrites, onComplete: onRefreshSchema)
    }
}

/// The aggregations of a search as text that can be searched and copied.
private struct AggregationsView: View {
    let source: String
    let onRun: () -> Void
    @State private var json = JSONCellText()

    var body: some View {
        SQLEditorTextView(
            text: $json.text, onCursorMove: { _ in }, onRunCurrent: { _ in onRun() }, onRunAll: onRun,
            highlight: JSONSyntaxHighlighter.highlight, isEditable: false
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: source) { await json.open(source) }
    }
}
