import AppKit
import BerryTunnel
import SwiftUI

/// The "SSH" settings tab: the servers whose keys the person trusts, and
/// whether their own `known_hosts` counts too.
public struct SSHServersSettingsView: View {
    private let store: KnownHostsStore
    private let defaults: UserDefaults
    @State private var servers: [KnownHostsStore.TrustedServer] = []
    @State private var access = SSHKnownHostsAccess.State.off
    @State private var isFolderAllowed = false
    @State private var query = ""
    @State private var problem: String?
    /// Why the list cannot be read.
    @State private var listProblem: String?
    /// The server that the person is asked about before it leaves the list.
    @State private var removing: KnownHostsStore.TrustedServer?

    public init() { self.init(store: .standard(), defaults: .standard) }

    init(store: KnownHostsStore, defaults: UserDefaults) {
        self.store = store
        self.defaults = defaults
        _servers = State(initialValue: store.trustedServers())
        _listProblem = State(initialValue: store.readProblem()?.localizedDescription)
        _access = State(initialValue: SSHKnownHostsAccess.state(in: defaults))
    }

    /// Those whose address, key type or fingerprint contains `query`.
    static func matching(_ query: String, in servers: [KnownHostsStore.TrustedServer]) -> [KnownHostsStore.TrustedServer] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return servers }
        return servers.filter { server in
            [server.id, server.keyType ?? "", server.fingerprint].contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    public var body: some View {
        let shown = Self.matching(query, in: servers)
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Trusted SSH Servers")).font(.headline)
            Text(L("BerryDB signs in to these servers only while they show the same key. After you remove one, the next connection asks again, even if it trusts new servers without asking or your known_hosts file lists the server."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField(L("Search servers"), text: $query).textFieldStyle(.roundedBorder)
                Button(L("Export…"), action: export).disabled(servers.isEmpty)
            }
            List(shown) { server in row(server) }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .overlay {
                    if let listProblem {
                        Text(verbatim: listProblem).foregroundStyle(.red).textSelection(.enabled).padding()
                    } else if shown.isEmpty {
                        Text(servers.isEmpty ? L("No server is trusted yet.") : L("No server matches."))
                            .foregroundStyle(.secondary)
                    }
                }
            knownHostsSection
            configFolderRow
            if let problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(width: SettingsPaneLayout.width, height: SettingsPaneLayout.height)
        .confirmationDialog(
            L("Remove This Server from the List?"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { server in
            Button(L("Remove"), role: .destructive) {
                problem = store.remove(host: server.host, port: server.port)?.localizedDescription
                reload()
            }
        } message: { server in
            Text(verbatim: server.id + "\n" + server.fingerprint)
        }
        .onAppear(perform: reload)
        // A server can be trusted in another window meanwhile.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in reload() }
    }

    private func row(_ server: KnownHostsStore.TrustedServer) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: server.id).lineLimit(1).truncationMode(.middle)
                Text(verbatim: server.fingerprint)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 6) {
                    if let keyType = server.keyType { Text(verbatim: keyType) }
                    if let added = server.added {
                        Text(L("Added \(added.formatted(date: .abbreviated, time: .omitted))"))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L("Remove")) { removing = server }
                .accessibilityLabel(L("Remove \(server.id)"))
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var knownHostsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Your known_hosts File")).font(.headline)
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: knownHostsText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if access != .off {
                    Button(L("Stop Using")) {
                        SSHKnownHostsAccess.stop(in: defaults)
                        reload()
                    }
                }
                Button(access == .off ? L("Use File…") : L("Choose…"), action: choose)
            }
        }
    }

    /// Shown where a sandboxed app was let into the folder, to take that back.
    @ViewBuilder
    private var configFolderRow: some View {
        if isFolderAllowed {
            HStack(alignment: .firstTextBaseline) {
                Text(L("BerryDB may read the SSH config file and the keys in \(SSHConfigAccess.folder.path)."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L("Stop Using")) {
                    SSHConfigAccess.stop(in: defaults)
                    reload()
                }
                .accessibilityLabel(L("Stop using the SSH config file"))
            }
        }
    }

    private var knownHostsText: String {
        switch access {
        case .off:
            L("Let BerryDB read ~/.ssh/known_hosts. A server listed there with the same key is trusted without a question, and a key marked as revoked is refused. BerryDB never changes the file.")
        case .on(let path, let count):
            L("BerryDB reads \(path) (\(count) keys) and never changes it.")
        case .unreadable(let path):
            L("BerryDB cannot read \(path) any more, so the keys it marks as revoked are not refused. Choose the file again.")
        }
    }

    private func reload() {
        servers = store.trustedServers()
        listProblem = store.readProblem()?.localizedDescription
        access = SSHKnownHostsAccess.state(in: defaults)
        isFolderAllowed = SSHConfigAccess.isAllowed(in: defaults)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = SSHKnownHostsAccess.usualFile?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        report { try SSHKnownHostsAccess.use(url, in: defaults) }
        reload()
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "known_hosts"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let lines = store.openSSHKnownHostsLines()
        report { try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url, options: .atomic) }
        if problem == nil, lines.count < servers.count {
            problem = L("\(servers.count - lines.count) of the servers could not be written in the format of OpenSSH. For a server without a key type in the list, connect once and export again.")
        }
    }

    private func report(_ work: () throws -> Void) {
        do {
            try work()
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
