import Foundation
import Security

/// The single point of Keychain access in the app.
/// Secrets are keyed by profile UUID, live only in RAM after reading, and are
/// never logged or persisted anywhere else.
public enum KeychainService {
    public enum SecretKind: String, CaseIterable, Sendable {
        case database = "db"
        case ssh = "ssh"
        case sshPassphrase = "sshpp"
        /// Elasticsearch API-key auth mode — a real second secret shape, not
        /// another `password`-reuse hack like Qdrant's API key.
        case elasticsearchAPIKey = "esapikey"
    }

    static func service(_ kind: SecretKind, _ profileID: UUID) -> String {
        "dev.berrydb.\(kind.rawValue).\(profileID.uuidString.lowercased())"
    }

    /// A Keychain read that neither found the item nor completed normally.
    /// Kept distinct from "not found" so a caller like `MCPAccessKeyStore`
    /// never treats a real failure (permission denied, locked item, …) as
    /// license to silently create a replacement.
    enum ReadFailure: Error, Equatable {
        case unexpectedStatus(OSStatus)
    }

    @discardableResult
    public static func savePassword(
        _ password: String,
        kind: SecretKind = .database,
        profileID: UUID
    ) -> Bool {
        saveData(Data(password.utf8), service: service(kind, profileID))
    }

    public static func readPassword(
        kind: SecretKind = .database,
        profileID: UUID
    ) -> String? {
        guard let data = try? readData(service: service(kind, profileID)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stores raw bytes under `service` (and `account`, when given). `account`
    /// is nil for every existing password item; only the MCP keys set it.
    @discardableResult
    static func saveData(_ data: Data, service: String, account: String? = nil) -> Bool {
        (try? MigratingKeychain.standard.write(data, to: KeychainItem(service: service, account: account))) != nil
    }

    /// Reads raw bytes stored under `service` (and `account`, when given).
    /// Returns nil only when no item is stored; any other outcome throws
    /// `ReadFailure`, so a caller can tell "nothing stored yet" apart from
    /// "the Keychain refused to answer".
    static func readData(service: String, account: String? = nil) throws -> Data? {
        do {
            return try MigratingKeychain.standard.read(KeychainItem(service: service, account: account))
        } catch let error as KeychainBackendError {
            throw ReadFailure.unexpectedStatus(error.status)
        }
    }

    /// Deleting a profile must also delete its secrets — no orphaned entries.
    public static func deleteSecrets(profileID: UUID) {
        for kind in SecretKind.allCases {
            try? MigratingKeychain.standard.delete(KeychainItem(service: service(kind, profileID)))
        }
    }
}

/// Secrets captured by the connection sheet, handed to the single Keychain
/// write point. Empty fields mean "keep stored".
public struct ConnectionSecrets: Sendable {
    public var dbPassword: String?
    public var sshPassword: String?
    public var sshPassphrase: String?
    public var elasticsearchAPIKey: String?

    public init(
        dbPassword: String? = nil, sshPassword: String? = nil, sshPassphrase: String? = nil,
        elasticsearchAPIKey: String? = nil
    ) {
        self.dbPassword = dbPassword
        self.sshPassword = sshPassword
        self.sshPassphrase = sshPassphrase
        self.elasticsearchAPIKey = elasticsearchAPIKey
    }
}
