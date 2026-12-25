import BerryCore
import BerryStore
import SwiftUI

extension WorkspaceViewModel {
    /// The saved connection a lost one can be opened again with.
    private var profileToReconnect: ConnectionProfile? { profiles.first { $0.id == activeProfileID } }
    var canReconnect: Bool { profileToReconnect != nil }

    func reconnect() {
        guard let profile = profileToReconnect else { return }
        confirmingConnect(.reconnecting) { [self] in await connect(profile: profile, alreadyBegun: true) }
    }

    /// Opens the assistant's panel and asks. The panel explains itself what
    /// is missing when the assistant may not be asked.
    func ask(_ kind: ErrorQuestion.Kind, about query: FailedQuery, question: ErrorQuestion, includingValues: Bool = false) {
        guard let assistant else { return }
        showAssistant?()
        // The tab can be in a window of its own.
        window?.makeKeyAndOrderFront(nil)
        Task { await assistant.ask(kind, about: query, question: question, includingValues: includingValues) }
    }

    /// Replaces the failed statement in its tab, which one Undo takes back,
    /// or opens a tab when the statement is no longer there. Running it is
    /// left to the user, with every question a statement of theirs gets.
    func use(_ fix: AIPanelController.Fix) {
        let tab = tabs.first { $0.failedQueryTab === fix.query.tab }
        guard let tab, fix.query.tab.replaceStatement(of: fix.query, with: fix.statement) else {
            return fix.query.tab.openInNewTab(fix.statement, of: self)
        }
        if detachedTabIDs.contains(tab.id) { showDetachedTab?(tab.id) } else { activeTabID = tab.id }
    }
}

/// What can be done about an error, below it: ask the assistant, or open a
/// lost connection again.
struct ErrorActionsBar: View {
    let query: FailedQuery
    @Environment(WorkspaceViewModel.self) private var workspace: WorkspaceViewModel?
    /// Read once, so that the preview and the message are the same.
    @State private var question: Task<ErrorQuestion, Never>?
    @State private var isAsking = false
    @State private var showsQuestion = false

    var body: some View {
        if let workspace {
            if query.failure.isConnectionLost {
                if workspace.canReconnect {
                    bar { Button(L("Reconnect"), systemImage: "arrow.clockwise", action: workspace.reconnect).disabled(workspace.isConnecting) }
                }
            } else if let assistant = workspace.assistant, !workspace.isClosed {
                bar { actions(workspace, isReady: assistant.canAskAboutError && !isAsking) }
            }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: BerryTheme.Space.sm, content: content)
                .controlSize(.small)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, BerryTheme.Space.md)
                .padding(.vertical, BerryTheme.Space.xs)
        }
    }

    @ViewBuilder
    private func actions(_ workspace: WorkspaceViewModel, isReady: Bool) -> some View {
        let isDisabled = !isReady || query.isTooLong
        Group {
            ForEach(ErrorQuestion.Kind.allCases, id: \.self) { kind in
                Button(kind.title) { ask(kind, workspace) }
            }
            Button(L("What Is Sent")) { showsQuestion = true }
                .buttonStyle(.link)
                .popover(isPresented: $showsQuestion, arrowEdge: .top) {
                    ErrorQuestionPreview(load: { await readQuestion().value }) { kind, includingValues in
                        showsQuestion = false
                        ask(kind, workspace, includingValues: includingValues)
                    }
                }
        }
        .disabled(isDisabled)
        .help(query.isTooLong ? L("This statement is too long to send.") : isReady ? "" : L("The assistant is still answering."))
    }

    private func ask(_ kind: ErrorQuestion.Kind, _ workspace: WorkspaceViewModel, includingValues: Bool = false) {
        isAsking = true
        Task {
            let question = await readQuestion().value
            isAsking = false
            workspace.ask(kind, about: query, question: question, includingValues: includingValues)
        }
    }

    private func readQuestion() -> Task<ErrorQuestion, Never> {
        if let question { return question }
        let task = Task { await query.question() }
        question = task
        return task
    }
}

extension ErrorQuestion.Kind {
    var title: String {
        switch self {
        case .explain: L("Explain Error")
        case .fix: L("Suggest a Fix")
        }
    }
}

/// The text of a question as it would be sent, before anything is.
struct ErrorQuestionPreview: View {
    let load: () async -> ErrorQuestion
    let ask: (ErrorQuestion.Kind, _ includingValues: Bool) -> Void
    @State var question: ErrorQuestion?
    @State var kind = ErrorQuestion.Kind.explain
    /// Forgotten with the popover: it is a choice for one question.
    @State var includesValues = false

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Picker(L("Question"), selection: $kind) {
                ForEach(ErrorQuestion.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                if let question {
                    Text(verbatim: question.content(kind, includingValues: includesValues).text)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(BerryTheme.Space.sm)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(BerryTheme.Space.md)
                }
            }
            .frame(height: 260)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Toggle(L("Include the values for this question"), isOn: $includesValues)
            Text(L("Without them, every value is replaced by a word such as VALUE_1. Passwords are always left out."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(kind.title) { ask(kind, includesValues) }
                    .buttonStyle(.borderedProminent)
                    .disabled(question == nil)
            }
        }
        .padding(BerryTheme.Space.md)
        .frame(width: 440)
        .task { if question == nil { question = await load() } }
    }
}

/// A corrected statement in the assistant's panel, against the one that
/// failed.
struct FixCard: View {
    let fix: AIPanelController.Fix
    /// Whether to put it into the editor.
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            HStack {
                Text(L("Corrected statement")).font(.headline)
                Spacer()
                CopyButton(text: fix.statement, help: L("Copy"))
                Button(L("Close"), systemImage: "xmark") { finish(false) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(L("Close"))
            }
            ViewThatFits(in: .vertical) {
                changes
                ScrollView { changes }
            }
            .frame(maxHeight: 180)
            .fixedSize(horizontal: false, vertical: true)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Text(L("It has not been run."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("Use in Editor")) { finish(true) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    private var changes: some View {
        let lines = LineChange.changes(from: fix.query.statement, to: fix.statement)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { row(lines[$0]) }
        }
        .font(.system(.caption, design: .monospaced))
        .textSelection(.enabled)
        .padding(.vertical, BerryTheme.Space.xs)
    }

    private func row(_ change: LineChange) -> some View {
        let (sign, text, color, label): (String, String, Color, String) = switch change {
        case .same(let line): (" ", line, .clear, line)
        case .removed(let line): ("−", line, .red, L("Removed: \(line)"))
        case .added(let line): ("+", line, .green, L("Added: \(line)"))
        }
        return HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            Text(verbatim: sign).foregroundStyle(.secondary)
            Text(verbatim: text).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, BerryTheme.Space.sm)
        .background(color.opacity(0.15))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: label))
    }
}
