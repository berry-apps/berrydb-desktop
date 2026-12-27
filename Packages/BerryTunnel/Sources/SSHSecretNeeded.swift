import BerryDriverKit
import Foundation

/// A sign-in without a password or passphrase that is right. As with a new
/// host key, the tunnel fails with it, the caller asks the person and opens
/// the tunnel again with `SSHTypedSecrets`. No server and no timeout waits
/// while they type.
public struct SSHSecretNeeded: Error, LocalizedError, Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case password
        case passphrase(keyPath: String)
    }

    /// What a saved password is for that was not sent.
    public enum WithheldPassword: Sendable, Hashable {
        /// "user@host:port", another one than the SSH config file names now.
        case savedFor(String)
        case savedForUnknownServer
    }

    struct Place: Sendable, Hashable {
        let kind: Kind
        /// "user@host:port"
        let server: String
    }

    public let kind: Kind
    /// Whether one was tried: a passphrase that did not open the key, or a
    /// password the server refused.
    public let wasWrong: Bool
    /// The server as it is looked up. `shownServer` is the one to show.
    public internal(set) var server: String
    var message: String
    /// Whether the server had refused a key first. Without a wrong password
    /// that is one only tried because of its name (`SSHConfig.isUsualKey`).
    public internal(set) var followsKey = false
    /// Set where a password is saved, but not for this server.
    public internal(set) var withheldPassword: WithheldPassword?

    static func missingPassword(server: String) -> SSHSecretNeeded {
        SSHSecretNeeded(
            kind: .password, wasWrong: false, server: server, message: "SSH: missing password or private key")
    }

    public var id: Self { self }
    public var errorDescription: String? { DriverError.connectionFailed(message).errorDescription }
    public var shownServer: String { Self.shown(server) }
    var place: Place { Place(kind: kind, server: server) }

    /// The same after a try nobody asked for, which says why it stopped.
    var whileNobodyWasAsked: SSHSecretNeeded {
        guard !wasWrong, withheldPassword == nil else { return self }
        let secret = switch kind {
        case .password: "the password"
        case .passphrase(let keyPath): "the passphrase of \(keyPath)"
        }
        var needed = self
        needed.message = "SSH: signing in to \(shownServer) again needs \(secret), which is not saved"
        return needed
    }

    /// The same with what kept the saved password of `written` from being
    /// sent to the server of `ssh`, which is `written` with the values of the
    /// SSH config file.
    func explaining(_ written: SSHConfig, resolvedAs ssh: SSHConfig) -> SSHSecretNeeded {
        let address = Self.address(username: ssh.username, host: ssh.host, port: ssh.port)
        guard kind == .password, !wasWrong, server == address, written.password != nil, ssh.password == nil
        else { return self }
        var needed = self
        if let saved = written.passwordServer {
            needed.withheldPassword = .savedFor(saved)
            needed.message = "SSH: the saved password is for \(Self.shown(saved)), and the SSH config file now leads to "
                + "\(shownServer), so it was not sent"
        } else {
            needed.withheldPassword = .savedForUnknownServer
            needed.message = "SSH: it is not known which server the saved password is for, so it was not sent to "
                + shownServer
        }
        return needed
    }

    /// `text` with the characters that would hide or reorder it written as
    /// escapes, so that it cannot read as another server.
    public static func shown(_ text: String) -> String { SystemSSHConfig.shown(text) }

    /// How a server and the user on it are told apart, as in
    /// `SSHConfig.passwordServer`.
    public static func address(username: String, host: String, port: Int) -> String { "\(username)@\(host):\(port)" }
}

/// What the person gives to one sign-in: the passwords and passphrases they
/// typed, and the way to put more questions to them. It does not print the
/// secrets, and never holds an answer to a question of the server, which
/// counts once.
public struct SSHTypedSecrets: Sendable, CustomStringConvertible, CustomReflectable {
    private var secrets: [SSHSecretNeeded.Place: String] = [:]

    /// Puts what a server asks during the sign-in to the person. Without it
    /// nobody is there, and a server that asks cannot be signed in to.
    public var ask: SSHServerAsker?
    /// Runs once every server of the route has let the person in, so no
    /// question follows. What comes then is the database's.
    public var signedIn: (@Sendable () -> Void)?

    public init() {}

    public var isEmpty: Bool { secrets.isEmpty }

    public mutating func set(_ secret: String, for needed: SSHSecretNeeded) { secrets[needed.place] = secret }

    func secret(_ kind: SSHSecretNeeded.Kind, for server: String) -> String? {
        secrets[SSHSecretNeeded.Place(kind: kind, server: server)]
    }

    public var description: String { "\(secrets.count) typed secrets" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}
