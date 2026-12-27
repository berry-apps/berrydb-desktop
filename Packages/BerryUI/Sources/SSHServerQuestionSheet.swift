import BerryTunnel
import SwiftUI

/// Shows what an SSH server asks during the sign-in, such as a one-time
/// code, and its texts without a question, such as a link to approve. The
/// words are the server's, so its name stands first.
struct SSHServerQuestionSheet: View {
    let conversation: SSHServerConversation
    /// Also closes the sheet.
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch conversation.state {
            case .asking(let question):
                SSHServerQuestionForm(question: question, onAnswer: { conversation.answer($0) }, onCancel: onCancel)
                    .id(question.id)
            case .waiting(let question):
                waiting(question)
            case .ended(let message, let server):
                ended(message, server: server)
            case nil:
                EmptyView()
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    @ViewBuilder
    private func waiting(_ question: SSHServerQuestion) -> some View {
        SSHServerQuestionTitle(server: question.server, asksPassword: question.kind == .password)
        CappedScrollView(limit: 320) { SSHServerText(question: question) }
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(L("Waiting for the server…")).foregroundStyle(.secondary)
            Spacer()
            Button(L("Cancel"), role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private func ended(_ message: String, server: String) -> some View {
        SSHServerQuestionTitle(server: server)
        SSHSheetLabel(text: message).onAppear { AccessibilityNotification.Announcement(message).post() }
        HStack {
            Spacer()
            Button(L("Close"), action: onCancel).keyboardShortcut(.defaultAction)
        }
    }
}

private struct SSHServerQuestionTitle: View {
    let server: String
    var asksPassword = false

    private var title: String {
        asksPassword ? L("The SSH server needs your password") : L("Verify your SSH sign-in")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SSHSheetRow(title: L("Server:"), value: server)
            SSHSheetLabel(text: title, symbol: "person.badge.key.fill", font: .headline)
        }
    }
}

/// The server's own text. Links in it are not opened by a click.
private struct SSHServerText: View {
    let question: SSHServerQuestion

    var body: some View {
        let parts = [question.banner, question.name, question.instruction].filter { !$0.isEmpty }
        if !parts.isEmpty {
            SSHSheetRow(title: L("Message from the server"), value: parts.joined(separator: "\n\n"))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One question with a field for each prompt. It is made anew for the next
/// question, so nothing typed stays in a field.
struct SSHServerQuestionForm: View {
    let question: SSHServerQuestion
    let onAnswer: ([String]) -> Void
    let onCancel: () -> Void
    @State private var answers: [String]
    @FocusState private var focused: Int?

    init(question: SSHServerQuestion, onAnswer: @escaping ([String]) -> Void, onCancel: @escaping () -> Void) {
        self.question = question
        self.onAnswer = onAnswer
        self.onCancel = onCancel
        _answers = State(initialValue: Array(repeating: "", count: question.prompts.count))
    }

    static func text(of refusal: SSHServerQuestion.Refusal) -> String {
        switch refusal {
        case .key: L("The server did not accept the private key.")
        case .password: L("The server did not accept the password. BerryDB tried it once.")
        case .answers: L("The server did not accept the last answer.")
        case .passwordNotTaken:
            L("The server does not take a password from BerryDB. It asks for it itself, at every connection.")
        }
    }

    static func title(of prompt: SSHServerQuestion.Prompt, in question: SSHServerQuestion) -> String {
        guard prompt.text.isEmpty else { return prompt.text }
        return question.kind == .password ? L("Password") : L("Answer")
    }

    /// What VoiceOver reads for the field of `prompt`.
    static func spokenTitle(of prompt: SSHServerQuestion.Prompt, in question: SSHServerQuestion) -> String {
        L("\(title(of: prompt, in: question)), asked by \(question.server)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SSHServerQuestionTitle(server: question.server, asksPassword: question.kind == .password)
            ForEach(question.refusals, id: \.self) { SSHSheetLabel(text: Self.text(of: $0)) }
            CappedScrollView(limit: 320) {
                VStack(alignment: .leading, spacing: 12) {
                    SSHServerText(question: question)
                    ForEach(question.prompts.indices, id: \.self) { index in field(index) }
                }
            }
            Text(L("Your answers go only to this server. BerryDB does not store them."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Button(L("Sign In")) { onAnswer(answers) }.keyboardShortcut(.defaultAction)
            }
            .onAppear { focused = 0 }
        }
    }

    private func field(_ index: Int) -> some View {
        let prompt = question.prompts[index]
        let title = Self.title(of: prompt, in: question)
        // The title stands above the field and would be repeated in it.
        let noPrompt = Text(verbatim: "")
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            Group {
                if prompt.echoes {
                    TextField(title, text: $answers[index], prompt: noPrompt)
                } else {
                    SecureField(title, text: $answers[index], prompt: noPrompt)
                }
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .focused($focused, equals: index)
            .accessibilityLabel(Self.spokenTitle(of: prompt, in: question))
        }
    }
}

/// Presents the sheet for as long as `conversation` has something to show.
struct SSHServerQuestions: ViewModifier {
    let conversation: SSHServerConversation
    var isHere = true
    let onCancel: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { isHere && conversation.state != nil ? conversation : nil },
            // SwiftUI may also report the end of a sheet that closed because
            // the server went on.
            set: { if $0 == nil, conversation.state != nil { onCancel() } }
        )) { conversation in
            SSHServerQuestionSheet(conversation: conversation, onCancel: onCancel)
        }
    }
}
