import BerryCore
import BerryDriverKit
import BerryStore
import SwiftUI

/// The fields of the jump host editor, as typed. The secrets stay here and
/// in `typedSecret`, never in the `SSHJumpHostProfile` it makes.
struct SSHJumpHostDraft: Identifiable {
    let id: UUID
    /// The host being edited, nil for a new one.
    let existing: SSHJumpHostProfile?
    /// Whether a password is stored or already typed for the host, so an
    /// empty password field keeps one. A stored key passphrase does not
    /// count: it signs in nothing without the key.
    let hasStoredPassword: Bool
    var host = ""
    var port = ""
    var username = ""
    /// Empty keeps the stored password (`keepsStoredPassword`).
    var password = ""
    var keyPath = ""
    /// Empty keeps the stored passphrase of an edited host.
    var passphrase = ""
    /// The bookmark made when the key file was picked, with the path it was
    /// made for.
    var pickedBookmark: (path: String, bookmark: Data?)?
    var certificatePath = ""
    var pickedCertificateBookmark: (path: String, bookmark: Data?)?
    /// Why the chosen certificate cannot go with the key.
    var certificateRefusal: String?
    var usesAgent = false
    /// The fingerprint of the key in the SSH agent.
    var agentKey = ""

    init() {
        id = UUID()
        existing = nil
        hasStoredPassword = false
    }

    init(editing host: SSHJumpHostProfile, hasStoredPassword: Bool) {
        id = host.id
        existing = host
        self.hasStoredPassword = hasStoredPassword
        self.host = host.host
        port = String(host.port)
        username = host.username
        keyPath = host.keyPath ?? ""
        certificatePath = host.certificatePath ?? ""
        usesAgent = host.agentKey != nil
        agentKey = host.agentKey ?? ""
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespaces) }
    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }
    private var trimmedKeyPath: String { keyPath.trimmingCharacters(in: .whitespaces) }
    /// A certificate signs in only with its key file.
    private var savedCertificatePath: String? {
        let path = certificatePath.trimmingCharacters(in: .whitespaces)
        return usesAgent || trimmedKeyPath.isEmpty || path.isEmpty ? nil : path
    }

    /// The secrets are asked for at each connection, so none is needed here.
    var asksForSecrets = false

    /// The stored password was meant for the server and user it was saved
    /// with, and goes to no other.
    var keepsStoredPassword: Bool {
        guard hasStoredPassword, let existing else { return false }
        return jumpHost.isSameServer(as: existing)
    }

    /// What keeps the draft from being saved, nil when nothing does.
    var problem: String? {
        if trimmedHost.isEmpty { return L("Enter the jump host's address.") }
        if trimmedHost.contains(where: \.isWhitespace) { return L("The jump host's address cannot contain spaces.") }
        if !ServerAddressRule.allows(trimmedHost) { return ServerAddressRule.refusal }
        if trimmedUsername.isEmpty { return L("Enter the user name for the jump host.") }
        if trimmedUsername.contains(where: \.isWhitespace) { return L("The user name cannot contain spaces.") }
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        if !trimmedPort.isEmpty, Int(trimmedPort).map({ !(1...65535).contains($0) }) ?? true {
            return L("The port must be a number from 1 to 65535.")
        }
        if usesAgent { return agentKey.isEmpty ? L("Choose a key of the SSH agent.") : nil }
        if !asksForSecrets, password.isEmpty, trimmedKeyPath.isEmpty, !keepsStoredPassword {
            return L("Enter a password or choose a private key.")
        }
        if savedCertificatePath != nil, certificateRefusal != nil { return L("Choose another certificate.") }
        return nil
    }

    /// The bookmark for `path`, which survives only while the path it was
    /// made for is unchanged.
    private func bookmark(
        for path: String?, picked: (path: String, bookmark: Data?)?, savedPath: String?, saved: Data?
    ) -> Data? {
        guard let path else { return nil }
        if let picked, picked.path == path { return picked.bookmark }
        return savedPath == path ? saved : nil
    }

    /// The jump host as the profile stores it.
    var jumpHost: SSHJumpHostProfile {
        let path = usesAgent || trimmedKeyPath.isEmpty ? nil : trimmedKeyPath
        let keyBookmark = bookmark(
            for: path, picked: pickedBookmark, savedPath: existing?.keyPath, saved: existing?.keyBookmark)
        let certificateBookmark = bookmark(
            for: savedCertificatePath, picked: pickedCertificateBookmark, savedPath: existing?.certificatePath,
            saved: existing?.certificateBookmark)
        return SSHJumpHostProfile(
            id: id, host: trimmedHost, port: Int(port.trimmingCharacters(in: .whitespaces)) ?? 22,
            username: trimmedUsername, keyPath: path, keyBookmark: keyBookmark,
            agentKey: usesAgent ? agentKey : nil, certificatePath: savedCertificatePath,
            certificateBookmark: certificateBookmark)
    }

    var certificateFiles: SSHCertificateReview.Files {
        let host = jumpHost
        return SSHCertificateReview.Files(
            path: host.certificatePath ?? "", bookmark: host.certificateBookmark, keyPath: host.keyPath ?? "",
            keyBookmark: host.keyBookmark)
    }

    /// The secrets typed for the host; an empty field keeps what is stored.
    var typedSecret: SSHJumpHostSecret {
        if usesAgent || asksForSecrets { return SSHJumpHostSecret(password: nil, keyPassphrase: nil) }
        return SSHJumpHostSecret(
            password: password.isEmpty ? nil : password,
            keyPassphrase: trimmedKeyPath.isEmpty || passphrase.isEmpty ? nil : passphrase)
    }

    /// How the jump host list says what a host is signed in to with.
    static func signIn(of host: SSHJumpHostProfile) -> String {
        if host.agentKey != nil { return L("SSH agent") }
        guard host.keyPath != nil else { return L("Password") }
        return host.certificatePath == nil ? L("Private key") : L("Certificate")
    }

    /// "user@host:port", how the jump host list shows a host.
    static func address(of host: SSHJumpHostProfile) -> String {
        "\(host.username)@\(host.host):\(host.port)"
    }
}

