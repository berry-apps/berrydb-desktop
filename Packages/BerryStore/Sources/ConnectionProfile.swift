import BerryDriverKit
import Foundation
import GRDB

/// Persisted connection profile — must NEVER contain a password/secret
/// (secrets live only in the Keychain, looked up by UUID).
public struct ConnectionProfile: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var driverID: String
    public var name: String
    public var groupName: String?
    /// The environment label, read and written through `environment`:
    /// "production", "staging", "development", or the colour of the custom
    /// label `environmentName` names. Only "production" was ever written
    /// before the other labels existed.
    public var envColor: String?
    public var environmentName: String?
    /// A `WriteConfirmation`, or nil while none was chosen.
    public var writeConfirmation: String?
    /// See `ConnectionProtection.isReadOnly`.
    public var isReadOnly = false
    /// See `ConnectionProtection.asksForOwner`.
    public var asksForOwner = false
    public var sortOrder: Int

    // SQLite
    public var filePath: String?
    /// Security-scoped bookmark for `filePath`. The path stays the displayed
    /// and sealed value; the bookmark is how a sandboxed app reopens the file.
    public var fileBookmark: Data?

    // Network drivers
    public var host: String?
    public var port: Int?
    public var username: String?
    public var database: String?
 /// raw value of `TLSMode`; defaults to `prefer`.
    public var tlsMode: String
    /// Whether somebody picked `tlsMode`. Nil for a row from before v244,
    /// which kept no difference between a choice and the default.
    public var tlsIsChosen: Bool?
    /// What is remembered of the server, a `KnownServer` as JSON. Written by
    /// `BerryStore.remember(_:for:key:)` and `remember(_:)`.
    public private(set) var tlsKnownServer: String?
    /// Whether the address that was pasted for this connection asks for
    /// encryption. In the "Automatic" setting a person is then asked before
    /// it goes on without, also where no network lies before the server. Nil
    /// for no, which adds nothing to what is sealed.
    public var tlsIsAskedFor: Bool?
 /// path to a custom CA certificate (PEM) for verifying servers.
 /// A file path, not a secret, so it lives in the profile.
    public var tlsCACertPath: String?
 /// client certificate + key paths for mutual TLS.
    public var tlsClientCertPath: String?
    public var tlsClientKeyPath: String?
    /// Security-scoped bookmarks for the three TLS file paths above.
    public var tlsCACertBookmark: Data?
    public var tlsClientCertBookmark: Data?
    public var tlsClientKeyBookmark: Data?

    /// Mongo replica-set seed members beyond `host`/`port` — comma-separated
 /// `"host:port"` entries, Mongo-only field.
    /// Not a secret, so it lives in the profile like `tlsCACertPath`.
    public var mongoAdditionalHosts: String?
    /// Mongo `replicaSet=<name>` — verified against the connected primary's
    /// own `hello` `setName` at connect time.
    public var mongoReplicaSet: String?
    /// The mechanism to sign in to MongoDB with, by its
    /// `MongoAuthMechanism` name. Nil negotiates one with the server.
    public var mongoAuthMechanism: String?
    /// The application name sent to MongoDB, `appName` in a connection
    /// string.
    public var mongoAppName: String?
    /// The database that holds the MongoDB account, `authSource` in a
    /// connection string. Nil takes `database`, else "admin".
    public var mongoAuthDatabase: String?

 /// Elasticsearch auth mode: `true` = API key
    /// (Keychain `.elasticsearchAPIKey`), `false` = Basic (`username`/the
    /// Keychain `.database` password). A persisted flag, not an implicit
    /// "is a key stored" check — same reasoning as `sshEnabled` gating
    /// `SSHConfig`: switching back to Basic must actually stop sending a
    /// previously stored key, not silently keep using it.
    public var elasticsearchAPIKeyEnabled: Bool

 // SSH tunnel — secrets (password/passphrase) live in the Keychain.
    public var sshEnabled: Bool
    public var sshHost: String?
    public var sshPort: Int?
    public var sshUsername: String?
    public var sshKeyPath: String?
    /// Security-scoped bookmark for `sshKeyPath`.
    public var sshKeyBookmark: Data?
    /// The OpenSSH certificate that goes with the key of the SSH host.
    public var sshCertificatePath: String?
    /// Security-scoped bookmark for `sshCertificatePath`.
    public var sshCertificateBookmark: Data?
    /// The servers the tunnel passes through before `sshHost`, in the order
    /// it reaches them (`SSHConfig.jumpHosts`). Stored as JSON in one
    /// column; their secrets are in the Keychain under the profile, keyed
    /// by each host's `id` (`SSHJumpHostSecret`).
    public var sshJumpHosts: [SSHJumpHostProfile]
    /// `SSHConfig.acceptsNewHostKeys`.
    public var sshAcceptsNewHostKeys: Bool
    /// `SSHConfig.configHost`. The SSH fields above that are nil, and an
    /// empty list of jump hosts, then stand for what the file says.
    public var sshConfigHost: String?
    /// `SSHConfig.passwordServer`. Nil for a connection entered by hand,
    /// whose password is for `sshHost`.
    public var sshPasswordServer: String?
    /// `SSHConfig.agentKey`.
    public var sshAgentKey: String?
    /// The passwords and passphrases of the SSH host and the jump hosts are
    /// asked for at each connection, and none is stored.
    public var sshAsksForSecrets: Bool

    public var createdAt: Date
 /// Whether executed statements are logged to query history.
    public var historyEnabled: Bool
    /// Whether the texts of functions, procedures and triggers are kept, with
    /// their passwords masked. The store deletes them when it is turned off.
    public var keepsRoutineTexts: Bool

    public init(
        id: UUID = UUID(),
        driverID: String,
        name: String,
        groupName: String? = nil,
        envColor: String? = nil,
        sortOrder: Int = 0,
        filePath: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        username: String? = nil,
        database: String? = nil,
        tlsMode: String = TLSMode.prefer.rawValue,
        tlsCACertPath: String? = nil,
        tlsClientCertPath: String? = nil,
        tlsClientKeyPath: String? = nil,
        mongoAdditionalHosts: String? = nil,
        mongoReplicaSet: String? = nil,
        mongoAuthMechanism: String? = nil,
        mongoAppName: String? = nil,
        mongoAuthDatabase: String? = nil,
        elasticsearchAPIKeyEnabled: Bool = false,
        sshEnabled: Bool = false,
        sshHost: String? = nil,
        sshPort: Int? = nil,
        sshUsername: String? = nil,
        sshKeyPath: String? = nil,
        sshCertificatePath: String? = nil,
        sshJumpHosts: [SSHJumpHostProfile] = [],
        sshAcceptsNewHostKeys: Bool = false,
        sshConfigHost: String? = nil,
        sshPasswordServer: String? = nil,
        sshAgentKey: String? = nil,
        sshAsksForSecrets: Bool = false,
        createdAt: Date = Date(),
        historyEnabled: Bool = true,
        keepsRoutineTexts: Bool = true
    ) {
        self.id = id
        self.driverID = driverID
        self.name = name
        self.groupName = groupName
        self.envColor = envColor
        self.sortOrder = sortOrder
        self.filePath = filePath
        self.host = host
        self.port = port
        self.username = username
        self.database = database
        self.tlsMode = tlsMode
        self.tlsCACertPath = tlsCACertPath
        self.tlsClientCertPath = tlsClientCertPath
        self.tlsClientKeyPath = tlsClientKeyPath
        self.mongoAdditionalHosts = mongoAdditionalHosts
        self.mongoReplicaSet = mongoReplicaSet
        self.mongoAuthMechanism = mongoAuthMechanism
        self.mongoAppName = mongoAppName
        self.mongoAuthDatabase = mongoAuthDatabase
        self.elasticsearchAPIKeyEnabled = elasticsearchAPIKeyEnabled
        self.sshEnabled = sshEnabled
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.sshUsername = sshUsername
        self.sshKeyPath = sshKeyPath
        self.sshCertificatePath = sshCertificatePath
        self.sshJumpHosts = sshJumpHosts
        self.sshAcceptsNewHostKeys = sshAcceptsNewHostKeys
        self.sshConfigHost = sshConfigHost
        self.sshPasswordServer = sshPasswordServer
        self.sshAgentKey = sshAgentKey
        self.sshAsksForSecrets = sshAsksForSecrets
        self.createdAt = createdAt
        self.historyEnabled = historyEnabled
        self.keepsRoutineTexts = keepsRoutineTexts
    }

    public var driver: DriverID? { DriverID(rawValue: driverID) }

    /// `host` for a text. One saved as a whole URL can hold a password. libSQL
    /// connects to a URL, so there it is what the driver reads as the address:
    /// in `https://one.example:443/x@two.example` that is `one.example`. One
    /// without a scheme is shown as the URL that is dialed, because
    /// `sanitizedHost` leaves out its port.
    public var shownHost: String? {
        guard driver == .libsql, let host, !ServerAddressRule.allows(host),
              let endpoint = ConnectionConfig.parseLibSQLEndpoint(host: host, tlsMode: knownTLSMode ?? .verifyFull)
        else { return host.map(ServerAddressRule.withoutPassword) }
        return host.contains("://") ? endpoint.sanitizedHost : endpoint.baseURL.absoluteString
    }

    /// `name` for a program. A person can have written an address with its
    /// password into it.
    public var shownName: String { ServerAddressRule.nameWithoutPassword(name) }

    /// Nil for a stored value that is none of the known ones, as a newer
    /// version can write. It is never replaced by a guess.
    public var knownTLSMode: TLSMode? { TLSMode(rawValue: tlsMode) }

    /// Whether it opens `filePath` and reaches no server. A driver that is
    /// not known counts as SQLite, as in `makeConfig`.
    public var opensFile: Bool { (driver ?? .sqlite) == .sqlite }

    /// `tlsMode` of a connection in the "Automatic" setting: nobody chose a
    /// mode, and the server decides which one is used.
    public static let automaticTLS = "automatic"

    /// How the connection stands to its server in the "Automatic" setting;
    /// nil with a TLS mode chosen by hand.
    ///
    /// "Prefer" was the default before v244, so in a row from then nobody
    /// chose it. For SQL Server that goes for every mode, but one that names a
    /// check of the certificate is met like a new connection: whoever saved it
    /// expects no sign-in at a server that cannot be verified.
    public var recognition: ServerRecognition? {
        guard let driver, driver.recognisesServers, tlsIsChosen != true else { return nil }
        if tlsMode == Self.automaticTLS {
            // A value that cannot be read counts as none, which asks.
            let data = tlsKnownServer.map { Data($0.utf8) }
            let known = data.flatMap { try? JSONDecoder().decode(KnownServer.self, from: $0) }
            return known.map(ServerRecognition.known) ?? .new
        }
        return switch knownTLSMode {
        case .prefer: .earlier
        case .disable, .require: driver == .sqlserver ? .earlier : nil
        case .verifyCA, .verifyFull: driver == .sqlserver ? .new : nil
        case nil: nil
        }
    }

    /// Puts the connection into the "Automatic" setting with what is known of
    /// its server, nil for nothing.
    public mutating func remember(_ server: KnownServer?) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        tlsMode = Self.automaticTLS
        tlsIsChosen = nil
        tlsCACertPath = nil
        tlsCACertBookmark = nil
        tlsKnownServer = server.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    /// Meets the server anew where it decides about TLS. One saved before
    /// servers were remembered is then asked about like a new one.
    public mutating func forgetServer() {
        if recognition != nil { remember(nil) }
    }

    /// Takes the TLS mode and what is remembered of the server from `other`.
    public mutating func keepServer(of other: ConnectionProfile) {
        (tlsMode, tlsIsChosen, tlsKnownServer) = (other.tlsMode, other.tlsIsChosen, other.tlsKnownServer)
        (tlsCACertPath, tlsCACertBookmark) = (other.tlsCACertPath, other.tlsCACertBookmark)
    }

    /// Goes by a mode that somebody picked, with nothing remembered.
    public mutating func choose(_ mode: TLSMode) {
        (tlsMode, tlsIsChosen, tlsKnownServer, tlsIsAskedFor) = (mode.rawValue, true, nil, nil)
    }

    /// Whether this connects to the same server the same way as `other`, so
    /// that what is known of it counts for both. That it has no TLS was
    /// accepted without a question where nothing asked for TLS.
    public func hasServer(of other: ConnectionProfile) -> Bool {
        guard (tlsIsAskedFor == true) == (other.tlsIsAskedFor == true) else { return false }
        let usualPort = driver?.defaultPort
        guard driverID == other.driverID, host == other.host, sshEnabled == other.sshEnabled,
              (port ?? usualPort) == (other.port ?? usualPort), mongoAdditionalHosts == other.mongoAdditionalHosts
        else { return false }
        return !sshEnabled || hasSSHHost(of: other)
    }

    /// Nil also for a stored value that is none of the known ones.
    public var environment: EnvironmentLabel? {
        get {
            switch envColor {
            case "production": return .production
            case "staging": return .staging
            case "development": return .development
            default:
                guard let color = envColor.flatMap(EnvironmentLabel.Color.init(rawValue:)),
                      let name = environmentName.flatMap(EnvironmentLabel.customName) else { return nil }
                return .custom(name: name, color: color)
            }
        }
        set {
            environmentName = nil
            switch newValue {
            case .production: envColor = "production"
            case .staging: envColor = "staging"
            case .development: envColor = "development"
            case .custom(let name, let color):
                envColor = color.rawValue
                environmentName = name
            case nil: envColor = nil
            }
        }
    }

    /// A stored level this build does not know counts as the strictest one.
    public var protection: ConnectionProtection {
        ConnectionProtection(
            label: environment, confirmation: writeConfirmation.map { WriteConfirmation(rawValue: $0) ?? .everyWrite },
            isReadOnly: isReadOnly, asksForOwner: asksForOwner
        )
    }

    public var isProduction: Bool { protection.isProduction }

    /// Whether the SSH host is the server and the user it is in `other`, so
    /// that a password saved for the one is meant for the other.
    public func hasSSHHost(of other: ConnectionProfile) -> Bool {
        // Without a port, a linked host has the one of the config file.
        let usualPort = sshConfigHost == nil ? 22 : 0
        return sshHost == other.sshHost && sshUsername == other.sshUsername && sshConfigHost == other.sshConfigHost
            && (sshPort ?? usualPort) == (other.sshPort ?? usualPort)
    }

    /// Whether a password saved for the SSH host of `other` still counts for
    /// this profile. A connection that asks each time saves none, so what it
    /// still has stored is left over.
    public func keepsSSHPassword(of other: ConnectionProfile) -> Bool {
        !other.sshAsksForSecrets && hasSSHHost(of: other)
    }

    /// Whether a jump host is another server or user than it was in `other`.
    public func hasMovedJumpHost(since other: ConnectionProfile) -> Bool {
        sshJumpHosts.contains { host in
            other.sshJumpHosts.contains { $0.id == host.id && !host.isSameServer(as: $0) }
        }
    }

    /// Notes which server the SSH password is for. A new one is for `server`,
    /// what the SSH config file named when it was typed, nil where it could
    /// not be read. One that is kept stays with the server it had in
    /// `existing`.
    public mutating func bindSSHPassword(isNew: Bool, to server: String?, replacing existing: ConnectionProfile?) {
        guard sshConfigHost != nil, !sshAsksForSecrets else {
            sshPasswordServer = nil
            return
        }
        if isNew {
            sshPasswordServer = server
        } else if let existing, hasSSHHost(of: existing) {
            sshPasswordServer = existing.sshPasswordServer
        } else {
            sshPasswordServer = nil
        }
    }

    /// The configuration to connect with. The secrets are not part of the
    /// profile and come from the Keychain. A profile that wants a tunnel
    /// always gets one: with no SSH server it fails to open, instead of
    /// reaching the database's address from this Mac.
    public func makeConfig(
        password: String?,
        sshPassword: String? = nil,
        sshPassphrase: String? = nil,
        elasticsearchAPIKey: String? = nil,
        jumpHostSecrets: [UUID: SSHJumpHostSecret] = [:]
    ) -> ConnectionConfig {
        var ssh: SSHConfig?
        let isLinked = sshConfigHost != nil
        if sshEnabled {
            ssh = SSHConfig(
                host: sshHost ?? "",
                port: sshPort ?? (isLinked ? 0 : 22),
                username: sshUsername ?? "",
                password: sshAsksForSecrets ? nil : sshPassword,
                privateKeyPath: sshKeyPath,
                keyPassphrase: sshAsksForSecrets ? nil : sshPassphrase,
                jumpHosts: sshJumpHosts.map { jump in
                    let secret = sshAsksForSecrets ? nil : jumpHostSecrets[jump.id]
                    return SSHJumpHost(
                        host: jump.host, port: jump.port, username: jump.username,
                        password: secret?.password, privateKeyPath: jump.keyPath,
                        keyPassphrase: secret?.keyPassphrase, agentKey: jump.agentKey,
                        certificatePaths: jump.certificatePath.map { [$0] } ?? [])
                },
                acceptsNewHostKeys: sshAcceptsNewHostKeys,
                configHost: sshConfigHost,
                agentKey: sshAgentKey,
                certificatePaths: sshCertificatePath.map { [$0] } ?? [],
                passwordServer: sshPasswordServer
            )
        }
        // DynamoDB has no username/password/database — the connection sheet
        // reuses those three fields (relabeled) for AWS SigV4 credentials
        // rather than adding a parallel set of profile columns/Keychain kind
 // for one driver ("AWS credentials" secret
        // type, simplified: Access Key ID/Secret/Region instead of a new
        // ConnectionProfile field + KeychainService.SecretKind).
        let isDynamoDB = driver == .dynamodb
        // "host:port, host:port" -> ["host:port", "host:port"] — empty/blank
        // entries dropped, nil (not []) when nothing usable remains so
        // `ConnectionConfig.additionalHosts == nil` stays the "single seed"
        // steady state every non-Mongo driver already expects.
        let parsedAdditionalHosts: [String]? = mongoAdditionalHosts.flatMap { raw in
            let hosts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return hosts.isEmpty ? nil : hosts.map(ServerAddressRule.withoutPassword)
        }
        // A host that is a URL reaches no server, so its password would go
        // only to a name server and into the message about it. libSQL takes a
        // URL and reads its token from it.
        let host = driver == .libsql ? host : shownHost
        let recognition = recognition
        // A server that is met first can be vouched for by the file saved
        // with the mode: `ConnectionConfig.meetingServer`.
        let usesSavedMode = recognition == nil || (recognition == .new && tlsCACertPath?.isEmpty == false)
        var config = ConnectionConfig(
            driver: driver ?? .sqlite,
            name: name,
            filePath: filePath,
            host: host,
            port: port,
            username: isDynamoDB ? nil : username,
            password: isDynamoDB ? nil : password,
            database: isDynamoDB ? nil : database,
            tlsMode: usesSavedMode ? knownTLSMode ?? .verifyFull : .prefer,
            caCertPath: usesSavedMode ? tlsCACertPath : nil,
            clientCertPath: tlsClientCertPath,
            clientKeyPath: tlsClientKeyPath,
            ssh: ssh,
            awsAccessKeyID: isDynamoDB ? username : nil,
            awsSecretAccessKey: isDynamoDB ? password : nil,
            awsRegion: isDynamoDB ? database : nil,
            additionalHosts: driver == .mongodb ? parsedAdditionalHosts : nil,
            mongoReplicaSet: driver == .mongodb ? mongoReplicaSet : nil,
            mongoAuthMechanism: driver == .mongodb ? mongoAuthMechanism : nil,
            mongoAppName: driver == .mongodb ? mongoAppName : nil,
            mongoAuthDatabase: driver == .mongodb ? mongoAuthDatabase : nil,
            elasticsearchAPIKey: (driver == .elasticsearch && elasticsearchAPIKeyEnabled) ? elasticsearchAPIKey : nil,
            isReadOnly: isReadOnly
        )
        guard let recognition else {
            config.hasUnknownTLSMode = knownTLSMode == nil
            return config
        }
        config.recognition = recognition
        config.asksForTLS = tlsIsAskedFor == true
        return recognition.known.map { config.recognised(as: $0) } ?? config
    }
}

