import BerryTunnel
import SwiftUI

/// What the name a connection is linked to stands for, as last read.
enum SSHConfigLookup: Equatable {
    /// No name is chosen.
    case none
    case found(SSHConfigRoute)
    case failed(String)

    var route: SSHConfigRoute? {
        if case .found(let route) = self { return route }
        return nil
    }

    init(name: String, typed: SSHConfigTyped, files: () throws -> SSHConfigFiles) {
        guard !name.isEmpty else {
            self = .none
            return
        }
        do {
            self = .found(try files().route(to: name, typed: typed))
        } catch {
            self = .failed(error.localizedDescription)
        }
    }
}

/// The part of the connection sheet's SSH tab that links the connection to a
/// host of the person's OpenSSH configuration, and shows what that name
/// stands for and what of the file BerryDB does not use.
struct SSHConfigHostSection: View {
    @Binding var name: String
    @Binding var lookup: SSHConfigLookup
    let typed: SSHConfigTyped
    var files: () throws -> SSHConfigFiles = { try SSHConfigAccess.files() }

    @State private var names: [String] = []
    @State private var problem: String?
    @State private var needsPermission = false

    var body: some View {
        Section {
            HStack {
                if needsPermission { permission } else { hostPicker }
            }
            .onAppear(perform: reload)
            .onChange(of: name) { _, _ in look() }
            .onChange(of: typed) { _, _ in look() }
            if let route = lookup.route { details(route) }
            if let problem = shownProblem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(L("Host from the SSH Config File"))
        } footer: {
            Text(L("BerryDB reads the file again for each connection and never changes it. It never starts a program named in it, such as ProxyCommand or Match exec. A value you enter below is used instead of the file's."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var shownProblem: String? {
        if let problem { return problem }
        if case .failed(let message) = lookup { return message }
        return nil
    }

    @ViewBuilder
    private var permission: some View {
        Text(L("BerryDB needs your permission to read the folder ~/.ssh."))
        Spacer()
        Button(L("Allow…")) {
            let refusal = SSHConfigAccess.choose()
            reload()
            if let refusal { problem = refusal }
        }
        .accessibilityLabel(L("Allow BerryDB to read the folder ~/.ssh"))
    }

    @ViewBuilder
    private var hostPicker: some View {
        Picker(L("Host"), selection: $name) {
            Text(L("Choose a host")).tag("")
            ForEach(offered, id: \.self) { Text(verbatim: $0).tag($0) }
        }
        Button(action: reload) { Image(systemName: "arrow.clockwise") }
            .buttonStyle(.borderless)
            .help(L("Read the file again"))
            .accessibilityLabel(L("Read the SSH config file again"))
    }

    /// With the chosen name, also when the file no longer has it: a picker
    /// shows nothing for a selection it does not offer.
    private var offered: [String] {
        name.isEmpty || names.contains(name) ? names : [name] + names
    }

    @ViewBuilder
    private func details(_ route: SSHConfigRoute) -> some View {
        LabeledContent(L("Stands for")) {
            Text(verbatim: Self.address(of: route.server)).textSelection(.enabled)
        }
        if let key = route.server.keyPath {
            LabeledContent(L("Private key")) {
                Text(verbatim: key).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
        if let key = route.server.agentKey {
            LabeledContent(L("Key of the SSH agent")) {
                Text(verbatim: key).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
        }
        if !route.server.certificatePaths.isEmpty { SSHConfigCertificate(server: route.server) }
        if !route.server.otherKeys.isEmpty {
            let others = route.server.otherKeys.joined(separator: ", ")
            Text(L("ssh would also try \(others). BerryDB signs in with one key."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !route.jumpHosts.isEmpty {
            LabeledContent(L("Jump Hosts")) {
                Text(verbatim: route.jumpHosts.map(Self.address).joined(separator: "\n"))
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
        if !route.unused.isEmpty {
            DisclosureGroup(L("Settings BerryDB does not use (\(route.unused.count))")) {
                ForEach(route.unused) { setting in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "\(setting.keyword) \(setting.value)").textSelection(.enabled)
                        Text(L("\(setting.file), line \(setting.line)"))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
            }
        }
    }

    static func address(of server: SSHConfigRoute.Server) -> String {
        let host = server.host.contains(":") ? "[\(server.host)]" : server.host
        return SSHSecretNeeded.shown("\(server.username)@\(host):\(server.port)")
    }

    private func reload() {
        problem = nil
        do {
            names = try files().names()
            needsPermission = false
            if names.isEmpty { problem = L("There is no host in ~/.ssh/config yet.") }
        } catch {
            names = []
            needsPermission = (error as? SSHConfigProblem)?.unreadable == SSHConfigAccess.folder.path
            if !needsPermission { problem = error.localizedDescription }
        }
        look()
    }

    private func look() {
        lookup = needsPermission ? .none : SSHConfigLookup(name: name, typed: typed, files: files)
    }
}
