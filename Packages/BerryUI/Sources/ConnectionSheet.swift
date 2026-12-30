import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryGraph
import BerryStore
import BerryTunnel
import SwiftUI
import UniformTypeIdentifiers

/// Create/edit a connection profile with TLS mode, SSH tunnel
/// and a test-connection action. Secrets never touch the
/// profile struct — they travel separately as `ConnectionSecrets` so the
/// caller stores them in the Keychain.
///
/// Sizing follows: the sheet grows with its content and never scrolls.
public struct ConnectionSheet: View {
    public enum TestState: Equatable {
        case idle
        case testing
        case done(ConnectionTestReport)
    }

 /// Two-step flow: pick the connection type first, then configure
    /// it — replaces the old single-screen layout's top row of type buttons,
    /// which got cramped as the driver count grew past what a fixed-width
    /// row could show clearly. Editing an existing profile skips straight to
    /// `.configure` (the type is already set; re-picking it isn't the normal
    /// edit flow) — only a brand-new connection starts at `.chooseType`.
    private enum SheetStep {
        case chooseType
        case configure
    }

 /// Elasticsearch auth mode: self-hosted
    /// clusters default to Basic, Elastic Cloud/Serverless pushes/requires
    /// API keys — both real, not a v1-only placeholder.
    private enum ElasticsearchAuthMode {
        case basic, apiKey
    }

    @Environment(\.dismiss) private var dismiss

    @State private var driverID: DriverID
    @State private var name: String
    @State private var groupName: String
    @State private var environment: EnvironmentDraft
    @State private var confirmation: WriteConfirmation?
    @State private var isReadOnly: Bool
    @State private var asksForOwner: Bool
    /// The connection is being saved, which can wait for the owner of the Mac.
    @State private var isSaving = false
    @State private var question: ProtectionQuestion?
    /// The last test was the one the Production label offers.
    @State private var testedCertificate = false
    @State private var historyEnabled: Bool
    @State private var keepsRoutineTexts: Bool
    @State private var filePath: String
    @State private var host: String
    @State private var port: String
    @State private var username: String
    @State private var password: String
    @State private var database: String
    /// No TLS mode is chosen: the server decides, and is remembered.
    @State private var isAutomatic: Bool
    /// A pasted URL asks for encryption, which "Automatic" is held to.
    @State private var asksForTLS: Bool
    /// What the server was recognised as while testing, and the connection
    /// that was tested.
    @State private var metServer: MetServer?
    @State private var tlsMode: TLSMode
    /// The stored mode is none this version knows: none is shown as chosen,
    /// and the stored one stays until the person picks another.
    @State private var hasUnknownTLSMode: Bool
    @State private var tlsCACertPath: String
    @State private var tlsClientCertPath: String
    @State private var tlsClientKeyPath: String
 /// Mongo-only replica-set seeds beyond Host/Port
 /// v1) — comma-separated "host:port" entries.
    @State private var mongoAdditionalHosts: String
    @State private var mongoReplicaSetName: String
    /// A `MongoAuthMechanism` name, or empty to negotiate one.
    @State private var mongoAuthMechanism: String
    @State private var mongoAppName: String
    @State private var mongoAuthDatabase: String
    @State private var elasticsearchAuthMode: ElasticsearchAuthMode
    @State private var elasticsearchAPIKey: String
    @State private var sshEnabled: Bool
    @State private var sshAcceptsNewHostKeys: Bool
    @State private var sshHost: String
    @State private var sshPort: String
    @State private var sshUsername: String
    @State private var sshPassword: String
    @State private var sshKeyPath: String
    @State private var sshCertificatePath: String
    /// Why the chosen certificate cannot go with the key.
    @State private var sshCertificateRefusal: String?
    @State private var sshPassphrase: String
    /// Whether the SSH values come from the person's OpenSSH configuration.
    @State private var usesSSHConfig: Bool
    @State private var sshConfigHost: String
    @State private var sshConfigLookup: SSHConfigLookup = .none
    @State private var isSSHAgentReachable = false
    @State private var usesSSHAgent: Bool
    /// The fingerprint of the key in the SSH agent.
    @State private var sshAgentKey: String
    /// The servers the tunnel passes through before the SSH host, in order.
    @State private var jumpHosts: [SSHJumpHostProfile]
    /// The servers of the route with an outdated algorithm allowed, read
    /// from the known-hosts store.
    @State private var legacyAlgorithmGrants: [SSHLegacyAlgorithmGrant] = []
    /// Secrets typed in the jump host editor, by host; stored ones are
    /// merged in only when saving or testing.
    @State private var typedJumpHostSecrets: [UUID: SSHJumpHostSecret] = [:]
    /// The jump hosts' secrets stored for `existing`, read from the
    /// Keychain once, when first needed.
    @State private var storedJumpHostSecretsCache: [UUID: SSHJumpHostSecret]?
    @State private var jumpHostDraft: SSHJumpHostDraft?
    @State private var testState: TestState = .idle
    @State private var testTask: Task<Void, Never>?
    /// The host key question the last test ended with.
    @State private var hostKeyQuestion: SSHHostKeyQuestion?
    /// The question about the database server the last test ended with.
    @State private var serverQuestion: ServerQuestion?
    /// Why the list of trusted SSH servers could not be changed.
    @State private var trustProblem: String?
    /// What was typed for the test in progress, until it ends without
    /// another question.
    @State private var typedForTest = SSHTypedSecrets()
    /// The password or passphrase the last test ended without.
    @State private var sshSecretQuestion: SSHSecretNeeded?
    /// What an SSH server asks during the test.
    @State private var sshConversation = SSHServerConversation()
    @State private var sshAsksForSecrets: Bool
    /// Bookmarks made when a file was picked, with the path each was made for.
    @State private var pickedBookmarks: [ProfileFileField: (path: String, bookmark: Data?)] = [:]
    @State private var step: SheetStep
    @State private var configTab: ConfigTab
 /// Mongo-only "paste a URI" convenience (task 3, ``)
    /// — unidirectional: parsing fills Host/Port/Username/Password/Database/TLS
    /// once, it doesn't keep syncing with them afterwards.
    @State private var mongoURIInput: String = ""
    @State private var mongoURIError: String?
    @FocusState private var isHostFocused: Bool
    @FocusState private var isSSHHostFocused: Bool
    /// The host that was taken out of a whole address.
    @State private var hostOfAddress: String?

    @State private var existing: ConnectionProfile?
    private let takesHostApart: Bool
    private let availableDrivers: [DriverID]
    private let onTest: (ConnectionConfig, SSHTypedSecrets) async -> ConnectionTestReport
    private let onSave: @MainActor (ConnectionProfile, ConnectionSecrets) async -> Bool
    @State private var review: ConnectionReview
    /// Why the last save did not start.
    @State private var saveRefusal: String?