/// One server of `ConnectionProfile.sshJumpHosts`. No secret: its password
/// or key passphrase is an `SSHJumpHostSecret` in the Keychain.
public struct SSHJumpHostProfile: Identifiable, Hashable, Codable, Sendable {
    /// Keys the host's secrets, so they follow it when the list is
    /// reordered.
    public var id: UUID
    public var host: String
    public var port: Int
    public var username: String
    /// A private key file; when set it wins over the password.
    public var keyPath: String?
    /// Security-scoped bookmark for `keyPath`.
    public var keyBookmark: Data?
    /// The fingerprint of a key in the person's ssh-agent; when set it wins
    /// over a key file and a password. Lists saved before it existed have no
    /// such key, which reads as nil.
    public var agentKey: String?
    /// The OpenSSH certificate that goes with the key file, and its
    /// security-scoped bookmark. Not in older lists either.
    public var certificatePath: String?
    public var certificateBookmark: Data?

    public init(
        id: UUID = UUID(), host: String, port: Int = 22, username: String, keyPath: String? = nil,
        keyBookmark: Data? = nil, agentKey: String? = nil, certificatePath: String? = nil,
        certificateBookmark: Data? = nil
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.keyPath = keyPath
        self.keyBookmark = keyBookmark
        self.agentKey = agentKey
        self.certificatePath = certificatePath
        self.certificateBookmark = certificateBookmark
    }
}

