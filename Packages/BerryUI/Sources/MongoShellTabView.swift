import BerryDataSourceKit
import SwiftUI

/// One Mongo shell query tab (item 2): script editor on
/// top, one result tab per statement below — the NoSQL sibling of
/// `EditorTabView`.
struct MongoShellTabView: View {
    @Bindable var state: MongoShellTabState
    let session: DataSourceSession?
    let isProduction: Bool
    let collections: [String]
    let onApplyWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onRefreshSchema: (() -> Void)? = nil

    /// Whether the results pane is collapsed (only tab bar visible).
    @State private var resultsCollapsed = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                MongoShellTextView(
                    text: $state.text,
                    documentID: state.id,
                    onCursorMove: { state.cursorLocation = $0 },
                    onRun: run,
                    completionItems: { script, cursor in
                        MongoShellCompletionProvider.suggestions(script: script, utf16Cursor: cursor, collections: collections)
                    },
                    pendingFocus: state.pendingFocus,
                    onDidFocus: { state.pendingFocus = false },
                    pendingEdit: $state.pendingEdit
                )
                .frame(minHeight: 80, maxHeight: .infinity)
                resultsPane
                    .frame(minHeight: resultsCollapsed ? 28 : 80, maxHeight: resultsCollapsed ? 28 : .infinity)
            }
        }
    }

    private var toolbar: some View {
        QueryTabToolbar(
            canRun: session != nil && !state.isRunning,
            isRunning: state.isRunning,
            isProduction: isProduction,
            onRun: run,
            onStop: { state.cancel() }
        )
    }

    private func run() {
        guard let session else { return }
        state.run(session: session, applyWrites: onApplyWrites, onComplete: onRefreshSchema)
    }

    @ViewBuilder
    private var resultsPane: some View {
        QueryResultContainerView(
            isEmpty: state.results.isEmpty,
            isCollapsed: $resultsCollapsed,
            shownTab: effectiveResult?.id,
            tabs: {
                AnyView(
                    HStack(spacing: 2) {
                        ForEach(Array(state.results.enumerated()), id: \.element.id) { index, result in
                            Button {
                                state.selectedResultID = result.id
                            } label: {
                                Text(L("Result \(index + 1)")).font(.caption).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                result.id == state.selectedResultID ? Color.accentColor.opacity(0.15) : .clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                            .help(result.script)
                            .id(result.id)
                        }
                    }
                )
            },
            content: {
                resultContent
            }
        )
    }

    private var effectiveResult: MongoShellResult? {
        state.results.first { $0.id == state.selectedResultID } ?? state.results.last
    }

    @ViewBuilder
    private var resultContent: some View {
        if let result = effectiveResult {
            if let failure = result.buffer.failure {
                QueryErrorView(failure: failure, query: session?.failedQuery(
                    id: result.id, in: state, statement: result.script, failure: failure, collections: collections
                ))
            } else {
                VStack(spacing: 0) {
                    DocumentGridView(buffer: result.buffer)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    DataSourceStatusBar(buffer: result.buffer, showsProductionBadge: isProduction)
                }
            }
        }
    }
}
