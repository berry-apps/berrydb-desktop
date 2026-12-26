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

    /// Opens the assistant's panel, which explains itself what is missing
    /// when the assistant may not be asked: nil then.
    func openAssistant() -> AIPanelController.Destination? {
        guard let assistant else { return nil }
        showAssistant?()
        // The tab can be in a window of its own.
        window?.makeKeyAndOrderFront(nil)
        return assistant.destination()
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
    /// Nil until it was read.
    @State private var isAboutSecrets: Bool?

    var body: some View {
        if let workspace {
            if query.failure.isConnectionLost {
                if workspace.canReconnect {
                    bar { Button(L("Reconnect"), systemImage: "arrow.clockwise", action: workspace.reconnect).disabled(workspace.isConnecting) }
                }
            } else if let assistant = workspace.assistant, !workspace.isClosed {
                bar { actions(workspace, isReady: assistant.canAskAboutError && !isAsking) }
                    .task { isAboutSecrets = await ErrorQuestion.isAboutSecrets(query.statement, query.failure) }
            }
        }
    }

    private func bar(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                HStack(spacing: BerryTheme.Space.sm, content: content)
                    .controlSize(.small)
                    .lineLimit(1)
                if isAboutSecrets == true {
                    Text(L("Errors about accounts, passwords, keys, tokens or attached files are never sent to the assistant."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, BerryTheme.Space.xs)
        }
    }

    @ViewBuilder
    private func actions(_ workspace: WorkspaceViewModel, isReady: Bool) -> some View {
        let isDisabled = !isReady || query.isTooLong || isAboutSecrets != false
        Group {
            ForEach(ErrorQuestion.Kind.allCases, id: \.self) { kind in
                Button(kind.title) { ask(kind, workspace) }
            }
            if isAboutSecrets != true {
                Button(L("What Is Sent")) { showsQuestion = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsQuestion, arrowEdge: .top) {
                        ErrorQuestionPreview(load: { await readQuestion().value }) { kind, includingValues in
                            showsQuestion = false
                            ask(kind, workspace, includingValues: includingValues)
                        }
                    }
            }
        }
        .disabled(isDisabled)
        .help(query.isTooLong ? L("This statement is too long to send.") : isReady ? "" : L("The assistant is still answering."))
    }

    private func ask(_ kind: ErrorQuestion.Kind, _ workspace: WorkspaceViewModel, includingValues: Bool = false) {
        guard let destination = workspace.openAssistant() else { return }
        isAsking = true
        Task {
            let question = await readQuestion().value
            isAsking = false
            await workspace.assistant?.ask(kind, about: query, question: question, includingValues: includingValues, to: destination)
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

    /// In the conversation, in place of the text for the assistant.
    var message: String {
        switch self {
        case .explain: L("Explain this error")
        case .fix: L("Suggest a fix for this error")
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
    /// Kept, since it is made anew for each change of the choices only.
    @State private var content: ErrorQuestion.Content?
    @State var showsInstructions = false

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Picker(L("Question"), selection: $kind) {
                ForEach(ErrorQuestion.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                if let content {
                    VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                        SentText(text: content.facts)
                        FoldButton(title: L("Instructions for the assistant"), isOpen: $showsInstructions).foregroundStyle(.secondary)
                        if showsInstructions { SentText(text: content.instructions) }
                    }
                    .padding(BerryTheme.Space.sm)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(BerryTheme.Space.md)
                }
            }
            .frame(height: 260)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Toggle(L("Include the values for this question"), isOn: $includesValues).disabled(question == nil)
            Text(L("Without them, values and unknown words are replaced by words such as VALUE_1 and NAME_1, and comments are left out. Names of tables and columns are sent, also those an unknown word resembles. So is a value without quotes that is a word of the query language."))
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
        .task(id: [kind == .fix, includesValues, question == nil]) {
            let content = await question?.content(kind, includingValues: includesValues)
            if !Task.isCancelled { self.content = content }
        }
    }
}

private struct SentText: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A disclosure group draws its arrow in the accent color, the one of the
/// bubble this is in.
private struct FoldButton: View {
    let title: String
    @Binding var isOpen: Bool

    var body: some View {
        Button { isOpen.toggle() } label: { Label(title, systemImage: isOpen ? "chevron.down" : "chevron.right") }
            .buttonStyle(.plain)
            .font(.caption)
            .accessibilityValue(isOpen ? L("Expanded") : L("Collapsed"))
    }
}

/// A question about an error in the conversation: what was asked, and on
/// request the text the assistant got.
struct ErrorQuestionMessage: View {
    let kind: ErrorQuestion.Kind
    let text: String
    let onLayoutChange: () -> Void
    @State var showsText = false

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(kind.message)
            if text.hasSuffix(ErrorQuestion.valuesNote) { Text(L("It was sent with its values.")).font(.caption) }
            FoldButton(title: L("Text for the assistant"), isOpen: $showsText)
            if showsText { SentText(text: text) }
        }
        .onChange(of: showsText) { onLayoutChange() }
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
                Text(fix.droppedComments ? L("It has not been run. The comments are removed.") : L("It has not been run."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("Use in Editor")) { finish(true) }.buttonStyle(.borderedProminent).controlSize(.small).fixedSize()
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
