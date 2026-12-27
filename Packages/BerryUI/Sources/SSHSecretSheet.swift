import BerryTunnel
import SwiftUI

/// Asks for the password of an SSH server or the passphrase of a key file
/// that a connection has not saved, or that turned out to be wrong. No
/// server waits meanwhile: the sign-in starts anew with the answer.
struct SSHSecretSheet: View {
    let question: SSHSecretNeeded
    /// Also takes the question away, as `SSHHostKeySheet.onTrust` does.
    let onAnswer: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var secret = ""
    @FocusState private var isFocused: Bool

    /// The words for one kind of question. Pure, so that they can be tested.
    struct Words: Equatable {
        let title: String
        let explanation: String
        /// The label of the field, and what VoiceOver reads for it.
        let field: String
        let spokenField: String
        let keyPath: String?

        init(_ question: SSHSecretNeeded) {
            switch question.kind {
            case .password:
                title = L("SSH Password")
                explanation = Self.reason(forPassword: question)
                field = L("Password")
                spokenField = L("Password for \(question.shownServer)")
                keyPath = nil
            case .passphrase(let path):
                title = L("Passphrase of the Private Key")
                explanation = question.wasWrong
                    ? L("The passphrase does not open the private key.")
                    : L("The private key is protected by a passphrase that is not saved.")
                field = L("Key passphrase")
                spokenField = L("Passphrase of the key for \(question.shownServer)")
                keyPath = path
            }
        }

        private static func reason(forPassword question: SSHSecretNeeded) -> String {
            if question.wasWrong {
                return question.followsKey
                    ? L("The server accepted neither the private key nor the password. BerryDB tried each once.")
                    : L("The server did not accept the password. BerryDB tried it once.")
            }
            switch question.withheldPassword {
            case .savedFor(let server):
                let shown = SSHSecretNeeded.shown(server)
                return L("The SSH config file now leads to another server. The saved password is for \(shown), so BerryDB did not send it.")
            case .savedForUnknownServer:
                return L("BerryDB does not know which server the saved password is for, so it did not send it.")
            case nil:
                break
            }
            return question.followsKey
                ? L("The server did not accept the key in your .ssh folder, and this connection has no saved password for it.")
                : L("This connection has no saved password for the SSH server.")
        }
    }

    var body: some View {
        let words = Words(question)
        VStack(alignment: .leading, spacing: 12) {
            SSHSheetLabel(text: words.title, symbol: question.wasWrong ? nil : "key.fill", font: .headline)
            Text(verbatim: words.explanation)
                .fixedSize(horizontal: false, vertical: true)
            SSHSheetRow(title: L("Server:"), value: question.shownServer)
            if let path = words.keyPath { SSHSheetRow(title: L("Private key"), value: path) }
            SecureField(words.field, text: $secret)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .accessibilityLabel(words.spokenField)
            Text(L("BerryDB uses it for this sign-in and does not save it. To save it, edit the connection."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Sign In")) { onAnswer(secret) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(secret.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { isFocused = true }
    }
}

/// A name or text to compare or to copy, under what it is.
struct SSHSheetRow: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A title or a warning of a sheet about SSH.
struct SSHSheetLabel: View {
    let text: String
    /// Nil for the sign of a warning.
    var symbol: String?
    var font: Font?

    var body: some View {
        Label {
            Text(verbatim: text).font(font).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol ?? "exclamationmark.triangle.fill")
                .foregroundStyle(symbol == nil ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
        }
    }
}
