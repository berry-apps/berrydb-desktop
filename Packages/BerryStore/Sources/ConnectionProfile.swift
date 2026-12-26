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
    /// The servers the tunnel passes through before `sshHost`, in the order
    /// it reaches them (`SSHConfig.jumpHosts`). Stored as JSON in one
    /// column; their secrets are in the Keychain under the profile, keyed
    /// by each host's `id` (`SSHJumpHostSecret`).
    public var sshJumpHosts: [SSHJumpHostProfile]

    public var createdAt: Date
 /// Whether executed statements are logged to query history.
    public var historyEnabled: Bool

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
        sshJumpHosts: [SSHJumpHostProfile] = [],
        createdAt: Date = Date(),
        historyEnabled: Bool = true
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
        self.sshJumpHosts = sshJumpHosts
        self.createdAt = createdAt
        self.historyEnabled = historyEnabled
    }

    public var driver: DriverID? { DriverID(rawValue: driverID) }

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

    /// Assemble the runtime config — secrets are passed separately from the
 /// Keychain, in RAM.
    public func makeConfig(
        password: String?,
        sshPassword: String? = nil,
        sshPassphrase: String? = nil,
        elasticsearchAPIKey: String? = nil,
        jumpHostSecrets: [UUID: SSHJumpHostSecret] = [:]
    ) -> ConnectionConfig {
        var ssh: SSHConfig?
        if sshEnabled, let sshHost, let sshUsername {
            ssh = SSHConfig(
                host: sshHost,
                port: sshPort ?? 22,
                username: sshUsername,
                password: sshPassword,
                privateKeyPath: sshKeyPath,
                keyPassphrase: sshPassphrase,
                jumpHosts: sshJumpHosts.map { jump in
                    SSHJumpHost(
                        host: jump.host, port: jump.port, username: jump.username,
                        password: jumpHostSecrets[jump.id]?.password, privateKeyPath: jump.keyPath,
                        keyPassphrase: jumpHostSecrets[jump.id]?.keyPassphrase)
                }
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
            return hosts.isEmpty ? nil : hosts
        }
        return ConnectionConfig(
            driver: driver ?? .sqlite,
            name: name,
            filePath: filePath,
            host: host,
            port: port,
            username: isDynamoDB ? nil : username,
            password: isDynamoDB ? nil : password,
            database: isDynamoDB ? nil : database,
            tlsMode: TLSMode(rawValue: tlsMode) ?? .prefer,
            caCertPath: tlsCACertPath,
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

    public init(
        id: UUID = UUID(), host: String, port: Int = 22, username: String, keyPath: String? = nil,
        keyBookmark: Data? = nil
    ) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.keyPath = keyPath
        self.keyBookmark = keyBookmark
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
}
