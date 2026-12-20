import BerryCore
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
    /// Empty keeps the stored password of an edited host.
    var password = ""
    var keyPath = ""
    /// Empty keeps the stored passphrase of an edited host.
    var passphrase = ""
    /// The bookmark made when the key file was picked, with the path it was
    /// made for.
    var pickedBookmark: (path: String, bookmark: Data?)?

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
    }

    private var trimmedHost: String { host.trimmingCharacters(in: .whitespaces) }
    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespaces) }
    private var trimmedKeyPath: String { keyPath.trimmingCharacters(in: .whitespaces) }

    /// What keeps the draft from being saved, nil when nothing does.
    var problem: String? {
        if trimmedHost.isEmpty { return L("Enter the jump host's address.") }
        if trimmedHost.contains(where: \.isWhitespace) { return L("The jump host's address cannot contain spaces.") }
        if trimmedUsername.isEmpty { return L("Enter the user name for the jump host.") }
        if trimmedUsername.contains(where: \.isWhitespace) { return L("The user name cannot contain spaces.") }
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        if !trimmedPort.isEmpty, Int(trimmedPort).map({ !(1...65535).contains($0) }) ?? true {
            return L("The port must be a number from 1 to 65535.")
        }
        if password.isEmpty, trimmedKeyPath.isEmpty, !hasStoredPassword {
            return L("Enter a password or choose a private key.")
        }
        return nil
    }

    /// The jump host as the profile stores it. A bookmark survives only
    /// while the path it was made for is unchanged.
    var jumpHost: SSHJumpHostProfile {
        let path = trimmedKeyPath.isEmpty ? nil : trimmedKeyPath
        var bookmark: Data?
        if let pickedBookmark, pickedBookmark.path == path {
            bookmark = pickedBookmark.bookmark
        } else if let existing, existing.keyPath == path {
            bookmark = existing.keyBookmark
        }
        return SSHJumpHostProfile(
            id: id, host: trimmedHost, port: Int(port.trimmingCharacters(in: .whitespaces)) ?? 22,
            username: trimmedUsername, keyPath: path, keyBookmark: bookmark)
    }

    /// The secrets typed for the host; an empty field keeps what is stored.
    var typedSecret: SSHJumpHostSecret {
        SSHJumpHostSecret(
            password: password.isEmpty ? nil : password,
            keyPassphrase: trimmedKeyPath.isEmpty || passphrase.isEmpty ? nil : passphrase)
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
    private let onSave: (SSHJumpHostDraft) -> Void

    init(draft: SSHJumpHostDraft, onSave: @escaping (SSHJumpHostDraft) -> Void) {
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
                    SecureField(
                        L("Password"), text: $draft.password,
                        prompt: draft.hasStoredPassword ? Text(L("(keep saved password)")) : nil)
                    HStack {
                        TextField(L("Private key (optional)"), text: $draft.keyPath)
                            .truncationMode(.middle)
                        Button(L("Choose…")) { pickKeyFile() }
                            .accessibilityLabel(L("Choose a private key for the jump host"))
                    }
                    if !draft.keyPath.isEmpty {
                        SecureField(
                            L("Key passphrase"), text: $draft.passphrase,
                            prompt: draft.existing == nil ? nil : Text(L("(keep saved passphrase)")))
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
        .frame(width: 440, height: 360)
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
