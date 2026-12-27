import Foundation
import os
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
        /// The passwords and key passphrases of all the profile's SSH jump
        /// hosts, in one item, so deleting or duplicating the profile,
        /// which go through every kind, cover them.
        case sshJumpHosts = "sshjump"
    }

    private static let log = Logger(subsystem: "dev.berrydb", category: "keychain")

    /// Logs a failed Keychain call with its status. Only the status and the
    /// service name (private) are logged, never the secret.
    private static func logFailure(_ operation: String, service: String, error: Error) {
        if let error = error as? KeychainBackendError {
            log.error("Keychain \(operation, privacy: .public) of \(service, privacy: .private) failed, status \(error.status, privacy: .public)")
        } else {
            log.error("Keychain \(operation, privacy: .public) of \(service, privacy: .private) failed with a non-keychain error")
        }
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
        // `readData` has already logged the failure.
        guard let data = try? readData(service: service(kind, profileID)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stores raw bytes under `service` (and `account`, when given). `account`
    /// is nil for every existing password item; only the MCP keys set it.
    @discardableResult
    static func saveData(_ data: Data, service: String, account: String? = nil) -> Bool {
        do {
            try MigratingKeychain.standard.write(data, to: KeychainItem(service: service, account: account))
            return true
        } catch {
            logFailure("save", service: service, error: error)
            return false
        }
    }

    /// Reads raw bytes stored under `service` (and `account`, when given).
    /// Returns nil only when no item is stored; any other outcome throws
    /// `ReadFailure`, so a caller can tell "nothing stored yet" apart from
    /// "the Keychain refused to answer".
    static func readData(service: String, account: String? = nil) throws -> Data? {
        do {
            return try MigratingKeychain.standard.read(KeychainItem(service: service, account: account))
        } catch let error as KeychainBackendError {
            logFailure("read", service: service, error: error)
            throw ReadFailure.unexpectedStatus(error.status)
        }
    }

    /// Moves the secrets saved for `profileIDs`, and the license token, out of
    /// the login keychain, where earlier versions stored them. Does nothing
    /// once it is done.
    public static func moveFromLoginKeychain(profileIDs: [UUID]) {
        let secrets = profileIDs.flatMap { id in
            SecretKind.allCases.map { KeychainItem(service: service($0, id)) }
        }
        MigratingKeychain.standard.moveOnce(secrets + [.licenseToken])
    }

    /// Has the next `moveFromLoginKeychain` look again, before connections of
    /// an earlier version are imported: their secrets are still there.
    public static func forgetMoveFromLoginKeychain() { MigratingKeychain.standard.forgetMove() }

    /// Deleting a profile must also delete its secrets — no orphaned entries.
    /// False when one of `kinds` could not be removed.
    @discardableResult
    public static func deleteSecrets(_ kinds: [SecretKind] = SecretKind.allCases, profileID: UUID) -> Bool {
        var isGone = true
        for kind in kinds {
            let service = service(kind, profileID)
            do {
                try MigratingKeychain.standard.delete(KeychainItem(service: service))
            } catch {
                logFailure("delete", service: service, error: error)
                isGone = false
            }
        }
        return isGone
    }
}

/// Secrets captured by the connection sheet, handed to the single Keychain
/// write point. Empty fields mean "keep stored".
public struct ConnectionSecrets: Sendable {
    public var dbPassword: String?
    public var sshPassword: String?
    public var sshPassphrase: String?
    public var elasticsearchAPIKey: String?
    /// The whole `sshJumpHosts` item to store, already merged with what was
    /// stored, since it holds the secrets of every jump host.
    public var sshJumpHosts: String?

    public init(
        dbPassword: String? = nil, sshPassword: String? = nil, sshPassphrase: String? = nil,
        elasticsearchAPIKey: String? = nil, sshJumpHosts: String? = nil
    ) {
        self.dbPassword = dbPassword
        self.sshPassword = sshPassword
        self.sshPassphrase = sshPassphrase
        self.elasticsearchAPIKey = elasticsearchAPIKey
        self.sshJumpHosts = sshJumpHosts
    }
}
