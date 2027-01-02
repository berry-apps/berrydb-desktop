import AppKit
import BerryCore
import BerryDataSourceKit
import SwiftUI

/// One Elasticsearch query tab: a JSON editor on
/// top, the result grid below — the search-engine sibling of
/// `QdrantQueryTabView`, minus the Form half (no vector-shaped field awkward
/// in JSON, so a form surface adds no value here). Reads stream into the
/// grid; writes (index/update/delete) go through `onApplyWrites` so the
/// danger-gate/confirm is never bypassed. The rows of an ES|QL query are shown
/// in the grid of SQL results.
struct ElasticsearchQueryTabView: View {
    @Bindable var state: ElasticsearchQueryTabState
    let session: DataSourceSession?
    let collections: [String]
    let onApplyWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onRefreshSchema: (() -> Void)? = nil
    var onSave: (() -> Void)? = nil

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false
    @State private var showsExport = false
    @State private var viewedCell: CellTarget?
    @State private var isRowInspectorOpen = false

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
            },
            trailing: {
                if state.canStartESQL {
                    Button(L("Write ES|QL")) { state.startESQL() }
                        .controlSize(.small)
                        .help(L("Replaces the text with an ES|QL query. It needs Elasticsearch 8.11 or later."))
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
            completionItems: { suggestions(for: $0, utf16Cursor: $1) },
            pendingFocus: state.pendingFocus,
            onDidFocus: { state.pendingFocus = false },
            pendingEdit: $state.pendingEdit,
            textBefore: state.proposalPlace.textBefore
        )
        .task(id: NamesNeeded(text: state.rawJSON, session: session?.id)) { await readNames() }
    }

    private struct NamesNeeded: Equatable {
        let text: String
        let session: UUID?
    }

    /// From the names already read: nothing is asked of the server here.
    private func suggestions(for text: String, utf16Cursor: Int) -> [CompletionItem] {
        guard let names = session?.searchNames else { return [] }
        return ElasticsearchCompletion.items(
            in: text, utf16Cursor: utf16Cursor, indexes: names.indexes, fields: { names.fields(of: $0) }
        )
    }

    /// Runs again for each change of the text, so it waits until the user
    /// pauses.
    private func readNames() async {
        guard let session, let connection = session.connection as? any SearchNaming else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard !Task.isCancelled else { return }
        await session.searchNames.read(ElasticsearchCompletion.indexNames(in: state.rawJSON), on: connection)
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsPane: some View {
        if let failure = state.failure {
            QueryErrorView(failure: failure, query: failedQuery(failure))
        } else if state.ranESQL {
            rows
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

    /// The assistant is not asked about ES|QL: masking the values of a text in
    /// three quotes is not known to be complete.
    private func failedQuery(_ failure: QueryFailure) -> FailedQuery? {
        if state.ranESQL, !failure.isConnectionLost { return nil }
        return session?.failedQuery(
            id: state.runID, in: state, statement: state.ranText, failure: failure, collections: collections
        )
    }

    private var rows: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { showsExport = true } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.iconAction).iconName(L("Export…"))
                    .disabled(state.isRunning || state.rows.rowCount == 0)
                    .sheet(isPresented: $showsExport) { ExportSheet(source: exportSource) }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            Divider()
            DataGridView(
                buffer: state.rows, isEditable: false, copyFormats: [.csv, .json, .markdown, .html],
                onCopy: { rows, format in
                    GridCopy.copy(format: format, buffer: state.rows, rowIndexes: rows, tableRef: nil, dialect: nil)
                },
                onViewCell: { viewedCell = $0 }
            )
            .inspectingRows(isOpen: $isRowInspectorOpen)
            .id(state.runID)
            .sheet(item: $viewedCell) { cell in
                CellViewerSheet(value: cell.value, columnName: cell.columnName, isJSONColumn: cell.isJSON, onSave: nil)
            }
            BufferStatusBar(buffer: state.rows, rowInspectorOpen: $isRowInspectorOpen)
        }
    }

    private var exportSource: ExportSource {
        let notes = state.rows.stats?.notices.map(\.text) ?? []
        return ExportSource(
            kind: .statement, buffer: state.rows, query: nil,
            loadedRowsOnlyReason: notes.isEmpty ? nil : notes.joined(separator: "\n"),
            offersEveryRowFirst: false, sheetName: state.title
        )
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
