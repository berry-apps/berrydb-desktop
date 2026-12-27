import BerryDriverKit
import BerryTunnel
import Foundation

/// What a person is asked about the host key of an SSH server.
public struct SSHHostKeyQuestion: Hashable, Identifiable, Sendable {
    public let host: String
    public let port: Int
    public let fingerprint: String
    /// The key's type, as `ssh-keygen` names it, for a server seen for the
    /// first time.
    public let keyType: String?
    /// The fingerprint of the key trusted until now, for a changed key.
    public let trusted: String?
    /// The type and fingerprint of a key of another type that the person's
    /// own `known_hosts` lists for a server seen for the first time.
    public let listed: String?

    /// Nil for an error that is no question about a host key. A revoked key
    /// is none: it is refused.
    public init?(error: any Error) {
        switch error as? DriverError {
        case let .sshHostKeyUnknown(host, port, keyType, fingerprint, listed):
            (self.host, self.port, self.fingerprint, self.keyType, trusted) = (host, port, fingerprint, keyType, nil)
            self.listed = listed
        case let .sshHostKeyChanged(host, port, stored, presented):
            (self.host, self.port, fingerprint, keyType, trusted) = (host, port, presented, nil, stored)
            listed = nil
        default:
            return nil
        }
    }

    public var id: Self { self }
    /// For the person to read. An address can come from the SSH config file.
    public var server: String { SSHSecretNeeded.shown("\(host):\(port)") }
}

/// UI-facing entry point for the SSH servers the person trusts. `store` nil
/// is the app's own.
public enum SSHTrust {
    /// Pins the key of `question`, which the person agreed to. A key that was
    /// pinned after the question was asked stays, and the next connect asks
    /// about that one. Returns why the key could not be saved.
    @discardableResult
    public static func trust(_ question: SSHHostKeyQuestion, in store: KnownHostsStore? = nil) -> DriverError? {
        (store ?? .standard()).trust(
            host: question.host, port: question.port, fingerprint: question.fingerprint, replacing: question.trusted)
    }

    /// Allows `algorithms`, outdated ones the system ssh offers only when
    /// told to, for the SSH server at `host:port` alone, after the user
    /// agreed. Names outside the store's fixed list are ignored. Returns why
    /// they could not be saved.
    public static func allowLegacyAlgorithms(_ algorithms: [String], host: String, port: Int) -> DriverError? {
        KnownHostsStore.standard().allowLegacyAlgorithms(algorithms, host: host, port: port)
    }

    /// The outdated algorithms allowed for `host:port`, empty when none is.
    public static func legacyAlgorithms(host: String, port: Int) -> [String] {
        KnownHostsStore.standard().legacyAlgorithms(host: host, port: port)
    }

    /// Withdraws the outdated algorithms allowed for `host:port`; the next
    /// connection that needs one asks again. Returns why they are still allowed.
    public static func revokeLegacyAlgorithms(host: String, port: Int) -> DriverError? {
        KnownHostsStore.standard().revokeLegacyAlgorithms(host: host, port: port)
    }
}
