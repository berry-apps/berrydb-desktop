import AppKit
import BerryDriverKit
import BerryTunnel
import SwiftUI

/// Asks about the server of a database: one whose certificate this Mac cannot
/// verify, one that does not offer encryption, and one that changed. Nothing
/// about the account has been sent by then.
struct ServerQuestionSheet: View {
    enum Answer: Equatable {
        /// Goes on with the server as it is, which is remembered.
        case trust(KnownServer)
        /// The file of the authority that issued the certificate, and how
        /// the server is checked with it.
        case caFile(URL, TLSMode)
        case useTunnel
    }

    let question: ServerQuestion
    /// The name of the connection that needs the server.
    var connection: String?
    /// Also takes the question away, as in `SSHHostKeySheet`.
    let onAnswer: (Answer) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var fileProblem: String?
    @State private var isChecking = false
    @State private var makesNewOnes = false

    private var certificate: ServerCertificate? {
        if case .certificate(let shown) = question.finding { return shown }
        return nil
    }

    private var title: String {
        guard certificate != nil else {
            return question.isAlarming ? L("The server no longer offers encryption") : L("Connect Without Encryption?")
        }
        if question.isAlarming { return L("The certificate of the server cannot be verified any more") }
        if question.isWithoutCheck { return L("Connect Without Checking the Server?") }
        return question.isAnotherCertificate ? L("Trust Another Certificate?") : L("Trust This Server?")
    }

    /// How to decide. A certificate that cannot be held on to is not worth a
    /// comparison.
    private var advice: String {
        let nothingSent = L("BerryDB sent neither a user name nor a password.")
        guard certificate != nil else { return nothingSent }
        if question.isWithoutCheck {
            guard case .encryptedOnly(subject: nil) = question.answer else { return nothingSent }
            return L("BerryDB cannot recognize this server by its certificate at the next connection. You can go on without a check: the connection is encrypted, but another server could answer in its place.") + " " + nothingSent
        }
        let compare = L("Compare the fingerprint with the one the administrator of the server gives you.") + " " + nothingSent
        guard question.before == nil || question.before == .withoutTLS else { return compare }
        return L("If this is your own server or one in your network, and you connect to it for the first time, you can trust it. If you expected a public service, cancel.") + " " + compare
    }

    private var symbol: String {
        if question.isAlarming { return "exclamationmark.triangle.fill" }
        return certificate == nil ? "lock.open.fill" : "lock.shield.fill"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                Text(verbatim: title).font(.headline)
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(question.isAlarming ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Text(verbatim: question.explanation + " " + advice)
                .fixedSize(horizontal: false, vertical: true)
            fields
            if question.answerForNewOnes != nil {
                Toggle(L("This server makes a new certificate at each start. Encrypt, and do not ask again."), isOn: $makesNewOnes)
                    .toggleStyle(.checkbox)
            }
            if certificate != nil {
                Text(L("A CA file is a certificate file (.pem or .crt) that your provider or company gives you to check its servers."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fileProblem {
                Label(fileProblem, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 500)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let connection { QuestionField(L("Connection:"), connection) }
            QuestionField(L("Server:"), SSHSecretNeeded.shown(question.server))
            if let certificate {
                if let summary = certificate.summary { QuestionField(L("Certificate for:"), SSHSecretNeeded.shown(summary)) }
                if question.isAnotherCertificate {
                    QuestionField(L("Trusted:"), Self.fingerprints(question.before), isCode: true)
                    QuestionField(L("New:"), certificate.trusted.fingerprint, isCode: true)
                } else {
                    QuestionField(L("Fingerprint:"), certificate.trusted.fingerprint, isCode: true)
                }
                Button(L("Copy Fingerprint")) { NSPasteboard.general.copyText(certificate.trusted.fingerprint) }
                    .controlSize(.small)
            }
        }
    }

    /// No default key, as in `SSHHostKeySheet`: agreeing takes a look and a
    /// click.
    private var buttons: some View {
        HStack {
            Spacer()
            Button(L("Cancel"), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            if certificate != nil {
                Button(L("Choose CA File…")) { chooseFile() }
            } else if !question.isThroughSSHTunnel, !question.isOnThisMac {
                Button(L("Use an SSH Tunnel")) { onAnswer(.useTunnel) }
            }
            Button(agreeTitle) { onAnswer(.trust(agreed)) }
        }
        .disabled(isChecking)
    }

    private var agreed: KnownServer {
        guard makesNewOnes, let server = question.answerForNewOnes else { return question.answer }
        return server
    }

    private var agreeTitle: String {
        guard certificate != nil else { return L("Connect Without Encryption") }
        if question.isWithoutCheck || makesNewOnes { return L("Connect Without Checking") }
        return question.isAnotherCertificate ? L("Trust New Certificate") : L("Trust This Server")
    }

    /// The newest first, and no more than fit beside a question.
    static func fingerprints(_ server: KnownServer?) -> String {
        let newest = (server?.certificates ?? []).suffix(3).reversed()
        return newest.map(\.fingerprint).joined(separator: "\n")
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let question = question
        isChecking = true
        Task {
            // macOS may ask the network about a certificate.
            let outcome = await Task.detached { Self.outcome(of: url, for: question) }.value
            isChecking = false
            switch outcome {
            case .answer(let answer): onAnswer(answer)
            case .problem(let text): fileProblem = text
            }
        }
    }

    enum FileOutcome: Equatable {
        case answer(Answer)
        /// Why the file does not make the server known.
        case problem(String)
    }

    nonisolated static func outcome(of file: URL, for question: ServerQuestion) -> FileOutcome {
        do {
            switch try question.check(withCAFile: file.path) {
            case .mode(let mode): return .answer(.caFile(file, mode))
            case .known(let server): return .answer(.trust(server))
            case .notIssued: return .problem(L("The certificate of the server does not come from the authority in this file."))
            }
        } catch {
            return .problem(error.localizedDescription)
        }
    }
}

/// A named value in a question about a server.
struct QuestionField: View {
    let title: String
    let value: String
    let isCode: Bool

    init(_ title: String, _ value: String, isCode: Bool = false) {
        (self.title, self.value, self.isCode) = (title, value, isCode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(isCode ? .callout.monospaced() : .callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The small mark in the header of a connection over a network that is not
/// encrypted, or whose server is not checked. A click leads to its settings.
struct ServerMark: View {
    let notice: ConnectionTLSText.OpenNotice
    let showSettings: () -> Void

    var body: some View {
        Button(action: showSettings) {
            Label(notice.title, systemImage: notice.symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(notice.detail)
        .accessibilityLabel(notice.title)
        .accessibilityHint(notice.detail)
    }
}