    /// - Parameters:
    ///   - onSave: false when the connection was not saved, for which the
    ///     sheet stays open with what was entered.
    ///   - tab: the tab to begin on.
    ///   - takesHostApart: begins with the saved host in its parts, for a
    ///     host that holds a whole address.
    ///   - review: what is known of a saved connection that was changed.
    init(
        profile: ConnectionProfile? = nil,
        availableDrivers: [DriverID],
        onTest: @escaping (ConnectionConfig, SSHTypedSecrets) async -> ConnectionTestReport,
        onSave: @escaping @MainActor (ConnectionProfile, ConnectionSecrets) async -> Bool,
        tab: ConfigTab = .general,
        takesHostApart: Bool = false,
        review: ConnectionReview = ConnectionReview()
    ) {
        self.takesHostApart = takesHostApart
        _review = State(initialValue: review)
        _configTab = State(initialValue: tab)
        _existing = State(initialValue: profile)
        let preferredOrder: [DriverID] = [.mysql, .postgres]
        let sorted = availableDrivers.sorted { a, b in
            let aIndex = preferredOrder.firstIndex(of: a) ?? 999
            let bIndex = preferredOrder.firstIndex(of: b) ?? 999
            if aIndex != bIndex { return aIndex < bIndex }
            return a.rawValue < b.rawValue
        }
        self.availableDrivers = sorted
        self.onTest = onTest
        self.onSave = onSave
        _driverID = State(initialValue: profile?.driver ?? sorted.first ?? .mysql)
        _name = State(initialValue: profile?.name ?? "")
        _groupName = State(initialValue: profile?.groupName ?? "")
        _confirmation = State(initialValue: profile?.protection.chosenConfirmation)
        _isReadOnly = State(initialValue: profile?.isReadOnly ?? false)
        _asksForOwner = State(initialValue: profile?.asksForOwner ?? false)
        _environment = State(initialValue: EnvironmentDraft(profile?.environment))
        _historyEnabled = State(initialValue: profile?.historyEnabled ?? true)
        _keepsRoutineTexts = State(initialValue: profile?.keepsRoutineTexts ?? true)
        _filePath = State(initialValue: profile?.filePath ?? "")
        _host = State(initialValue: profile?.host ?? "localhost")
        _port = State(initialValue: profile?.port.map(String.init) ?? "")
        _username = State(initialValue: profile?.username ?? "")
        _password = State(initialValue: "")
        _database = State(initialValue: profile?.database ?? "")
        let isAutomatic = profile == nil || profile?.recognition != nil
        let storedTLSMode: TLSMode? = isAutomatic ? TLSMode.prefer : profile?.knownTLSMode
        _isAutomatic = State(initialValue: isAutomatic)
        _asksForTLS = State(initialValue: profile?.tlsIsAskedFor == true)
        _tlsMode = State(initialValue: storedTLSMode ?? .verifyFull)
        _hasUnknownTLSMode = State(initialValue: storedTLSMode == nil)
        _tlsCACertPath = State(initialValue: profile?.tlsCACertPath ?? "")
        _tlsClientCertPath = State(initialValue: profile?.tlsClientCertPath ?? "")
        _tlsClientKeyPath = State(initialValue: profile?.tlsClientKeyPath ?? "")
        _mongoAdditionalHosts = State(initialValue: profile?.mongoAdditionalHosts ?? "")
        _mongoReplicaSetName = State(initialValue: profile?.mongoReplicaSet ?? "")
        _mongoAuthMechanism = State(initialValue: profile?.mongoAuthMechanism ?? "")
        _mongoAppName = State(initialValue: profile?.mongoAppName ?? "")
        _mongoAuthDatabase = State(initialValue: profile?.mongoAuthDatabase ?? "")
        // Never pre-filled (like `password` above) — "empty means keep
        // stored". The MODE, unlike the secret, is a real persisted profile
        // field (`elasticsearchAPIKeyEnabled`, same pattern as `sshEnabled`),
        // so editing an existing API-key connection opens on the right tab.
        _elasticsearchAPIKey = State(initialValue: "")
        _elasticsearchAuthMode = State(initialValue: (profile?.elasticsearchAPIKeyEnabled ?? false) ? .apiKey : .basic)
        _sshEnabled = State(initialValue: profile?.sshEnabled ?? false)
        _sshAcceptsNewHostKeys = State(initialValue: profile?.sshAcceptsNewHostKeys ?? false)
        _sshHost = State(initialValue: profile?.sshHost ?? "")
        _sshPort = State(initialValue: profile?.sshPort.map(String.init) ?? "")
        _sshUsername = State(initialValue: profile?.sshUsername ?? "")
        _sshPassword = State(initialValue: "")
        _sshKeyPath = State(initialValue: profile?.sshKeyPath ?? "")
        _sshCertificatePath = State(initialValue: profile?.sshCertificatePath ?? "")
        _sshPassphrase = State(initialValue: "")
        _usesSSHConfig = State(initialValue: profile?.sshConfigHost != nil)
        _sshConfigHost = State(initialValue: profile?.sshConfigHost ?? "")
        _sshAsksForSecrets = State(initialValue: profile?.sshAsksForSecrets ?? false)
        _usesSSHAgent = State(initialValue: profile?.sshAgentKey != nil)
        _sshAgentKey = State(initialValue: profile?.sshAgentKey ?? "")
        _jumpHosts = State(initialValue: profile?.sshJumpHosts ?? [])
        _step = State(initialValue: profile == nil ? .chooseType : .configure)
    }

    private var isFileBased: Bool { driverID == .sqlite }

    enum ConfigTab: Hashable, CaseIterable {
        case general, advanced, tls, sshTunnel

        var title: String {
            switch self {
            case .general: L("General")
            case .advanced: L("Advanced")
            case .tls: L("TLS")
            case .sshTunnel: L("SSH Tunnel")
            }
        }
    }

    /// File-based drivers have no network hop to encrypt or tunnel, and
    /// libSQL takes TLS from its URL scheme, so neither shows TLS or SSH.
    private var availableConfigTabs: [ConfigTab] {
        if isFileBased || driverID == .libsql { return [.general, .advanced] }
        return ConfigTab.allCases
    }

    /// The driver is picked on the previous step, so a selection the new
    /// driver does not offer (TLS after switching to SQLite) is read as
    /// General rather than reset by an observer that is not on screen.
    private var visibleConfigTab: ConfigTab {
        availableConfigTabs.contains(configTab) ? configTab : .general
    }

