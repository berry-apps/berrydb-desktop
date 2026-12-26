import Crypto
import Foundation

/// The person's own OpenSSH `known_hosts` file, which is read and never
/// written. The format is that of "SSH_KNOWN_HOSTS FILE FORMAT" in sshd(8).
public struct SSHUserKnownHosts: Sendable {
    enum Verdict: Equatable {
        /// The server is listed with this very key.
        case trusted
        /// The server is listed with another key of the same type.
        case changed(stored: String)
        /// This key is marked `@revoked` for the server.
        case revoked
        /// The server is listed, but only with keys of other types, as
        /// `ssh-keygen` names them. It can have this key as well, or another
        /// machine answers with a type that the file does not list.
        case otherType(listed: String)
        /// The file says nothing about this server.
        case unknown
    }

    private struct Line {
        let isRevoked: Bool
        let names: Substring
        let key: SSHHostPublicKey

        /// Nil for a comment, for `@cert-authority`, whose key signs host
        /// keys and is none itself, and for what is no line of this format.
        init?(_ text: Substring) {
            var fields = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
            isRevoked = fields.first == "@revoked"
            if isRevoked { fields.removeFirst() }
            guard fields.count >= 3, !fields[0].hasPrefix("#"), !fields[0].hasPrefix("@"),
                  let blob = Data(base64Encoded: String(fields[2])), let key = SSHHostPublicKey(wireBlob: blob),
                  key.algorithm == fields[1]
            else { return nil }
            names = fields[0]
            self.key = key
        }
    }

    private let lines: [Line]

    public init(text: String) { lines = text.split(whereSeparator: \.isNewline).compactMap(Line.init) }

    /// How many servers' keys the file holds.
    public var count: Int { lines.count }

    /// What the file says of the key with `fingerprint`, whose type is
    /// `keyType` as in `SSHHostPublicKey.typeName`.
    func verdict(host: String, port: Int, keyType: String, fingerprint: String) -> Verdict {
        if isRevoked(host: host, port: port, fingerprint: fingerprint) { return .revoked }
        let name = Self.name(host: host, port: port)
        let listed = lines.filter { !$0.isRevoked && Self.matches($0.names, name) }.map(\.key)
        if listed.contains(where: { $0.fingerprint == fingerprint }) { return .trusted }
        // A server has one key of each type.
        if let old = listed.first(where: { $0.typeName == keyType }) { return .changed(stored: old.fingerprint) }
        return listed.first.map { .otherType(listed: "\($0.typeName) \($0.fingerprint)") } ?? .unknown
    }

    /// Also when only the name without its port is listed, since a key that
    /// leaked is no safer on another port.
    func isRevoked(host: String, port: Int, fingerprint: String) -> Bool {
        let names = Set([Self.name(host: host, port: port), Self.name(host: host, port: 22)])
        return lines.contains { line in
            line.isRevoked && line.key.fingerprint == fingerprint && names.contains { Self.matches(line.names, $0) }
        }
    }

    /// As `put_host_port()` in misc.c of OpenSSH writes it.
    private static func name(host: String, port: Int) -> String {
        let host = host.lowercased()
        return port == 22 ? host : "[\(host)]:\(port)"
    }

    /// Whether the first field of a line covers `name`: one hashed name, or
    /// patterns of which one matches and none that matches is negated
    /// (`match_hostname()` in match.c of OpenSSH).
    private static func matches(_ field: Substring, _ name: String) -> Bool {
        if field.hasPrefix("|") { return matchesHash(field, name) }
        var isMatched = false
        for pattern in field.lowercased().split(separator: ",") {
            if pattern.hasPrefix("!") {
                if matches(pattern: Array(pattern.dropFirst().utf8), Array(name.utf8)) { return false }
            } else if matches(pattern: Array(pattern.utf8), Array(name.utf8)) {
                isMatched = true
            }
        }
        return isMatched
    }

    /// `|1|<base64 salt>|<base64 HMAC-SHA1 of the name under the salt>`
    /// (`host_hash()` in hostfile.c of OpenSSH).
    private static func matchesHash(_ field: Substring, _ name: String) -> Bool {
        let parts = field.split(separator: "|")
        guard parts.count == 3, parts[0] == "1", let salt = Data(base64Encoded: String(parts[1])),
              let hash = Data(base64Encoded: String(parts[2]))
        else { return false }
        return HMAC<Insecure.SHA1>.isValidAuthenticationCode(
            hash, authenticating: Data(name.utf8), using: SymmetricKey(data: salt))
    }

    /// `*` stands for any characters and `?` for one. Goes back to the last
    /// `*` only, so that a hostile pattern costs no more than the product of
    /// the lengths.
    static func matches(pattern: [UInt8], _ name: [UInt8]) -> Bool {
        var (p, n) = (0, 0)
        var star: (pattern: Int, name: Int)?
        while n < name.count {
            if p < pattern.count, pattern[p] == UInt8(ascii: "*") {
                star = (p, n)
                p += 1
            } else if p < pattern.count, pattern[p] == name[n] || pattern[p] == UInt8(ascii: "?") {
                p += 1
                n += 1
            } else if let last = star {
                star = (last.pattern, last.name + 1)
                p = last.pattern + 1
                n = last.name + 1
            } else {
                return false
            }
        }
        return pattern[p...].allSatisfy { $0 == UInt8(ascii: "*") }
    }
}
