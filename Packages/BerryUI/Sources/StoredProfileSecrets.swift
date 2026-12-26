import BerryCredentials
import BerryDriverKit
import BerryStore
import Foundation

/// Every Keychain secret a saved profile's connection can use: the
/// database password, the SSH host's password and key passphrase, the
/// Elasticsearch API key and the jump hosts' secrets. The SQL, data source
/// and key-value connect paths all read them here, so a tunnel signs in
/// the same way whichever driver runs behind it.
struct StoredProfileSecrets: Sendable {
    var password: String?
    var sshPassword: String?
    var sshPassphrase: String?
    var elasticsearchAPIKey: String?
    var jumpHostSecrets: [UUID: SSHJumpHostSecret] = [:]

    /// Reads one item of a profile, nil when none is stored.
    typealias Reader = @Sendable (KeychainService.SecretKind, UUID) -> String?

    static let keychain: Reader = { KeychainService.readPassword(kind: $0, profileID: $1) }

    /// Reads the profile's items. The Keychain can block or show an
    /// authorization prompt, so callers run this off the main actor.
    static func read(for profile: ConnectionProfile, using read: Reader = keychain) -> StoredProfileSecrets {
        StoredProfileSecrets(
            password: read(.database, profile.id),
            sshPassword: read(.ssh, profile.id),
            sshPassphrase: read(.sshPassphrase, profile.id),
            // `makeConfig` passes the key to Elasticsearch profiles only.
            elasticsearchAPIKey: profile.driver == .elasticsearch ? read(.elasticsearchAPIKey, profile.id) : nil,
            jumpHostSecrets: profile.sshJumpHosts.isEmpty
                ? [:] : SSHJumpHostSecret.decode(read(.sshJumpHosts, profile.id))
        )
    }

    /// `profile`'s runtime configuration with these secrets. `profile` is
    /// the one whose file paths were opened, which keeps the ID the secrets
    /// were read for.
    func config(for profile: ConnectionProfile) -> ConnectionConfig {
        profile.makeConfig(
            password: password,
            sshPassword: sshPassword,
            sshPassphrase: sshPassphrase,
            elasticsearchAPIKey: elasticsearchAPIKey,
            jumpHostSecrets: jumpHostSecrets
        )
    }
}