extension SSHJumpHostProfile {
    /// Whether a password saved for `other` is meant for this one.
    public func isSameServer(as other: SSHJumpHostProfile) -> Bool {
        host == other.host && port == other.port && username == other.username
    }
}

/// The password and key passphrase of one jump host. A profile keeps those
/// of all its jump hosts in one Keychain item, as the JSON `encode` writes,
/// so deleting or duplicating a profile covers them with its other secrets.
public struct SSHJumpHostSecret: Codable, Equatable, Sendable {
    public var password: String?
    public var keyPassphrase: String?

    public init(password: String? = nil, keyPassphrase: String? = nil) {
        self.password = password
        self.keyPassphrase = keyPassphrase
    }

    /// The Keychain text for `secrets`, keyed by each jump host's ID.
    public static func encode(_ secrets: [UUID: SSHJumpHostSecret]) throws -> String {
        let keyed = Dictionary(uniqueKeysWithValues: secrets.map { ($0.key.uuidString.lowercased(), $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(keyed), as: UTF8.self)
    }

    /// The secrets to store after an edit: each field of `typed` replaces
    /// the stored one, an empty field keeps it, and the hosts not in
    /// `keeping`, removed from the list, lose theirs.
    public static func merged(
        stored: [UUID: SSHJumpHostSecret], typed: [UUID: SSHJumpHostSecret], keeping: Set<UUID>
    ) -> [UUID: SSHJumpHostSecret] {
        var merged: [UUID: SSHJumpHostSecret] = [:]
        for id in keeping {
            var secret = stored[id] ?? SSHJumpHostSecret()
            if let password = typed[id]?.password { secret.password = password }
            if let passphrase = typed[id]?.keyPassphrase { secret.keyPassphrase = passphrase }
            if secret.password != nil || secret.keyPassphrase != nil { merged[id] = secret }
        }
        return merged
    }

    /// `stored` without the passwords of the jump hosts that are another
    /// server or user in `now` than they were in `before`.
    public static func ofUnchangedServers(
        _ stored: [UUID: SSHJumpHostSecret], before: [SSHJumpHostProfile], now: [SSHJumpHostProfile]
    ) -> [UUID: SSHJumpHostSecret] {
        var kept = stored
        for host in now {
            guard let old = before.first(where: { $0.id == host.id }), !host.isSameServer(as: old) else { continue }
            kept[host.id]?.password = nil
        }
        return kept
    }

    /// The secrets in Keychain text `encode` wrote; empty for nil or for
    /// text it cannot read.
    public static func decode(_ text: String?) -> [UUID: SSHJumpHostSecret] {
        guard let text,
              let keyed = try? JSONDecoder().decode([String: SSHJumpHostSecret].self, from: Data(text.utf8))
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: keyed.compactMap { key, value in
            UUID(uuidString: key).map { ($0, value) }
        })
    }
}

extension ConnectionProfile: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "connection_profile"

