import BerryTunnel
import SwiftUI

/// Chooses between a password or key file and a key of the person's
/// ssh-agent.
struct SSHSignInPicker: View {
    @Binding var usesAgent: Bool

    var body: some View {
        Picker(L("Sign in with"), selection: $usesAgent) {
            Text(L("Password or private key")).tag(false)
            Text(L("SSH agent")).tag(true)
        }
    }
}

extension View {
    /// Finds out whether the agent at `socket`, or the one of this login, can
    /// be connected to, which the App Sandbox does not allow.
    func checksSSHAgent(at socket: String? = nil, _ isReachable: Binding<Bool>) -> some View {
        task(id: socket) {
            let agent = SSHUserAgent.chosen(socket)
            isReachable.wrappedValue = await Task.detached { agent?.isReachable() ?? false }.value
        }
    }
}

extension SSHUserAgent {
    static func chosen(_ socket: String?) -> SSHUserAgent? { socket.map(SSHUserAgent.init) ?? standard() }
}

/// The keys of the person's ssh-agent, to choose the one a server is signed
/// in to with. The agent is asked for the list only while this is shown.
struct SSHAgentKeyPicker: View {
    @Binding var fingerprint: String
    var socket: String?
    @State private var list = SSHAgentKeyList.loading
    @State private var reads = 0

    var body: some View {
        HStack {
            Picker(L("Key"), selection: $fingerprint) {
                Text(L("Choose a key")).tag("")
                ForEach(list.offered(with: fingerprint)) { key in
                    Text(verbatim: key.title).tag(key.fingerprint)
                }
            }
            if case .loading = list { ProgressView().controlSize(.small) }
            Button { reads += 1 } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help(L("Ask the SSH agent for its keys again"))
                .accessibilityLabel(L("Ask the SSH agent for its keys again"))
        }
        .task(id: "\(reads) \(socket ?? "")") {
            list = .loading
            let agent = SSHUserAgent.chosen(socket)
            list = await Task.detached { SSHAgentKeyList(asking: agent) }.value
        }
        if !fingerprint.isEmpty {
            LabeledContent(L("Fingerprint:")) {
                Text(verbatim: fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        if let note = list.note(for: fingerprint) {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What the agent said when it was asked for its keys.
enum SSHAgentKeyList: Equatable, Sendable {
    case loading
    case failed(String)
    case keys([SSHUserAgent.Key])

    struct Choice: Identifiable, Equatable {
        let fingerprint: String
        let title: String
        var id: String { fingerprint }
    }

    init(asking agent: SSHUserAgent?) {
        do {
            guard let agent else { throw SSHUserAgent.Problem.noSocket }
            self = .keys(try agent.keys())
        } catch {
            self = .failed(error.localizedDescription)
        }
    }

    /// The keys BerryDB signs in with, and `chosen` also when the agent does
    /// not hold it now: a picker shows nothing for a selection it lacks.
    func offered(with chosen: String) -> [Choice] {
        var choices: [Choice] = []
        if case .keys(let keys) = self {
            choices = keys.filter(\.isUsable).map { key in
                let name = key.comment.isEmpty ? key.fingerprint : key.comment
                return Choice(fingerprint: key.fingerprint, title: "\(name) (\(key.typeName))")
            }
        }
        if !chosen.isEmpty, !choices.contains(where: { $0.fingerprint == chosen }) {
            choices.insert(Choice(fingerprint: chosen, title: chosen), at: 0)
        }
        return choices
    }

    /// What the person has to know about the list.
    func note(for chosen: String) -> String? {
        switch self {
        case .loading:
            return nil
        case .failed(let reason):
            return L("BerryDB cannot use the SSH agent: \(reason)")
        case .keys(let keys):
            if keys.isEmpty {
                return L("The SSH agent answers but lists no key. It is empty or locked. Add a key with ssh-add, or unlock the agent with ssh-add -X.")
            }
            if !chosen.isEmpty, !keys.contains(where: { $0.fingerprint == chosen }) {
                return L("The SSH agent does not hold the chosen key now.")
            }
            let others = keys.filter { !$0.isUsable }.count
            return others == 0
                ? L("The key stays in the agent. BerryDB asks it for a signature with this key only.")
                : L("Certificates and keys of hardware security keys in the agent are not listed.")
        }
    }
}
