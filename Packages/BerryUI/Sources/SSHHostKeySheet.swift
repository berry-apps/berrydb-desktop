import AppKit
import BerryCore
import SwiftUI

extension NSPasteboard {
    func copyText(_ text: String) {
        clearContents()
        setString(text, forType: .string)
    }
}

/// Asks whether to trust the key of an SSH server: one seen for the first
/// time, or one whose key changed. A sheet rather than an alert, whose text
/// cannot be selected.
struct SSHHostKeySheet: View {
    let question: SSHHostKeyQuestion
    /// The name of the connection that needs the server.
    var connection: String?
    /// Asked by Test Connection, which opens nothing.
    var isTest = false
    /// Why the answer could not be kept, so the question stays.
    var problem: String?
    /// Also takes the question away. A sheet that closed itself afterwards
    /// could close the question about the next server of the route.
    let onTrust: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var isChanged: Bool { question.trusted != nil }
    private var isDoubtful: Bool { isChanged || question.listed != nil }

    private var explanation: String {
        if isChanged {
            return L("The host key for this server differs from the one you trusted before. Continue only if you expected this — for example, the server was reinstalled. Otherwise the connection may be intercepted.")
        }
        let start = question.listed == nil
            ? L("This SSH server is not on the list of those you trust.")
            : L("Your known_hosts file lists this server with a key of another type. A server can have several keys, but this can also be another machine that intercepts the connection.")
        return start + " " + L("Compare the fingerprint with the one its administrator gives you, or with the output of ssh-keygen -lf for the key file on the server. No user name, password or key was sent to the server.")
    }

    private var agreeTitle: String {
        if isChanged { return isTest ? L("Trust New Key and Test") : L("Trust New Key & Reconnect") }
        return isTest ? L("Trust and Test") : L("Trust and Connect")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                Text(isChanged ? L("SSH host key changed") : L("Trust This SSH Server?")).font(.headline)
            } icon: {
                Image(systemName: isDoubtful ? "exclamationmark.triangle.fill" : "key.fill")
                    .foregroundStyle(isDoubtful ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Text(verbatim: explanation)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                if let connection { QuestionField(L("Connection:"), connection) }
                QuestionField(L("Server:"), question.server)
                if let keyType = question.keyType { QuestionField(L("Key type:"), keyType) }
                if let listed = question.listed { QuestionField(L("In your known_hosts file:"), listed, isCode: true) }
                if let trusted = question.trusted { QuestionField(L("Trusted:"), trusted, isCode: true) }
                QuestionField(isChanged ? L("New:") : L("Fingerprint:"), question.fingerprint, isCode: true)
            }
            if let problem {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Copy Fingerprint")) { NSPasteboard.general.copyText(question.fingerprint) }
                Spacer()
                Button(L("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                // No default key: agreeing takes a look and a click.
                Button(agreeTitle, action: onTrust)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
