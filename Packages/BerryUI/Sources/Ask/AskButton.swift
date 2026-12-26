import SwiftUI

/// Opens the questions about the screen it is on. Also opened from the menu,
/// the palette and with a shortcut, in the focused pane.
struct AskButton: View {
    let screen: AskScreen
    /// With nothing on the screen there is nothing to ask.
    var isEmpty = false
    var showsTitle = true
    @Environment(WorkspaceViewModel.self) private var workspace: WorkspaceViewModel?
    @Environment(\.isInFocusedPane) private var isInFocusedPane
    /// Made when Ask is opened, so that what is read there is what is sent,
    /// also when the screen changes meanwhile.
    @State private var offer: AskOffer?

    var body: some View {
        if let workspace, workspace.assistant != nil, !workspace.isClosed {
            Button { offer = workspace.askOffer(for: screen) } label: {
                if showsTitle {
                    Label(L("Ask…"), systemImage: "sparkles")
                } else {
                    Image(systemName: "sparkles").accessibilityLabel(L("Ask…"))
                }
            }
            .fixedSize()
            .disabled(isEmpty)
            .help(helpText)
            .popover(isPresented: Binding(get: { offer != nil }, set: { if !$0 { offer = nil } }), arrowEdge: .bottom) {
                if let offer {
                    AskPopover(offer: offer, openAssistant: { close(workspace, asking: nil) }, ask: { close(workspace, asking: ($0, $1)) })
                }
            }
            .onChange(of: workspace.askRequest, initial: true) { _, request in
                guard request == screen, isInFocusedPane else { return }
                workspace.askRequest = nil
                offer = workspace.askOffer(for: screen)
            }
        }
    }

    private var helpText: String {
        guard !isEmpty else { return L("There is nothing here to ask about yet.") }
        return L("Ask the assistant about what is on this screen") + "  " + ShortcutStore.shared.shortcut(for: .askAboutScreen).display
    }

    private func close(_ workspace: WorkspaceViewModel, asking: (ScreenQuestion, ScreenQuestion.Asked)?) {
        offer = nil
        // Without a place to send it to, the panel shows what is missing.
        guard let destination = workspace.openAssistant(), let (question, asked) = asking else { return }
        Task { await workspace.assistant?.ask(question, asked, to: destination) }
    }
}

/// The questions, and the text each of them sends.
struct AskPopover: View {
    let offer: AskOffer
    let openAssistant: () -> Void
    let ask: (ScreenQuestion, ScreenQuestion.Asked) -> Void

    var body: some View {
        switch offer {
        case .ready(let question): AskForm(question: question) { ask(question, $0) }
        case .notNow(let reason): message(reason) {}
        case .off(let reason):
            message(reason) {
                Button(L("Open the Assistant"), action: openAssistant).keyboardShortcut(.defaultAction)
            }
        }
    }

    private func message(_ text: String, @ViewBuilder _ button: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(minLength: 0)
                button()
            }
        }
        .padding(BerryTheme.Space.md)
        .frame(width: 320, alignment: .leading)
    }
}

/// The first question is chosen, so Return alone asks it. The arrow keys
/// choose another one and Tab leads to the field for a question of one's own.
struct AskForm: View {
    let question: ScreenQuestion
    let ask: (ScreenQuestion.Asked) -> Void
    @State private var chosen: PreparedQuestion?
    @State private var own = ""
    @State private var showsInstructions: Bool
    @FocusState private var focus: Field?

    private enum Field { case list, own }

    init(question: ScreenQuestion, showsInstructions: Bool = false, ask: @escaping (ScreenQuestion.Asked) -> Void) {
        self.question = question
        self.ask = ask
        _chosen = State(initialValue: question.prepared.first)
        _showsInstructions = State(initialValue: showsInstructions)
    }

    /// Nil while there is no question.
    private var asked: ScreenQuestion.Asked? {
        if let chosen { return .prepared(chosen) }
        let text = own.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : .own(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            Text(verbatim: question.about)
                .font(.headline)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            List(question.prepared, id: \.self, selection: $chosen) { Text($0.title).lineLimit(1).tag($0) }
                .listStyle(.bordered)
                .frame(height: CGFloat(question.prepared.count) * 24 + 12)
                .focused($focus, equals: .list)
                .accessibilityLabel(L("Question"))
            TextField(L("Or type a question"), text: $own, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .own)
                .onChange(of: own) { _, text in if !text.isEmpty { chosen = nil } }
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(L("What Is Sent")).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                sent
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer(minLength: 0)
                Button(L("Ask")) { if let asked { ask(asked) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(asked == nil)
            }
        }
        .padding(BerryTheme.Space.md)
        .frame(width: 440)
        .defaultFocus($focus, .list)
    }

    private var sent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                SentText(text: question.facts)
                FoldButton(title: L("Instructions for the assistant"), isOpen: $showsInstructions).foregroundStyle(.secondary)
                if showsInstructions, let asked { SentText(text: question.instructions(for: asked)) }
            }
            .padding(BerryTheme.Space.sm)
        }
        .frame(height: 200)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }

    private var note: String {
        let masks = L("Values and unknown words are left out or replaced by words such as VALUE_1. Nothing is run.")
        guard question.listed < question.total else { return masks }
        return L("\(question.listed) of \(question.total) entries fit into one question.") + " " + masks
    }
}