    /// A version that does not know linked connections reads only the SSH
    /// host and user, and a store can go back to one. Both columns therefore
    /// hold values that name no server: `.invalid` never resolves (RFC 6761).
    private static let placeholder = "needs-newer-berrydb"
    private static let placeholderHost = placeholder + ".invalid"

    /// A profile as its columns, coded the way GRDB codes any record.
    private struct StoredColumns: Codable, FetchableRecord, EncodableRecord {
        var profile: ConnectionProfile

        init(_ profile: ConnectionProfile) { self.profile = profile }
        init(from decoder: any Decoder) throws { profile = try ConnectionProfile(from: decoder) }
        func encode(to encoder: any Encoder) throws { try profile.encode(to: encoder) }
    }

    public init(row: Row) throws {
        self = try StoredColumns(row: row).profile
        guard sshConfigHost != nil else { return }
        if sshHost == Self.placeholderHost {
            sshHost = nil
        } else if let typed = sshHost, typed.hasSuffix("." + Self.placeholderHost) {
            sshHost = String(typed.dropLast(Self.placeholderHost.count + 1))
        }
        if sshUsername == Self.placeholder { sshUsername = nil }
    }

    public func encode(to container: inout PersistenceContainer) throws {
        var stored = StoredColumns(self)
        if sshEnabled, sshConfigHost != nil {
            stored.profile.sshHost = sshHost.map { "\($0).\(Self.placeholderHost)" } ?? Self.placeholderHost
            stored.profile.sshUsername = sshUsername ?? Self.placeholder
        }
        try stored.encode(to: &container)
    }
}