/// Adds or edits one jump host of the connection sheet's SSH tab.
struct SSHJumpHostEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: SSHJumpHostDraft
    @State private var isAgentReachable = false
    private let onSave: (SSHJumpHostDraft) -> Void

    init(draft: SSHJumpHostDraft, asksForSecrets: Bool, onSave: @escaping (SSHJumpHostDraft) -> Void) {
        var draft = draft
        draft.asksForSecrets = asksForSecrets
        _draft = State(initialValue: draft)
        self.onSave = onSave
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(L("Host"), text: $draft.host)
                    TextField(L("Port"), text: $draft.port, prompt: Text(verbatim: "22"))
                    TextField(L("Username"), text: $draft.username)
                    if isAgentReachable || draft.usesAgent {
                        SSHSignInPicker(usesAgent: $draft.usesAgent)
                    }
                    if draft.usesAgent {
                        SSHAgentKeyPicker(fingerprint: $draft.agentKey)
                    } else {
                        if !draft.asksForSecrets {
                            SecureField(
                                L("Password"), text: $draft.password,
                                prompt: draft.keepsStoredPassword ? Text(L("(keep saved password)")) : nil)
                        }
                        HStack {
                            TextField(L("Private key (optional)"), text: $draft.keyPath)
                                .truncationMode(.middle)
                            Button(L("Choose…")) { pickKeyFile() }
                                .accessibilityLabel(L("Choose a private key for the jump host"))
                        }
                        if !draft.asksForSecrets, !draft.keyPath.isEmpty {
                            SecureField(
                                L("Key passphrase"), text: $draft.passphrase,
                                prompt: draft.existing == nil ? nil : Text(L("(keep saved passphrase)")))
                        }
                        if !draft.keyPath.isEmpty { certificateField }
                    }
                } header: {
                    Text(draft.existing == nil ? L("New Jump Host") : L("Edit Jump Host"))
                } footer: {
                    if let problem = draft.problem {
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .textFieldStyle(.roundedBorder)

            Divider()
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.existing == nil ? L("Add") : L("Update")) {
                    onSave(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draft.problem != nil)
            }
            .padding(12)
        }
        .frame(width: 440, height: 420)
        .checksSSHAgent($isAgentReachable)
    }

    private var certificateField: some View {
        SSHCertificateField(
            path: $draft.certificatePath, refusal: $draft.certificateRefusal, files: draft.certificateFiles,
            username: draft.jumpHost.username, chooseLabel: L("Choose a certificate for the jump host")
        ) { url in
            draft.certificatePath = url.path
            draft.pickedCertificateBookmark = (url.path, try? FileBookmark.make(for: url))
        }
    }

    @MainActor
    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            draft.keyPath = url.path
            draft.pickedBookmark = (url.path, try? FileBookmark.make(for: url))
        }
    }
}