    /// A segmented picker instead of `TabView`: on macOS 27 a `TabView`
    /// inside a sheet draws its tabs as a compact capsule that cuts longer
    /// labels to one letter ("G… A… TLS S…"), reproduced on 27.2.1 with a
    /// plain 540pt sheet. A segmented control sizes each segment to its
    /// label.
    private var configTabPicker: some View {
        Picker(L("Section"), selection: Binding(
            get: { visibleConfigTab },
            set: { configTab = $0 }
        )) {
            ForEach(availableConfigTabs, id: \.self) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .padding(.vertical, 8)
    }

    private var defaultPort: Int { driverID.defaultPort }


    public var body: some View {
        Group {
            switch step {
            case .chooseType:
                typeSelectionStep
            case .configure:
                configureStep
            }
        }
        .frame(width: 540, height: 660)
        .animation(.default, value: sshEnabled)
        .animation(.default, value: step)
    }

    /// Step 1 (new connections only, see `SheetStep`): a type grid instead
    /// of the old cramped top row — `.adaptive` reflows automatically as
    /// more driver types are added, no hardcoded column count to revisit.
    private var typeSelectionStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("New Connection")).font(.title2).fontWeight(.semibold)
            Text(L("Choose a connection type to continue.")).font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(availableDrivers, id: \.self) { id in
                    Button {
                        driverID = id
                        // The Database field becomes a 0-15 Picker for
                        // Redis (below) — seed a valid selection so it
                        // doesn't render on an unmatched "" tag.
                        if id == .redis && database.isEmpty { database = "0" }
                        if id == .libsql {
                            tlsMode = .require
                            if host == "localhost" { host = "" }
                        }
                        step = .configure
                    } label: {
                        VStack(spacing: 8) {
                            Image(systemName: systemImage(for: id)).accessibilityHidden(true)
                                .font(.title2)
                                .frame(height: 26)
                            Text(displayName(for: id))
                                .font(.callout)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .padding(.horizontal, 8)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            Spacer()
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
    }

    /// Step 2: today's config form, prefixed with a small header showing the
    /// chosen type — a back chevron only when creating new (`existing ==
    /// nil`); editing never shows it, since re-picking the type mid-edit
    /// isn't the normal flow (see `SheetStep`).
    private var typeHeader: some View {
        HStack(spacing: 8) {
            if existing == nil {
                Button {
                    step = .chooseType
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .focusable(false)
                .iconName(L("Change connection type"))
            }
            Image(systemName: systemImage(for: driverID)).accessibilityHidden(true)
                .foregroundStyle(.secondary)
            Text(displayName(for: driverID)).fontWeight(.medium)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var configureStep: some View {
        VStack(spacing: 0) {
            typeHeader
            Divider()
            ConnectionReviewNotice(review: $review, deletesTexts: deletesTexts)
            configTabPicker
            Group {
                switch visibleConfigTab {
                case .general:
                    Form {
                        Section {
                            TextField(L("Connection name"), text: $name, prompt: Text(placeholderName))
                            TextField(L("Group (optional)"), text: $groupName, prompt: Text(L("e.g. Production, Staging")))
                        }

                        if isFileBased {
                            Section(L("File")) {
                                HStack {
                                    TextField(L("File path"), text: $filePath)
                                        .truncationMode(.middle)
                                    Button(L("Choose…")) { pickFile(into: $filePath, updateName: true, field: .file) }
                                }
                            }
                        } else {
                            Section(L("Server")) {
                                if driverID == .libsql {
                                    TextField(
                                        L("Database URL or Host"),
                                        text: $host,
                                        prompt: Text(verbatim: "libsql://your-db.turso.io")
                                    )
                                    .onChange(of: host) { _, newValue in
                                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                                        let lower = trimmed.lowercased()
                                        if lower.hasPrefix("http://") {
                                            tlsMode = .disable
                                        } else if lower.hasPrefix("libsql://") || lower.hasPrefix("https://") {
                                            if tlsMode == .disable {
                                                tlsMode = .require
                                            }
                                        }
                                        if let parsed = ConnectionConfig.parseLibSQLEndpoint(host: trimmed, tlsMode: tlsMode),
                                           let tokenFromURL = parsed.authToken, !tokenFromURL.isEmpty {
                                            password = tokenFromURL
                                            host = parsed.sanitizedHost
                                        }
                                    }
                                    TextField(L("Port"), text: $port, prompt: Text(verbatim: "\(defaultPort)"))
                                    SecureField(
                                        L("Auth Token"),
                                        text: $password,
                                        prompt: keepsSecrets
                                            ? Text(L("(keep saved token)"))
                                            : Text(L("Optional for local sqld"))
                                    )
                                } else {
                                    // Paste a mongodb:// URI to fill the fields below in
                                    // one shot — unidirectional, not a live sync.
                                    if driverID == .mongodb {
                                        HStack {
                                            TextField(
                                                L("Connection URI"), text: $mongoURIInput,
                                                prompt: Text(verbatim: "mongodb://user:pass@host:port/database")
                                            )
                                            Button(L("Parse")) { parseMongoURI() }
                                                .disabled(mongoURIInput.trimmingCharacters(in: .whitespaces).isEmpty)
                                        }
                                        if let mongoURIError {
                                            Label(mongoURIError, systemImage: "exclamationmark.triangle")
                                                .font(.caption)
                                                .foregroundStyle(.red)
                                        }
                                    }
                                    TextField(L("Host"), text: $host)
                                        .focused($isHostFocused)
                                        .onChange(of: host) { old, new in
                                            if PastedServerURL.isPasted(new, over: old) { takeApartHostURL() }
                                        }
                                        .onChange(of: isHostFocused) { _, isFocused in
                                            if !isFocused, isHostChanged { takeApartHostURL() }
                                        }
                                        .onSubmit { if isHostChanged { takeApartHostURL() } }
                                        .onAppear { if takesHostApart { takeApartHostURL() } }
                                    if isHostRefused {
                                        hostRefusal
                                        if canTakeApartHost { Button(L("Take the Address Apart"), action: takeApartHostURL) }
                                    } else if existing != nil, hostOfAddress == host {
                                        Label(
                                            L("The address is taken apart into the fields of this form, and its password into the password field. Nothing changes until you press Update."),
                                            systemImage: "info.circle"
                                        )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    }
                                    TextField(L("Port"), text: $port, prompt: Text(verbatim: "\(defaultPort)"))
                                    tlsNotice
                                    // Elasticsearch genuinely needs a mode switch, not a
                                    // password-reuse hack: self-hosted defaults to Basic,
                                    // Elastic Cloud/Serverless pushes/requires API keys
                                    if driverID == .elasticsearch {
                                        Picker(L("Authentication"), selection: $elasticsearchAuthMode) {
                                            Text(L("Username & Password")).tag(ElasticsearchAuthMode.basic)
                                            Text(L("API Key")).tag(ElasticsearchAuthMode.apiKey)
                                        }
                                        .pickerStyle(.segmented)
                                    }
                                    if driverID == .elasticsearch && elasticsearchAuthMode == .apiKey {
                                        SecureField(
                                            L("API Key"), text: $elasticsearchAPIKey,
                                            prompt: keepsSecrets ? Text(L("(keep saved API key)")) : nil
                                        )
                                        Label(
                                            L("An already-encoded key, e.g. the \"encoded\" field from Elastic's Create API key response — sent as \"Authorization: ApiKey <value>\"."),
                                            systemImage: "info.circle"
                                        )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    } else {
                                        // DynamoDB has no username/password/database — reuses these
                                        // same three fields (relabeled) for AWS SigV4 credentials
                                        // instead of adding a parallel set of Keychain/profile
                                        // columns just for one driver
                                        // ConnectionProfile.makeConfig does the field mapping).
                                        TextField(driverID == .dynamodb ? L("Access Key ID") : L("Username"), text: $username)
                                        // Qdrant auth is a single API-key header, not a
                                        // user/password pair — reuses the Password field
                                        // (relabeled) rather than adding a parallel secret
                                        // shape for one driver
                                        // `QdrantHTTPClient` reads `config.password` as the key).
                                        SecureField(
                                            driverID == .dynamodb ? L("Secret Access Key")
                                                : (driverID == .qdrant ? L("API Key") : L("Password")),
                                            text: $password,
                                            prompt: keepsSecrets ? Text(L("(keep saved password)")) : nil
                                        )
                                    }
                                    // Redis has no free-text database name — a numbered
                                    // index 0-15. Still just the
                                    // `database` String field underneath (`RedisConnection`
                                    // already parses it as `Int`) — only the control
                                    // differs, matching the relabel-not-duplicate pattern
                                    // this file already uses for DynamoDB/Qdrant.
                                    if driverID == .redis {
                                        Picker(L("Database"), selection: $database) {
                                            ForEach(0..<16, id: \.self) { index in
                                                Text(verbatim: "\(index)").tag(String(index))
                                            }
                                        }
                                    } else {
                                        TextField(driverID == .dynamodb ? L("Region (optional, default us-east-1)") : L("Database"), text: $database)
                                    }
                                }
                                if driverID == .dynamodb {
                                    Label(
                                        L("For dynamodb-local or a self-hosted endpoint, set Host/Port (any non-empty access key/secret works). For real AWS, leave Host empty and set Region."),
                                        systemImage: "info.circle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                if driverID == .redis {
                                    Label(
                                        L("Username/Password are optional ACL credentials (Redis 6+). Leave both empty for a server with no auth."),
                                        systemImage: "info.circle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                                // Replica set v1: Host/Port
                                // above stay the primary seed; these add seed members
                                // 2+. All reads/writes still go to the primary the
                                // driver finds at connect time — no secondary routing.
                                if driverID == .mongodb {
                                    TextField(L("Authentication database (optional)"), text: $mongoAuthDatabase)
                                    Label(
                                        L("The database that holds the user, often “admin”. Leave empty to use the database above."),
                                        systemImage: "info.circle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    Picker(L("Authentication mechanism"), selection: $mongoAuthMechanism) {
                                        Text(L("Automatic")).tag("")
                                        ForEach(Self.mongoAuthMechanismNames(including: mongoAuthMechanism), id: \.self) { name in
                                            Text(verbatim: name).tag(name)
                                        }
                                    }
                                    TextField(
                                        L("Additional hosts (comma-separated host:port, optional)"),
                                        text: $mongoAdditionalHosts,
                                        prompt: Text(verbatim: "host2:27017, host3:27017")
                                    )
                                    if areAdditionalHostsRefused { hostRefusal }
                                    TextField(L("Replica Set name (optional)"), text: $mongoReplicaSetName)
                                    TextField(L("Application name (optional)"), text: $mongoAppName)
                                }
                            }
                        }

                        Section {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 10) {
                                    Button(L("Test Connection")) {
                                        guard testState != .testing else { return }
                                        testedCertificate = false
                                        typedForTest = SSHTypedSecrets()
                                        startTest()
                                    }
                                    .disabled(testState == .testing || isHostRefused || areAdditionalHostsRefused || tlsRefusal != nil)
                                    .sheet(item: $hostKeyQuestion, onDismiss: { trustProblem = nil }) { question in
                                        SSHHostKeySheet(question: question, isTest: true, problem: trustProblem) {
                                            trustProblem = SSHTrust.trust(question)?.localizedDescription
                                            guard trustProblem == nil else { return }
                                            hostKeyQuestion = nil
                                            startTest()
                                        }
                                    }
                                    .sheet(item: $serverQuestion, onDismiss: {
                                        if testState != .testing { typedForTest = SSHTypedSecrets() }
                                    }) { question in
                                        ServerQuestionSheet(question: question) { answer(question, with: $0) }
                                    }
                                    if testState == .testing {
                                        ProgressView().controlSize(.small)
                                        Button(L("Stop")) { stopTest() }
                                            .accessibilityLabel(L("Stop testing the connection"))
                                    }
                                    Spacer()
                                        .sheet(item: $sshSecretQuestion, onDismiss: {
                                            if testState != .testing { typedForTest = SSHTypedSecrets() }
                                        }) { question in
                                            SSHSecretSheet(question: question) { secret in
                                                typedForTest.set(secret, for: question)
                                                sshSecretQuestion = nil
                                                startTest()
                                            }
                                        }
                                }
                                if case .done(let report) = testState {
                                    testBreakdown(report)
                                }
                            }
                            .modifier(SSHServerQuestions(conversation: sshConversation) { stopTest() })
                        }
                    }
                    .formStyle(.grouped)
                case .advanced:
                    Form {
                        ConnectionProtectionSection(
                            environment: $environment, confirmation: $confirmation, isReadOnly: $isReadOnly,
                            asksForOwner: $asksForOwner, driver: driverID
                        ) { certificateCheck }
                        Section(L("Behavior")) {
                            Toggle(L("Log queries to history"), isOn: $historyEnabled)
                            if SchemaSnapshot.Engine(driver: driverID) != nil {
                                Toggle(L("Keep the text of functions, procedures and triggers on this Mac"), isOn: $keepsRoutineTexts)
                                // Of texts that are about to go nothing remains.
                                if !deletesTexts { AnnotationCaption(RoutineWords.maskedText()) }
                            }
                            // Otherwise the notice above the tabs says it.
                            if deletesTexts, !review.strictestDeletesTexts { AnnotationCaption(ConnectionReview.savingDeletesTexts) }
                        }
                    }
                    .formStyle(.grouped)
                case .tls:
 // Split out of General (sheets never scroll) — the
                    // TLS block alone can run to 7 rows once Verify
                    // Certificate is picked (mode + warning + CA row + CA
                    // info + client cert row + client key row), which was
                    // pushing General past the fixed 600pt sheet height.
                    // Mirrors the existing SSH Tunnel tab's own split.
                    Form {
                        Section {
                            Picker(L("TLS"), selection: automaticTLS) {
                                Text(L("Automatic")).tag(true)
                                Text(L("Advanced")).tag(false)
                            }
                            tlsModeChoice
                            if usesRecognition {
                                EmptyView()
                            } else if let tlsRefusal {
                                ConnectionTLSNotice(text: tlsRefusal, isRefusal: true)
                            } else if let caption = ConnectionTLSText.caption(of: tlsMode, driver: driverID) {
                                Label(caption, systemImage: tlsMode.checksServer(on: driverID) ? "info.circle" : "exclamationmark.shield")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            // An empty path stands for the system trust
                            // store; a PEM file covers self-signed
                            // certificates and private authorities.
                            if tlsMode.verifiesCertificate, !hasUnknownTLSMode {
                                HStack {
                                    TextField(needsCACert ? L("CA certificate") : L("CA certificate (optional)"), text: $tlsCACertPath)
                                        .truncationMode(.middle)
                                    Button(L("Choose…")) { pickCACert() }
                                }
                                if !needsCACert {
                                    Label(
                                        L("Leave empty to use the system trust store, or pick a PEM file for a self-signed or private-CA server."),
                                        systemImage: "info.circle"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
 // mutual TLS: optional client certificate + key
                            // (PEM paths; both required to take effect).
                            if tlsMode != .disable {
                                HStack {
                                    TextField(L("Client certificate (optional)"), text: $tlsClientCertPath)
                                        .truncationMode(.middle)
                                    Button(L("Choose…")) { pickPEM(into: $tlsClientCertPath, field: .clientCert) }
                                }
                                if !tlsClientCertPath.isEmpty {
                                    HStack {
                                        TextField(L("Client key"), text: $tlsClientKeyPath)
                                            .truncationMode(.middle)
                                        Button(L("Choose…")) { pickPEM(into: $tlsClientKeyPath, field: .clientKey) }
                                    }
                                }
                            }
                        }
                    }
                    .formStyle(.grouped)
                case .sshTunnel:
                    Form {
                        Section(L("SSH Configuration")) {
                            Toggle(L("Connect through SSH tunnel"), isOn: $sshEnabled)
                            if existing?.sshEnabled == true, !sshEnabled {
                                Text(L("Saving with the tunnel off removes the SSH server, the jump hosts and their saved passwords from this connection."))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Picker(L("SSH settings"), selection: $usesSSHConfig) {
                                Text(L("Enter by hand")).tag(false)
                                Text(L("From SSH config file")).tag(true)
                            }
                        }
                        if usesSSHConfig {
                            SSHConfigHostSection(name: $sshConfigHost, lookup: $sshConfigLookup, typed: typedSSHValues)
                        }
                        Section(usesSSHConfig ? L("Values Used Instead of the File's") : L("SSH Server")) {
                            TextField(L("SSH host"), text: $sshHost, prompt: fromFile(\.host))
                                .focused($isSSHHostFocused)
                                .onChange(of: sshHost) { old, newValue in
                                    if !newValue.isEmpty && !sshEnabled {
                                        sshEnabled = true
                                    }
                                    if PastedServerURL.isPasted(newValue, over: old) { takeApartSSHHost() }
                                }
                                .onChange(of: isSSHHostFocused) { _, isFocused in
                                    if !isFocused { takeApartSSHHost() }
                                }
                            if isSSHHostRefused { hostRefusal }
                            TextField(
                                L("SSH port"), text: $sshPort,
                                prompt: Text(verbatim: "\(linkedRoute?.server.port ?? 22)"))
                            TextField(L("SSH username"), text: $sshUsername, prompt: fromFile(\.username))
                            if isSSHAgentReachable || usesSSHAgent {
                                SSHSignInPicker(usesAgent: $usesSSHAgent)
                            }
                            if usesSSHAgent {
                                SSHAgentKeyPicker(fingerprint: $sshAgentKey, socket: linkedRoute?.server.agentSocket)
                            } else {
                                if !sshAsksForSecrets {
                                    SecureField(L("SSH password"), text: $sshPassword, prompt: savedSSHPasswordPrompt)
                                }
                                HStack {
                                    TextField(L("Private key (optional)"), text: $sshKeyPath)
                                        .truncationMode(.middle)
                                    Button(L("Choose…")) { pickKeyFile() }
                                }
                                if !sshAsksForSecrets, !sshKeyPath.isEmpty || linkedRoute?.server.keyPath != nil {
                                    SecureField(L("Key passphrase"), text: $sshPassphrase)
                                }
                                sshCertificateField
                            }
                        }
                        jumpHostSection
                        Section {
                            Picker(L("Passwords and passphrases"), selection: $sshAsksForSecrets) {
                                Text(L("Save in the Keychain")).tag(false)
                                Text(L("Ask at every connection")).tag(true)
                            }
                        } footer: {
                            Text(L("Applies to the SSH host and every jump host. With “Ask at every connection”, those saved before are removed from the Keychain. A connection that drops then waits until you sign in again. Other windows and coding agents use a connection that is open without a question."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Section {
                            Toggle(L("Trust new servers without asking"), isOn: $sshAcceptsNewHostKeys)
                        } footer: {
                            Text(L("Off, BerryDB shows the key of each new server and asks. A key that changed is always asked about."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        legacyAlgorithmSection
                    }
                    .formStyle(.grouped)
                    .sheet(item: $jumpHostDraft) { draft in
                        SSHJumpHostEditor(draft: draft, asksForSecrets: sshAsksForSecrets) { saveJumpHost($0) }
                    }
                }
            }
            .focusEffectDisabled()
 // bordered fields so it's obvious where to type
            .textFieldStyle(.roundedBorder)

            Divider()
            if let saveRefusal {
                Label(saveRefusal, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(existing == nil ? L("Save Connection") : L("Update")) {
                    let profile = builtProfile()
                    question = ProtectionQuestion(saved: existing, changed: profile)
                    if question == nil { save(profile) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || isSaving)
            }
            .padding(12)
        }
        .alert(
            question?.title ?? "",
            isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            presenting: question
        ) { question in
            switch question {
            case .loosens:
                Button(L("Make Less Strict"), role: .destructive) { save(builtProfile()) }
            case .offersProduction:
                Button(L("Label as Production")) {
                    var profile = builtProfile()
                    profile.environment = .production
                    save(profile)
                }
                Button(L("Save Without Label")) { save(builtProfile()) }
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: { question in
            Text(question.message)
        }
 // Fixed size on the outer `body` (sheets never scroll) — even
        // after splitting TLS into its own tab, General's tallest driver
        // variants (Redis: Database picker + ACL info label; Mongo: URI
        // paste row + Additional hosts + Replica Set) still overflowed 600
        // by roughly a row, confirmed visually rather than assumed.
    }

    /// The jump hosts, each on one row with its controls, and the button
    /// that adds one. Reordering is by buttons rather than dragging, so it
    /// works the same from the keyboard and VoiceOver.
    @ViewBuilder
    private var jumpHostSection: some View {
        Section {
            ForEach(Array(jumpHosts.enumerated()), id: \.element.id) { index, host in
                jumpHostRow(host, index: index)
            }
            Button(L("Add Jump Host…")) { jumpHostDraft = SSHJumpHostDraft() }
                .accessibilityLabel(L("Add a jump host"))
        } header: {
            Text(L("Jump Hosts"))
        } footer: {
            Text(L("The tunnel connects to each jump host in order, then to the SSH host."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The servers of this route for which outdated algorithms were
    /// allowed, each with a button that withdraws the consent. Shown only
    /// when there is one.
    @ViewBuilder
    private var legacyAlgorithmSection: some View {
        Group {
            if !legacyAlgorithmGrants.isEmpty {
                Section {
                    ForEach(legacyAlgorithmGrants) { grant in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: grant.id)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: grant.algorithms.joined(separator: ", "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L("Revoke")) {
                                let failure = SSHTrust.revokeLegacyAlgorithms(host: grant.host, port: grant.port)
                                trustProblem = failure?.localizedDescription
                                loadLegacyAlgorithmGrants()
                            }
                            .accessibilityLabel(L("Revoke the outdated algorithms allowed for \(grant.id)"))
                        }
                    }
                } header: {
                    Text(L("Outdated Algorithms"))
                } footer: {
                    if let trustProblem {
                        Text(verbatim: trustProblem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    } else {
                        Text(L("These servers only offer outdated algorithms. Revoking stops their use; the next connection asks again."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { loadLegacyAlgorithmGrants() }
        .onChange(of: sshHost) { _, _ in loadLegacyAlgorithmGrants() }
        .onChange(of: sshPort) { _, _ in loadLegacyAlgorithmGrants() }
        .onChange(of: jumpHosts) { _, _ in loadLegacyAlgorithmGrants() }
        .onChange(of: sshConfigLookup) { _, _ in loadLegacyAlgorithmGrants() }
        .onChange(of: usesSSHConfig) { _, _ in loadLegacyAlgorithmGrants() }
        .checksSSHAgent(at: linkedRoute?.server.agentSocket, $isSSHAgentReachable)
        .onDisappear {
            testTask?.cancel()
            sshConversation.cancel()
        }
    }

    /// What the SSH config file says of the chosen host, nil for a connection
    /// entered by hand.
    private var linkedRoute: SSHConfigRoute? { usesSSHConfig ? sshConfigLookup.route : nil }

    /// The SSH server the sheet shows for the chosen host, as
    /// `ConnectionProfile.sshPasswordServer` names it.
    private var linkedServer: String? {
        guard let server = linkedRoute?.server else { return nil }
        return SSHSecretNeeded.address(username: server.username, host: server.host, port: server.port)
    }

    private func fromFile(_ value: KeyPath<SSHConfigRoute.Server, String>) -> Text? {
        linkedRoute.map { Text(verbatim: $0.server[keyPath: value]) }
    }

    /// The certificate and the key it goes with, which the SSH config file
    /// can name.
    private var sshCertificateFiles: SSHCertificateReview.Files {
        let fileKey = linkedRoute?.server.keyPath ?? ""
        let keyPath = sshKeyPath.isEmpty ? fileKey : sshKeyPath
        return SSHCertificateReview.Files(
            path: sshCertificatePath, bookmark: bookmark(for: .sshCertificate, path: sshCertificatePath),
            keyPath: keyPath, keyBookmark: bookmark(for: .sshKey, path: keyPath))
    }

    /// Whether the certificate is saved. Without a key it signs in nothing.
    private var keepsSSHCertificate: Bool {
        !usesSSHAgent && !sshCertificatePath.isEmpty && (usesSSHConfig || !sshKeyPath.isEmpty)
    }

    @ViewBuilder
    private var sshCertificateField: some View {
        let files = sshCertificateFiles
        if !files.keyPath.isEmpty || !files.path.isEmpty {
            let typed = Self.savedSSHUsername(sshUsername)
            let fromFile = linkedRoute?.server.username ?? ""
            SSHCertificateField(
                path: $sshCertificatePath, refusal: $sshCertificateRefusal, files: files,
                username: typed.isEmpty ? fromFile : typed, chooseLabel: L("Choose a certificate for the SSH host")
            ) { url in
                sshCertificatePath = url.path
                rememberBookmark(for: url, field: .sshCertificate)
            }
        }
    }

    private var typedSSHValues: SSHConfigTyped {
        SSHConfigTyped(
            host: sshHost.trimmingCharacters(in: .whitespacesAndNewlines), port: Int(sshPort) ?? 0,
            username: Self.savedSSHUsername(sshUsername), hasJumpHosts: !jumpHosts.isEmpty)
    }

    /// Reads the store when the route changes, not on every redraw.
    private func loadLegacyAlgorithmGrants() {
        var (host, port, jumps) = (sshHost, sshPort, jumpHosts)
        if let linkedRoute {
            host = linkedRoute.server.host
            port = String(linkedRoute.server.port)
            if jumps.isEmpty {
                jumps = linkedRoute.jumpHosts.map {
                    SSHJumpHostProfile(host: $0.host, port: $0.port, username: $0.username)
                }
            }
        }
        legacyAlgorithmGrants = SSHLegacyAlgorithmGrant.grants(
            sshHost: host, sshPort: port, jumpHosts: jumps, lookup: SSHTrust.legacyAlgorithms)
    }

    private func jumpHostRow(_ host: SSHJumpHostProfile, index: Int) -> some View {
        let number = index + 1
        let signIn = SSHJumpHostDraft.signIn(of: host)
        return HStack(spacing: 8) {
            Text(verbatim: "\(number).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: SSHJumpHostDraft.address(of: host))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(signIn)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("Jump host \(number): \(SSHJumpHostDraft.address(of: host)), \(signIn)"))
            Spacer()
            Button { moveJumpHost(at: index, by: -1) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0)
                .help(L("Move up"))
                .accessibilityLabel(L("Move jump host \(number) up"))
            Button { moveJumpHost(at: index, by: 1) } label: { Image(systemName: "chevron.down") }
                .disabled(index == jumpHosts.count - 1)
                .help(L("Move down"))
                .accessibilityLabel(L("Move jump host \(number) down"))
            Button { editJumpHost(host) } label: { Image(systemName: "pencil") }
                .help(L("Edit"))
                .accessibilityLabel(L("Edit jump host \(number)"))
            Button { removeJumpHost(at: index) } label: { Image(systemName: "minus.circle") }
                .help(L("Remove"))
                .accessibilityLabel(L("Remove jump host \(number)"))
        }
        .buttonStyle(.borderless)
    }

    private func editJumpHost(_ host: SSHJumpHostProfile) {
        // Not one that saving drops, because the host was changed before.
        let hasPassword = mergedJumpHostSecrets(for: builtProfile()).merged[host.id]?.password != nil
        jumpHostDraft = SSHJumpHostDraft(editing: host, hasStoredPassword: hasPassword)
    }

    /// Whether the password saved for the SSH host is meant for the one that
    /// the sheet names now.
    private var keepsSSHPassword: Bool {
        guard keepsSecrets, let existing else { return false }
        return builtProfile().keepsSSHPassword(of: existing)
    }

    /// Whether an empty field stands for what is stored.
    private var keepsSecrets: Bool { existing != nil && review.usesSavedSecrets }

    /// What an empty password field stands for. A password that was saved for
    /// another server than the SSH config file names now is not sent.
    private var savedSSHPasswordPrompt: Text? {
        guard keepsSSHPassword else { return nil }
        if let linkedServer, linkedServer != existing?.sshPasswordServer {
            return Text(L("(none saved for this server)"))
        }
        return Text(L("(keep saved password)"))
    }

    private func storedJumpHostSecrets() -> [UUID: SSHJumpHostSecret] {
        if let storedJumpHostSecretsCache { return storedJumpHostSecretsCache }
        var stored: [UUID: SSHJumpHostSecret] = [:]
        // What a connection that asks each time still has is left over.
        if let existing, !existing.sshAsksForSecrets {
            stored = SSHJumpHostSecret.decode(review.savedSecret(.sshJumpHosts, of: existing.id))
        }
        storedJumpHostSecretsCache = stored
        return stored
    }

    private func saveJumpHost(_ draft: SSHJumpHostDraft) {
        let host = draft.jumpHost
        if let index = jumpHosts.firstIndex(where: { $0.id == host.id }) {
            if !host.isSameServer(as: jumpHosts[index]) { typedJumpHostSecrets[host.id]?.password = nil }
            jumpHosts[index] = host
        } else {
            jumpHosts.append(host)
        }
        let typed = draft.typedSecret
        if typed.password != nil || typed.keyPassphrase != nil {
            var merged = typedJumpHostSecrets[host.id] ?? SSHJumpHostSecret()
            if let password = typed.password { merged.password = password }
            if let passphrase = typed.keyPassphrase { merged.keyPassphrase = passphrase }
            typedJumpHostSecrets[host.id] = merged
        }
        if let picked = draft.pickedBookmark {
            pickedBookmarks[.jumpHostKey(host.id)] = picked
        }
        if let picked = draft.pickedCertificateBookmark {
            pickedBookmarks[.jumpHostCertificate(host.id)] = picked
        }
        if !sshEnabled { sshEnabled = true }
    }

    private func moveJumpHost(at index: Int, by offset: Int) {
        let destination = index + offset
        guard jumpHosts.indices.contains(index), jumpHosts.indices.contains(destination) else { return }
        jumpHosts.swapAt(index, destination)
    }

    private func removeJumpHost(at index: Int) {
        guard jumpHosts.indices.contains(index) else { return }
        let removed = jumpHosts.remove(at: index)
        typedJumpHostSecrets[removed.id] = nil
        pickedBookmarks[.jumpHostKey(removed.id)] = nil
        pickedBookmarks[.jumpHostCertificate(removed.id)] = nil
    }

    /// The jump hosts' secrets with those typed in this sheet merged into
    /// the stored ones, for the hosts still in the list.
    private func mergedJumpHostSecrets(for profile: ConnectionProfile)
        -> (merged: [UUID: SSHJumpHostSecret], stored: [UUID: SSHJumpHostSecret])
    {
        let stored = storedJumpHostSecrets()
        let kept = SSHJumpHostSecret.ofUnchangedServers(
            stored, before: existing?.sshJumpHosts ?? [], now: profile.sshJumpHosts)
        let merged = SSHJumpHostSecret.merged(
            stored: kept, typed: typedJumpHostSecrets, keeping: Set(profile.sshJumpHosts.map(\.id)))
        return (merged, stored)
    }

    /// The picker's choice; nil is shown, and never picked, for a stored
    /// mode that is not known.
    private var chosenTLSMode: Binding<TLSMode?> {
        Binding(
            get: { hasUnknownTLSMode ? nil : tlsMode },
            set: { if let mode = $0 { choose(mode) } }
        )
    }

    private func choose(_ mode: TLSMode) {
        tlsMode = mode
        hasUnknownTLSMode = false
        isAutomatic = false
        asksForTLS = false
    }

    /// Takes the mode that a URL names.
    private func take(_ asked: TLSMode) {
        guard usesRecognition, !PastedServerURL.leavesAutomatic(asked) else {
            choose(PastedServerURL.tlsMode(asked, over: tlsMode))
            return
        }
        asksForTLS = asked == .require
    }

    private struct MetServer {
        let profile: ConnectionProfile
        let server: KnownServer
    }

    private var usesRecognition: Bool { isAutomatic && driverID.recognisesServers }

    /// The strictest mode is where choosing by hand starts, as far as the
    /// driver takes it without a file.
    private var automaticTLS: Binding<Bool> {
        Binding(
            get: { isAutomatic },
            set: { isOn in
                guard isOn != isAutomatic else { return }
                let isStrictUsable = ConnectionConfig.tlsRefusal(driver: driverID, mode: .verifyFull, caCertPath: nil) == nil
                choose(isOn ? .prefer : isStrictUsable ? .verifyFull : .require)
                isAutomatic = isOn
            }
        )
    }

    /// What "Automatic" means for this server, or the modes to choose from.
    @ViewBuilder
    private var tlsModeChoice: some View {
        if usesRecognition {
            let recognition = builtProfile().recognition
            Label(ConnectionTLSText.caption(ofAutomatic: recognition, driver: driverID), systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            if recognition?.known?.certificates.isEmpty == false {
                QuestionField(L("Fingerprint:"), ServerQuestionSheet.fingerprints(recognition?.known), isCode: true)
            }
        } else {
            Picker(L("TLS mode"), selection: chosenTLSMode) {
                if hasUnknownTLSMode { Text(L("Not chosen")).tag(TLSMode?.none) }
                ForEach(TLSMode.allCases, id: \.self) { mode in
                    Text(ConnectionTLSText.name(of: mode, driver: driverID)).tag(TLSMode?.some(mode))
                }
            }
        }
    }

    private func answer(_ question: ServerQuestion, with answer: ServerQuestionSheet.Answer) {
        serverQuestion = nil
        switch answer {
        case .trust(let server):
            metServer = MetServer(profile: builtProfile(), server: server)
            startTest()
        case .caFile(let file, let mode):
            choose(mode)
            tlsCACertPath = file.path
            rememberBookmark(for: file, field: .caCert)
            startTest()
        case .useTunnel:
            sshEnabled = true
            configTab = .sshTunnel
        }
    }

    /// Why this TLS choice makes no connection. It is the driver's own rule,
    /// so what can be saved here can be connected with.
    private var tlsRefusal: String? {
        let mode: TLSMode? = hasUnknownTLSMode ? nil : tlsMode
        return ConnectionConfig.tlsRefusal(driver: driverID, mode: mode, caCertPath: tlsCACertPath)
    }

    private var needsCACert: Bool {
        ConnectionConfig.tlsRefusal(driver: driverID, mode: tlsMode, caCertPath: nil) != nil
    }

    /// Below the host, where the server is chosen: what is wrong with the
    /// TLS choice, or what can happen to the password on the way.
    @ViewBuilder
    private var tlsNotice: some View {
        if usesRecognition {
            EmptyView()
        } else if let tlsRefusal {
            ConnectionTLSNotice(text: tlsRefusal, isRefusal: true) { configTab = .tls }
        } else if let risk = ConnectionTLSText.passwordRisk(
            driver: driverID, mode: tlsMode, host: Self.splitHostPort(host).host, usesTunnel: sshEnabled
        ) {
            ConnectionTLSNotice(text: risk, isRefusal: false) { configTab = .tls }
        }
    }

    var isValid: Bool {
        guard environment.isComplete, tlsRefusal == nil else { return false }
        if isFileBased { return !filePath.isEmpty }
        if driverID == .libsql {
            let explicitPort = Int(port.trimmingCharacters(in: .whitespaces))
            if ConnectionConfig.parseLibSQLEndpoint(host: host, port: explicitPort, tlsMode: tlsMode) == nil {
                return false
            }
        } else if host.isEmpty || (isHostRefused && isHostChanged) {
            return false
        } else if areAdditionalHostsRefused && mongoAdditionalHosts != existing?.mongoAdditionalHosts {
            return false
        }
        if driverID != .libsql && sshEnabled {
            if isSSHHostRefused && sshHost != existing?.sshHost { return false }
            if usesSSHAgent && sshAgentKey.isEmpty { return false }
            if keepsSSHCertificate && sshCertificateRefusal != nil { return false }
            if usesSSHConfig { return !sshConfigHost.isEmpty }
            return !typedSSHValues.host.isEmpty && !Self.savedSSHUsername(sshUsername).isEmpty
        }
        return true
    }

    private var isHostRefused: Bool { Self.refusesHost(host, driver: driverID) }

    /// Whether `host` holds more than the name or address of a server. libSQL
    /// takes a whole URL there, whose token the form moves to its own field,
    /// and SQLite has no host.
    nonisolated static func refusesHost(_ host: String, driver: DriverID) -> Bool {
        guard driver != .libsql, driver != .sqlite, !host.isEmpty else { return false }
        return !ServerAddressRule.allows(splitHostPort(host).host)
    }

    /// The part of a saved connection that a person has to put right, because
    /// it can hold a password that everybody who sees the list can read.
    enum Exposed {
        case host, name

        var help: String {
            switch self {
            case .host: L("The host of this connection holds more than the name of a server, possibly a password. Click to take it apart and check it before you save.")
            case .name: L("The name of this connection holds a password. Click to change the name.")
            }
        }

        func label(of profile: ConnectionProfile) -> String {
            switch self {
            case .host: L("Take the address of \(profile.shownName) apart")
            case .name: L("Change the name of \(profile.shownName)")
            }
        }
    }

    nonisolated static func exposed(in profile: ConnectionProfile) -> Exposed? {
        if let driver = profile.driver, refusesHost(profile.host ?? "", driver: driver) { return .host }
        return profile.shownName == profile.name ? nil : .name
    }

    /// A saved host that is refused stays while the person changes something
    /// else, and their connection goes on as it is.
    private var isHostChanged: Bool { host != existing?.host }

    private var canTakeApartHost: Bool {
        guard driverID == .mongodb else { return PastedServerURL(host, driver: driverID) != nil }
        if case .success = MongoConnectionURI.parse(host) { return true }
        return false
    }

    private var areAdditionalHostsRefused: Bool {
        driverID == .mongodb && mongoAdditionalHosts.split(separator: ",").contains { entry in
            !ServerAddressRule.allows(Self.splitHostPort(String(entry)).host)
        }
    }

    private var isSSHHostRefused: Bool {
        !sshHost.isEmpty && !ServerAddressRule.allows(typedSSHValues.host)
    }

    private var hostRefusal: some View {
        Label(ServerAddressRule.refusal, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(.red)
    }

    /// Moves the parts of a URL in the Host field to their own fields, as the
    /// Parse button does for a MongoDB URI. One that cannot be taken apart
    /// stays, and the form is not saved with it.
    private func takeApartHostURL() {
        let pasted = host
        guard pasted.contains("://") else { return }
        if driverID == .mongodb {
            fill(from: MongoConnectionURI.parse(pasted))
        } else if let url = PastedServerURL(pasted, driver: driverID) {
            host = url.host
            if let parsedPort = url.port { port = String(parsedPort) }
            if let parsedUsername = url.username { username = parsedUsername }
            if let parsedPassword = url.password {
                password = parsedPassword
                elasticsearchAuthMode = .basic
            }
            if let parsedDatabase = url.database { database = parsedDatabase }
            if let asked = url.tlsMode { take(asked) }
        }
        guard host != pasted else { return }
        hostOfAddress = host
        // A name that was made from the host holds the URL too.
        if name.contains(pasted) { name = "" }
    }

    /// Moves the user and the port of `user@host:22` to their own fields.
    private func takeApartSSHHost() {
        guard sshHost != existing?.sshHost, let server = PastedServerURL(sshHost: typedSSHValues.host) else { return }
        sshHost = server.host
        if let parsedPort = server.port { sshPort = String(parsedPort) }
        if let parsedUsername = server.username { sshUsername = parsedUsername }
        if let parsedPassword = server.password { sshPassword = parsedPassword }
    }

    private var placeholderName: String {
        if isFileBased {
            return filePath.isEmpty ? L("New connection") : (filePath as NSString).lastPathComponent
        }
        if driverID == .libsql,
           let parsed = ConnectionConfig.parseLibSQLEndpoint(host: host, tlsMode: tlsMode) {
            return parsed.host
        }
        return host.isEmpty || isHostRefused ? L("New connection") : "\(username.isEmpty ? "" : "\(username)@")\(host)"
    }

    private func displayName(for id: DriverID) -> String {
        switch id {
        case .sqlite: "SQLite"
        case .libsql: "libSQL"
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL / MariaDB"
        case .redis: "Redis"
        case .sqlserver: "SQL Server"
        case .mongodb: "MongoDB"
        case .qdrant: "Qdrant"
        case .elasticsearch: "Elasticsearch"
        case .dynamodb: "DynamoDB"
        }
    }

    private func shortName(for id: DriverID) -> String {
        switch id {
        case .sqlite: "SQLite"
        case .libsql: "libSQL"
        case .postgres: "PostgreSQL"
        case .mysql: "MySQL"
        case .redis: "Redis"
        case .sqlserver: "SQL Server"
        case .mongodb: "MongoDB"
        case .qdrant: "Qdrant"
        case .elasticsearch: "Elasticsearch"
        case .dynamodb: "DynamoDB"
        }
    }

    private func systemImage(for id: DriverID) -> String {
        switch id {
        case .sqlite: "internaldrive"
        case .libsql: "network"
        case .postgres: "cylinder.split.1x2"
        case .mysql: "cylinder"
        case .redis: "memorychip"
        case .sqlserver: "server.rack"
        case .mongodb: "leaf"
        case .qdrant: "point.3.filled.connected.trianglepath.dotted"
        case .elasticsearch: "magnifyingglass"
        case .dynamodb: "bolt.horizontal"
        }
    }

    /// The SSH user name as the profile stores it, without white space
    /// around it. Both SSH engines send the name byte for byte, so a space
    /// pasted at either end would reach the server as part of the name.
    /// White space inside the name is kept.
    nonisolated static func savedSSHUsername(_ typed: String) -> String {
        typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Splits "host:port" apart when the Host field's suffix after its LAST
    /// colon is purely numeric — always a port, never a valid hostname/IPv4
    /// octet. An IPv6 address without brackets is a host as a whole.
    nonisolated static func splitHostPort(_ raw: String) -> (host: String, port: Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colonIndex = trimmed.lastIndex(of: ":") else { return (trimmed, nil) }
        let hostPart = String(trimmed[trimmed.startIndex..<colonIndex])
        let portPart = String(trimmed[trimmed.index(after: colonIndex)...])
        let isIPv6 = hostPart.contains(":") && !hostPart.hasPrefix("[")
        guard !hostPart.isEmpty, !isIPv6, let port = Int(portPart) else { return (trimmed, nil) }
        return (hostPart, port)
    }

    /// Fills Host/Port/Username/Password/Database/TLS from `mongoURIInput`
 /// (task 3, ``). Only overwrites a field the URI
    /// actually specified — e.g. an auth-less URI leaves a previously typed
    /// Username/Password alone rather than clearing it.
    private func parseMongoURI() { fill(from: MongoConnectionURI.parse(mongoURIInput)) }

    private func fill(from uri: Result<MongoConnectionURI.ParsedFields, MongoConnectionURI.ParseError>) {
        switch uri {
        case .success(let fields):
            host = fields.host
            port = String(fields.port)
            if let parsedUsername = fields.username { username = parsedUsername }
            if let parsedPassword = fields.password { password = parsedPassword }
            if let parsedDatabase = fields.database { database = parsedDatabase }
            // A URI with a user also says where the user is kept, if only by
            // leaving `authSource` out.
            if fields.username != nil || fields.authDatabase != nil { mongoAuthDatabase = fields.authDatabase ?? "" }
            if let parsedTLSMode = fields.tlsMode { take(parsedTLSMode) }
            if !fields.additionalHosts.isEmpty { mongoAdditionalHosts = fields.additionalHosts.joined(separator: ", ") }
            if let parsedReplicaSet = fields.replicaSet { mongoReplicaSetName = parsedReplicaSet }
            if let parsedMechanism = fields.authMechanism { mongoAuthMechanism = parsedMechanism.rawValue }
            if let parsedAppName = fields.appName { mongoAppName = parsedAppName }
            mongoURIError = nil
        case .failure(let error):
            mongoURIError = error.message
        }
    }

    /// The mechanisms to offer. A stored name this build does not know stays
    /// in the list: without a matching option the picker would show nothing
    /// selected, and the driver refuses the name with a clear message.
    nonisolated static func mongoAuthMechanismNames(including current: String) -> [String] {
        let known = MongoAuthMechanism.allCases.map(\.rawValue)
        return current.isEmpty || known.contains(current) ? known : known + [current]
    }

    private var deletesTexts: Bool {
        // The rest builds the whole profile each time the form is drawn.
        guard !keepsRoutineTexts, existing?.keepsRoutineTexts == true || review.strictestDeletesTexts else { return false }
        return review.deletesTexts(saving: builtProfile(), opened: existing)
    }

    func builtProfile() -> ConnectionProfile {
        var profile = existing ?? ConnectionProfile(driverID: driverID.rawValue, name: "")
        profile.driverID = driverID.rawValue
        profile.name = name.isEmpty ? placeholderName : name
        profile.groupName = groupName.trimmingCharacters(in: .whitespaces).isEmpty
            ? nil : groupName.trimmingCharacters(in: .whitespaces)
        profile.environment = environment.label
        profile.writeConfirmation = confirmation?.rawValue
        profile.isReadOnly = isReadOnly
        profile.asksForOwner = asksForOwner
        profile.historyEnabled = historyEnabled
        profile.keepsRoutineTexts = keepsRoutineTexts
        profile.filePath = isFileBased ? filePath : nil
        // A combined "host:port" pasted into Host (e.g. copied from a
        // BERRYDB_TEST_* env var / Tests/docker/compose.yml, which uses that
        // format) isn't a valid hostname — it breaks URL construction in the
        // HTTP-based drivers (Dynamo/Qdrant) with an opaque "Invalid
        // host/port". Split it apart here so that mistake just works.
        let trimmedHostInput = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let libsqlEndpoint = driverID == .libsql
            ? ConnectionConfig.parseLibSQLEndpoint(host: trimmedHostInput, tlsMode: tlsMode)
            : nil
        let normalizedHost: String
        let embeddedPort: Int?
        if driverID == .libsql {
            normalizedHost = libsqlEndpoint?.sanitizedHost ?? Self.splitHostPort(host).host
            embeddedPort = libsqlEndpoint?.port
        } else {
            (normalizedHost, embeddedPort) = Self.splitHostPort(host)
        }
        profile.host = isFileBased ? nil : normalizedHost
        profile.port = isFileBased ? nil : (Int(port.trimmingCharacters(in: .whitespaces)) ?? embeddedPort ?? defaultPort)
        // Trimmed: these are structural fields (identifiers/region), never
        // meaningfully whitespace-sensitive — unlike password/secret below,
        // which is left as-typed since a real secret could contain spaces.
        let trimmedUsername = username.trimmingCharacters(in: .whitespaces)
        let trimmedDatabase = database.trimmingCharacters(in: .whitespaces)
        profile.username = isFileBased ? nil : (trimmedUsername.isEmpty ? nil : trimmedUsername)
        profile.database = isFileBased ? nil : (trimmedDatabase.isEmpty ? nil : trimmedDatabase)
        if driverID == .libsql {
            let libsqlTLSMode: TLSMode = (libsqlEndpoint?.useTLS == false) ? .disable : .require
            profile.tlsMode = libsqlTLSMode.rawValue
            profile.tlsCACertPath = nil
            profile.tlsClientCertPath = nil
            profile.tlsClientKeyPath = nil
        } else if !usesRecognition, !hasUnknownTLSMode {
            // A mode stored before choices were marked stays as it is.
            if existing == nil || existing?.recognition != nil || existing?.tlsMode != tlsMode.rawValue {
                profile.choose(tlsMode)
            }
            profile.tlsCACertPath = (tlsMode.verifiesCertificate && !tlsCACertPath.isEmpty)
                ? tlsCACertPath : nil
            profile.tlsClientCertPath = (tlsMode != .disable && !tlsClientCertPath.isEmpty)
                ? tlsClientCertPath : nil
            profile.tlsClientKeyPath = (tlsMode != .disable && !tlsClientKeyPath.isEmpty)
                ? tlsClientKeyPath : nil
        }
        let trimmedAdditionalHosts = mongoAdditionalHosts.trimmingCharacters(in: .whitespaces)
        let trimmedReplicaSet = mongoReplicaSetName.trimmingCharacters(in: .whitespaces)
        profile.mongoAdditionalHosts = (driverID == .mongodb && !trimmedAdditionalHosts.isEmpty) ? trimmedAdditionalHosts : nil
        profile.mongoReplicaSet = (driverID == .mongodb && !trimmedReplicaSet.isEmpty) ? trimmedReplicaSet : nil
        let trimmedAppName = mongoAppName.trimmingCharacters(in: .whitespaces)
        let trimmedAuthDatabase = mongoAuthDatabase.trimmingCharacters(in: .whitespaces)
        profile.mongoAuthMechanism = (driverID == .mongodb && !mongoAuthMechanism.isEmpty) ? mongoAuthMechanism : nil
        profile.mongoAppName = (driverID == .mongodb && !trimmedAppName.isEmpty) ? trimmedAppName : nil
        profile.mongoAuthDatabase = (driverID == .mongodb && !trimmedAuthDatabase.isEmpty) ? trimmedAuthDatabase : nil
        profile.elasticsearchAPIKeyEnabled = driverID == .elasticsearch && elasticsearchAuthMode == .apiKey
        let allowsSSH = !isFileBased && driverID != .libsql && sshEnabled
        profile.sshEnabled = allowsSSH
        profile.sshHost = allowsSSH ? typedSSHValues.host : nil
        profile.sshPort = allowsSSH ? (Int(sshPort) ?? 22) : nil
        profile.sshUsername = allowsSSH ? Self.savedSSHUsername(sshUsername) : nil
        profile.sshConfigHost = allowsSSH && usesSSHConfig && !sshConfigHost.isEmpty ? sshConfigHost : nil
        if profile.sshConfigHost != nil {
            // Only what was typed is kept, so that the file decides the rest.
            let typed = typedSSHValues
            profile.sshHost = typed.host.isEmpty ? nil : typed.host
            profile.sshPort = typed.port > 0 ? typed.port : nil
            profile.sshUsername = typed.username.isEmpty ? nil : typed.username
        }
        profile.sshAgentKey = allowsSSH && usesSSHAgent && !sshAgentKey.isEmpty ? sshAgentKey : nil
        profile.sshKeyPath = allowsSSH && !usesSSHAgent && !sshKeyPath.isEmpty ? sshKeyPath : nil
        profile.sshCertificatePath = allowsSSH && keepsSSHCertificate ? sshCertificatePath : nil
        profile.sshJumpHosts = allowsSSH ? jumpHosts : []
        profile.sshAcceptsNewHostKeys = allowsSSH && sshAcceptsNewHostKeys
        profile.sshAsksForSecrets = allowsSSH && sshAsksForSecrets
        profile.bindSSHPassword(isNew: !sshPassword.isEmpty, to: linkedServer, replacing: existing)
        profile.tlsIsAskedFor = usesRecognition && asksForTLS ? true : nil
        // Once all is set that decides whether what is remembered still
        // counts: `hasServer(of:)`.
        if usesRecognition { setRecognition(in: &profile) }
        // A bookmark is only valid for the path it was made for, so one
        // survives only while its path is unchanged. A path edited by hand
        // gets its bookmark the first time it connects.
        for field in ProfileFileField.fields(of: profile) {
            profile[keyPath: field.bookmark] = bookmark(for: field, path: profile[keyPath: field.path])
        }
        return profile
    }

    private func setRecognition(in profile: inout ConnectionProfile) {
        if let metServer, profile.hasServer(of: metServer.profile) {
            profile.remember(metServer.server)
        } else if existing.map({ $0.recognition != nil && $0.hasServer(of: profile) }) != true {
            profile.remember(nil)
        }
        profile.tlsClientCertPath = tlsClientCertPath.isEmpty ? nil : tlsClientCertPath
        profile.tlsClientKeyPath = tlsClientKeyPath.isEmpty ? nil : tlsClientKeyPath
    }

    private func bookmark(for field: ProfileFileField, path: String?) -> Data? {
        guard let path else { return nil }
        if let picked = pickedBookmarks[field], picked.path == path { return picked.bookmark }
        guard let existing, existing[keyPath: field.path] == path else { return nil }
        return existing[keyPath: field.bookmark]
    }

    private func save(_ profile: ConnectionProfile) {
        let secrets = typedSecrets(for: profile)
        saveRefusal = review.refusal(profile, secrets)
        guard saveRefusal == nil else { return }
        isSaving = true
        Task {
            let isSaved = await onSave(profile, secrets)
            isSaving = false
            if isSaved { dismiss() }
        }
    }

    /// A production server should prove who it is. The offer changes the TLS
    /// setting only when a connection with it works, so accepting it cannot
    /// leave a connection that no longer opens.
    @ViewBuilder
    private var certificateCheck: some View {
        if availableConfigTabs.contains(.tls) {
            if !usesRecognition, !tlsMode.checksServer(on: driverID) {
                Label(L("The server's certificate is not checked."), systemImage: "exclamationmark.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(L("Verify Certificate and Test")) { Task { await verifyCertificate() } }
                    .disabled(testState == .testing)
            }
            if testedCertificate, case .done(let report) = testState {
                testBreakdown(report)
                if report.errorMessage != nil {
                    Text(L("The TLS setting was not changed. With a private certificate authority, choose its file in the TLS tab."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func verifyCertificate() async {
        let before = tlsMode
        tlsMode = .verifyFull
        testedCertificate = true
        testState = .testing
        await runTest()
        if case .done(let report) = testState, report.errorMessage != nil, tlsMode == .verifyFull { tlsMode = before }
    }

    private var effectivePassword: String {
        if !password.isEmpty { return password }
        if driverID == .libsql,
           let tokenFromURL = ConnectionConfig.parseLibSQLEndpoint(host: host, tlsMode: tlsMode)?.authToken {
            return tokenFromURL
        }
        return ""
    }

    /// `profile` is the one being saved. The jump hosts' item is written
    /// whole, so it is written only when a secret was typed or a host that
    /// had one was removed, turning the tunnel off included, which empties
    /// the list. After a jump host was changed to another server, saving
    /// drops the stored item, so what is kept of it is written again.
    private func typedSecrets(for profile: ConnectionProfile) -> ConnectionSecrets {
        let dbSecret = effectivePassword
        let allowsSSH = !isFileBased && driverID != .libsql && sshEnabled
        var jumpHostText: String?
        let (merged, stored) = mergedJumpHostSecrets(for: profile)
        let isDropped = existing.map { profile.hasMovedJumpHost(since: $0) } ?? false
        if merged != stored || (isDropped && !merged.isEmpty) { jumpHostText = try? SSHJumpHostSecret.encode(merged) }
        return ConnectionSecrets(
            dbPassword: dbSecret.isEmpty ? nil : dbSecret,
            sshPassword: (allowsSSH && !sshPassword.isEmpty) ? sshPassword : nil,
            sshPassphrase: (allowsSSH && !sshPassphrase.isEmpty) ? sshPassphrase : nil,
            elasticsearchAPIKey: elasticsearchAPIKey.isEmpty ? nil : elasticsearchAPIKey,
            sshJumpHosts: jumpHostText
        )
    }

    private func builtConfig(from profile: ConnectionProfile) -> ConnectionConfig {
        // Prefer freshly typed secrets; fall back to stored ones when editing
 // (Keychain stays the single access point).
        func effective(_ typed: String, _ kind: KeychainService.SecretKind) -> String? {
            if !typed.isEmpty { return typed }
            guard let existing else { return nil }
            return review.savedSecret(kind, of: existing.id)
        }
        // `makeConfig` itself gates on `elasticsearchAPIKeyEnabled` (set by
        // `builtProfile()` above from the current mode), same as it gates
        // `SSHConfig` on `sshEnabled` — switching back to Basic actually
        // stops sending a previously stored key, not just hiding the field.
        return profile.makeConfig(
            password: effective(effectivePassword, .database),
            sshPassword: keepsSSHPassword ? effective(sshPassword, .ssh) : (sshPassword.isEmpty ? nil : sshPassword),
            sshPassphrase: effective(sshPassphrase, .sshPassphrase),
            elasticsearchAPIKey: effective(elasticsearchAPIKey, .elasticsearchAPIKey),
            jumpHostSecrets: profile.sshJumpHosts.isEmpty ? [:] : mergedJumpHostSecrets(for: profile).merged
        )
    }

    private func startTest() {
        testState = .testing
        testTask = Task { await runTest() }
    }

    /// Also closes the sheet that says how the server ended the test, whose
    /// result then stays.
    private func stopTest() {
        testTask?.cancel()
        sshConversation.cancel()
        typedForTest = SSHTypedSecrets()
        if testState == .testing { testState = .idle }
    }

    private func runTest() async {
        // The test opens the same files a connect would, so a saved profile is
        // tested through its bookmarks and not only through the paths.
        let tested = builtProfile()
        switch ProfileFileAccess.open(tested) {
        case let .success(access):
            let typed = sshConversation.attending(typedForTest)
            let report = await onTest(builtConfig(from: access.effective), typed)
            withExtendedLifetime(access.tokens) {}
            guard !Task.isCancelled else { return }
            sshConversation.finish(with: report.sshQuestion)
            testState = .done(report)
            hostKeyQuestion = report.hostKey
            sshSecretQuestion = report.sshSecret
            serverQuestion = report.server
            if let server = report.knownServer { metServer = MetServer(profile: tested, server: server) }
            if report.hostKey == nil, report.sshSecret == nil, report.server == nil { typedForTest = SSHTypedSecrets() }
        case let .failure(needed):
            testState = .done(ConnectionTestReport(
                steps: [],
                errorMessage: L("BerryDB needs permission to open \(needed.lastPath). Choose the file again.")
            ))
        }
    }

 /// Per-step result list for the last test.
    @ViewBuilder
    private func testBreakdown(_ report: ConnectionTestReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(report.steps) { result in
                HStack(spacing: 6) {
                    Image(systemName: result.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result.passed ? .green : .red)
                    .accessibilityLabel(result.passed ? L("Passed") : L("Failed"))
                    Text(stepLabel(result.step))
                    Spacer()
                    Text(verbatim: String(format: "%.0f ms", result.seconds * 1000))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .font(.caption)
            }
            if let error = report.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .textSelection(.enabled)
            } else {
                Label(L("Connection successful"), systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
    }

    private func stepLabel(_ step: ConnectionTestReport.Step) -> String {
        switch step {
        case .tunnel: L("SSH tunnel")
        case .connect: L("Connect")
        case .ping: L("Ping")
        }
    }

    @MainActor
    private func pickFile(into binding: Binding<String>, updateName: Bool, field: ProfileFileField) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "sqlite"), UTType(filenameExtension: "db"),
            UTType(filenameExtension: "sqlite3"), UTType(filenameExtension: "db3"),
        ].compactMap(\.self)
        if panel.runModal() == .OK, let url = panel.url {
            binding.wrappedValue = url.path
            rememberBookmark(for: url, field: field)
            if updateName && name.isEmpty { name = url.lastPathComponent }
        }
    }

    @MainActor
    private func pickKeyFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            sshKeyPath = url.path
            rememberBookmark(for: url, field: .sshKey)
            if !sshEnabled { sshEnabled = true }
        }
    }

    @MainActor
    private func pickPEM(into binding: Binding<String>, field: ProfileFileField) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            binding.wrappedValue = url.path
            rememberBookmark(for: url, field: field)
        }
    }

    @MainActor
    private func pickCACert() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "pem"), UTType(filenameExtension: "crt"),
            UTType(filenameExtension: "cer"), UTType(filenameExtension: "der"),
            .x509Certificate, .data,
        ].compactMap(\.self)
        if panel.runModal() == .OK, let url = panel.url {
            tlsCACertPath = url.path
            rememberBookmark(for: url, field: .caCert)
        }
    }

    /// Keeps the bookmark made while the panel's grant is fresh, together with
    /// the path it was made for. `builtProfile` drops it again if the path is
    /// edited afterwards.
    @MainActor
    private func rememberBookmark(for url: URL, field: ProfileFileField) {
        pickedBookmarks[field] = (url.path, try? FileBookmark.make(for: url))
    }
}
