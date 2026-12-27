import BerryDataSourceKit
import SwiftUI

/// One Mongo shell query tab (item 2): script editor on
/// top, one result tab per statement below — the NoSQL sibling of
/// `EditorTabView`.
struct MongoShellTabView: View {
    @Bindable var state: MongoShellTabState
    let session: DataSourceSession?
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
                    pendingEdit: $state.pendingEdit,
                    textBefore: state.proposalPlace.textBefore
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
            onRun: run,
            onStop: { state.cancel() },
            leading: {
                if let session, session.connection is any QueryExplaining { MongoPlanButtons(state: state, session: session) }
            }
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
                                Text(result.plan == nil ? L("Result \(index + 1)") : L("Plan")).font(.caption).lineLimit(1)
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
            headerActions: {
                if let plan = effectiveResult?.plan {
                    PlanActions(plan: plan.result, buffer: plan.buffer, showsOriginal: $state.showsOriginalPlan)
                }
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
        if let plan = effectiveResult?.plan {
            PlanResultView(plan: plan.result, buffer: plan.buffer, showsOriginal: plan.showsOriginal, onStop: { state.cancel() })
        } else if let result = effectiveResult {
            if let failure = result.buffer.failure {
                QueryErrorView(failure: failure, query: session?.failedQuery(
                    id: result.id, in: state, statement: result.script, failure: failure, collections: collections
                ))
            } else {
                VStack(spacing: 0) {
                    DocumentGridView(buffer: result.buffer)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    DataSourceStatusBar(buffer: result.buffer)
                }
            }
        }
    }
}

/// A view of its own, since it looks at the text again at every key press.
private struct MongoPlanButtons: View {
    let state: MongoShellTabState
    let session: DataSourceSession
    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    var body: some View {
        let refusal = state.measureRefusal(on: session)
        button(L("Explain"), "chart.bar.doc.horizontal", .command, help: Text(L("Explain")) + Text(verbatim: "  ⌘E")) {
            state.explain(on: session)
        }
        .disabled(state.isRunning || !state.hasText)
        button(L("Run and Measure"), "stopwatch", [.command, .option], help: measureHelp(refusal)) {
            state.explain(on: session, measuring: MongoShellTabState.measureLimit)
        }
        .disabled(state.isRunning || !state.hasText || refusal != nil)
    }

    private func measureHelp(_ refusal: MongoShellTabState.MeasureRefusal?) -> Text {
        if let reason = refusal?.errorDescription { return Text(verbatim: reason) }
        return Text(L("Run the statement at the cursor and measure each stage. No documents are returned.")) + Text(verbatim: "  ⌥⌘E")
    }

    private func button(
        _ title: String, _ systemImage: String, _ modifiers: EventModifiers, help: Text, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Label(title, systemImage: systemImage) }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .keyboardShortcut("e", modifiers: modifiers)
            .help(help)
    }
}
