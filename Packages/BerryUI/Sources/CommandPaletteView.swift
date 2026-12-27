import SwiftUI

/// Global command palette (⌘K): fuzzy-search
/// the workspace's actions and run one without leaving the keyboard. Row/
/// keyboard pattern mirrors `QuickOpenView.swift` — plain Buttons, not
/// `List(selection:)` (same click-to-select bug class avoided there).
struct CommandPaletteView: View {
    let entries: [CommandPaletteEntry]
    let onCancel: () -> Void
 /// NL routing fallback for when no local keyword matches
    /// `AIPanelController.routeCommandPaletteQuery`. `performed` lets this
    /// view dismiss deterministically instead of parsing `reply`'s text.
    let onAskAI: (String) async -> AIPanelController.CommandPaletteOutcome
    /// Shows the AI panel, which explains why the AI gate is closed and
    /// offers the way to open it.
    let onOpenAIPanel: () -> Void

    @State private var query = ""
    @State private var selectedID: String?
    @State private var isAsking = false
    /// The question being asked. Cancelling it stops its turn.
    @State private var asking: Task<Void, Never>?
    @State private var aiMessage: String?
    @FocusState private var searchFocused: Bool

    private var filtered: [CommandPaletteEntry] {
        CommandPaletteEntries.matching(query, in: entries).filter(\.isEnabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true).foregroundStyle(.secondary)
                TextField(L("Type a command…"), text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit(selectHighlightedOrFirst)
            }
            .padding(10)
            Divider()
            if filtered.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { entry in
                            Button { run(entry) } label: {
                                HStack(spacing: 8) {
                                    Text(entry.title)
                                    Spacer(minLength: 0)
                                    Text(entry.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                                .background(
                                    entry.id == selectedID ? Color.accentColor.opacity(0.15) : .clear,
                                    in: RoundedRectangle(cornerRadius: 4)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 460)
        .onAppear {
            searchFocused = true
            selectedID = filtered.first?.id
        }
        .onChange(of: query) { _, _ in
            selectedID = filtered.first?.id
            aiMessage = nil
        }
        .onDisappear { asking?.cancel() }
        .onKeyPress(.escape) { onCancel(); return .handled }
        .onKeyPress(.downArrow) { moveSelection(by: 1); return .handled }
        .onKeyPress(.upArrow) { moveSelection(by: -1); return .handled }
        .onKeyPress(.return, action: { selectHighlightedOrFirst(); return .handled })
    }

    /// No local keyword match: offer to route the query through
 /// `perform_ui_action` instead rather than a dead end.
    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 8) {
            if isAsking {
                ProgressView().controlSize(.small)
                Text(L("Asking AI…")).font(.caption).foregroundStyle(.secondary)
            } else if let aiMessage {
                Text(aiMessage).font(.callout).multilineTextAlignment(.center)
            } else if !query.isEmpty {
                Button(action: askAI) {
                    Label {
                        Text(verbatim: "\(L("Ask AI")): \u{201C}\(query)\u{201D}")
                    } icon: {
                        Image(systemName: "sparkles").accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                Text(L("No matching commands — press Return to ask AI"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(L("No matching commands")).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    private func moveSelection(by delta: Int) {
        guard !filtered.isEmpty else { return }
        let currentIndex = filtered.firstIndex { $0.id == selectedID } ?? (delta > 0 ? -1 : 0)
        let next = max(0, min(filtered.count - 1, currentIndex + delta))
        selectedID = filtered[next].id
    }

    private func selectHighlightedOrFirst() {
        guard !filtered.isEmpty, let entry = filtered.first(where: { $0.id == selectedID }) ?? filtered.first else {
            if !query.isEmpty { askAI() }
            return
        }
        run(entry)
    }

    private func askAI() {
        guard !isAsking, !query.isEmpty else { return }
        isAsking = true
        aiMessage = nil
        let text = query
        asking = Task {
            let outcome = await onAskAI(text)
            guard !Task.isCancelled else { return }
            isAsking = false
            switch outcome {
            case .performed:
                onCancel()
            case .gateClosed:
                onCancel()
                onOpenAIPanel()
            case .reply(let reply):
                aiMessage = reply ?? L("Couldn't find a matching action.")
            }
        }
    }

    private func run(_ entry: CommandPaletteEntry) {
        entry.perform()
        onCancel()
    }
}
