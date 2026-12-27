import BerryDriverKit
import Crypto
import Darwin
import Foundation
import NIOConcurrencyHelpers
import Security
import _CryptoExtras

/// The ssh-agent protocol, served by this process to the system ssh, so a
/// decrypted private key never leaves it: ssh asks for each signature over
/// a Unix socket and gets only the signature back. Nothing else in the
/// protocol is offered: no keys can be added, listed beyond the one key of
/// the route's server, locked or removed.
///
/// Message numbers, signature flags and framing: draft-ietf-sshm-ssh-agent
/// (https://datatracker.ietf.org/doc/html/draft-ietf-sshm-ssh-agent), and
/// PROTOCOL.agent of OpenSSH 10.6p1
/// (https://github.com/openssh/openssh-portable/blob/V_10_6_P1/PROTOCOL.agent)
/// for `session-bind@openssh.com`.
enum SSHAgentMessage {
    static let failure: UInt8 = 5
    static let success: UInt8 = 6
    static let requestIdentities: UInt8 = 11
    static let identitiesAnswer: UInt8 = 12
    static let signRequest: UInt8 = 13
    static let signResponse: UInt8 = 14
    static let `extension`: UInt8 = 27
    static let extensionFailure: UInt8 = 28
}

/// Splits what arrives on an agent connection into messages: each is a
/// uint32 length, most significant byte first, then that many bytes.
struct SSHAgentFrames {
    struct Malformed: Error {}

    /// OpenSSH's own agent refuses a message longer than this
    /// (`AGENT_MAX_LEN` in ssh-agent.c of OpenSSH 10.6p1). The largest
    /// message ssh sends is a sign request: a key blob and a userauth
    /// request of a few kilobytes.
    static let maximumLength = 256 * 1024

    private var buffer: [UInt8] = []

    static func frame(_ payload: [UInt8]) -> [UInt8] {
        SSHWire.uint32(payload.count) + payload
    }

    mutating func append(_ bytes: [UInt8]) {
        buffer += bytes
    }

    /// The next complete message, nil until all of it has arrived. A length
    /// of zero or over the limit throws as soon as the length is read.
    mutating func next() throws -> [UInt8]? {
        guard buffer.count >= 4 else { return nil }
        let length = buffer[0..<4].reduce(0) { $0 << 8 | Int($1) }
        guard (1...Self.maximumLength).contains(length) else { throw Malformed() }
        guard buffer.count >= 4 + length else { return nil }
        let message = Array(buffer[4..<(4 + length)])
        buffer.removeFirst(4 + length)
        return message
    }
}

/// Reads the encodings of RFC 4251 section 5 from a message. Every read
/// checks the length against what remains and returns nil past the end.
struct AgentReader {
    let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { offset == bytes.count }

    mutating func byte() -> UInt8? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint32() -> UInt32? {
        guard bytes.count - offset >= 4 else { return nil }
        defer { offset += 4 }
        return bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func uint64() -> UInt64? {
        guard let high = uint32(), let low = uint32() else { return nil }
        return UInt64(high) << 32 | UInt64(low)
    }

    mutating func string() -> [UInt8]? {
        guard let length = uint32(), bytes.count - offset >= Int(length) else { return nil }
        defer { offset += Int(length) }
        return Array(bytes[offset..<(offset + Int(length))])
    }

    mutating func name() -> String? {
        guard let raw = string(), raw.count <= 256, !raw.contains(0) else { return nil }
        return String(bytes: raw, encoding: .utf8)
    }

    /// A non-negative `mpint` as its magnitude without leading zero bytes.
    mutating func mpint() -> [UInt8]? {
        guard let raw = string(), raw.first.map({ $0 & 0x80 == 0 }) ?? true else { return nil }
        return Array(raw.drop { $0 == 0 })
    }
}

// MARK: - Signing

/// Signs with a decoded private key in this process, through CryptoKit
/// and `_CryptoExtras`, in the signature encodings of SSH.
enum SSHAgentSigner {
    /// `SSH_AGENT_RSA_SHA2_256` and `SSH_AGENT_RSA_SHA2_512`
    /// (draft-ietf-sshm-ssh-agent, "Signature flags").
    static let rsaSHA256: UInt32 = 2
    static let rsaSHA512: UInt32 = 4

    /// The signature algorithm a request with `flags` asks for. RSA signs
    /// with SHA-256 or SHA-512 when a flag says so (RFC 8332 section 3.1),
    /// and with SHA-1 (`ssh-rsa`, RFC 4253 section 6.6) when none does,
    /// which is what ssh asks for from a server that sends no
    /// `server-sig-algs`. `SSHAgentSession` signs with SHA-1 only for a
    /// server allowed SHA-1 sign-in (`SSHAgentHop.allowsSHA1SignIn`). No
    /// other key type takes flags. nil for anything else, two hash flags at
    /// once included.
    static func algorithm(for key: SSHPrivateKey, flags: UInt32) -> String? {
        algorithm(keyType: key.keyType, flags: flags)
    }

    static func algorithm(keyType: String, flags: UInt32) -> String? {
        switch keyType {
        case "ssh-rsa":
            switch flags {
            case 0: return "ssh-rsa"
            case rsaSHA256: return "rsa-sha2-256"
            case rsaSHA512: return "rsa-sha2-512"
            default: return nil
            }
        default:
            return flags == 0 ? keyType : nil
        }
    }

    struct Refused: Error {}

    /// The signature blob: string algorithm, string signature.
    static func signature(of data: [UInt8], with key: SSHPrivateKey, flags: UInt32) throws -> [UInt8] {
        guard let algorithm = algorithm(for: key, flags: flags) else { throw Refused() }
        let signature: [UInt8]
        switch key.material {
        case .ed25519(let seed, _):
            // RFC 8709 section 6: the 64-byte signature of RFC 8032.
            let signing = try seed.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
            signature = Array(try signing.signature(for: data))
        case .ecdsa(let curve, let scalar, _):
            // RFC 5656 section 3.1.2: mpint r and mpint s, over the hash
            // the curve's size names (section 6.2.1), which is the one each
            // CryptoKit curve hashes with.
            let raw: Data = try scalar.withUnsafeBytes { scalar in
                switch curve {
                case .p256: return try P256.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation
                case .p384: return try P384.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation
                case .p521: return try P521.Signing.PrivateKey(rawRepresentation: scalar).signature(for: data).rawRepresentation
                }
            }
            let half = raw.count / 2
            signature = SSHWire.mpint(Array(raw.prefix(half))) + SSHWire.mpint(Array(raw.suffix(half)))
        case .rsa(let rsa):
            // PKCS #1 v1.5, as long as the modulus (RFC 8332 section 3).
            let signing = try rsa.privateExponent.withUnsafeBytes { d in
                try rsa.prime1.withUnsafeBytes { p in
                    try rsa.prime2.withUnsafeBytes { q in
                        try _RSA.Signing.PrivateKey(n: rsa.modulus, e: rsa.publicExponent, d: d, p: p, q: q)
                    }
                }
            }
            let signed: _RSA.Signing.RSASignature
            switch flags {
            case rsaSHA512: signed = try signing.signature(for: SHA512.hash(data: data), padding: .insecurePKCS1v1_5)
            case rsaSHA256: signed = try signing.signature(for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5)
            default: signed = try signing.signature(for: Insecure.SHA1.hash(data: data), padding: .insecurePKCS1v1_5)
            }
            signature = Array(signed.rawRepresentation)
        }
        return SSHWire.string(Array(algorithm.utf8)) + SSHWire.string(signature)
    }
}

// MARK: - Host key signatures

/// Verifies a server's host key signature, as ssh passes it on in
/// `session-bind@openssh.com`: the signature the server made over the
/// exchange hash of the first key exchange, which is the session
/// identifier (RFC 4253 section 7.2 and 8).
enum SSHHostKeySignature {
    /// The plain public key of `hostKey`, which is either a plain key or a
    /// certificate (PROTOCOL.certkeys of OpenSSH 10.0p1; OpenSSH 10.6p1
    /// documents the format in draft-miller-ssh-cert instead). A certificate
    /// carries the plain key's own fields after its nonce, and that key
    /// signs the exchange; the certificate's other fields and its
    /// authority's signature are not read, since what is trusted is the
    /// plain key pinned for the server, as ssh itself does when no
    /// certificate authority is configured for the host. nil for a key type
    /// that is not one of these.
    static func plainKey(of hostKey: [UInt8]) -> [UInt8]? {
        var reader = AgentReader(hostKey)
        guard let type = reader.name() else { return nil }
        let suffix = "-cert-v01@openssh.com"
        let plainType = type.hasSuffix(suffix) ? String(type.dropLast(suffix.count)) : type
        if type != plainType { guard reader.string() != nil else { return nil } }
        var key = SSHWire.string(Array(plainType.utf8))
        switch plainType {
        case "ssh-ed25519":
            guard let point = reader.string(), point.count == 32 else { return nil }
            key += SSHWire.string(point)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard let curve = reader.name(), "ecdsa-sha2-" + curve == plainType, let point = reader.string() else {
                return nil
            }
            key += SSHWire.string(Array(curve.utf8)) + SSHWire.string(point)
        case "ssh-rsa":
            guard let exponent = reader.mpint(), let modulus = reader.mpint() else { return nil }
            key += SSHWire.mpint(exponent) + SSHWire.mpint(modulus)
        default:
            return nil
        }
        // A plain key ends here; a certificate goes on.
        guard type != plainType || reader.isAtEnd else { return nil }
        return key
    }

    /// Whether `signature`, a blob of string algorithm and string
    /// signature, is `hostKey`'s over `data`.
    static func isValid(_ signature: [UInt8], of data: [UInt8], by hostKey: [UInt8]) -> Bool {
        guard let plain = plainKey(of: hostKey) else { return false }
        var key = AgentReader(plain)
        var blob = AgentReader(signature)
        guard let type = key.name(), let algorithm = blob.name(), let raw = blob.string(), blob.isAtEnd else {
            return false
        }
        let message = Data(data)
        switch type {
        case "ssh-ed25519":
            guard algorithm == type, let point = key.string(),
                  let verifying = try? Curve25519.Signing.PublicKey(rawRepresentation: point)
            else { return false }
            return raw.count == 64 && verifying.isValidSignature(raw, for: message)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard algorithm == type, key.name() != nil, let point = key.string() else { return false }
            var inner = AgentReader(raw)
            guard let r = inner.mpint(), let s = inner.mpint(), inner.isAtEnd else { return false }
            func fixed(_ length: Int) -> Data? {
                guard r.count <= length, s.count <= length else { return nil }
                return Data([UInt8](repeating: 0, count: length - r.count) + r
                    + [UInt8](repeating: 0, count: length - s.count) + s)
            }
            switch type {
            case "ecdsa-sha2-nistp256":
                guard let verifying = try? P256.Signing.PublicKey(x963Representation: point), let rs = fixed(32),
                      let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: rs)
                else { return false }
                return verifying.isValidSignature(parsed, for: message)
            case "ecdsa-sha2-nistp384":
                guard let verifying = try? P384.Signing.PublicKey(x963Representation: point), let rs = fixed(48),
                      let parsed = try? P384.Signing.ECDSASignature(rawRepresentation: rs)
                else { return false }
                return verifying.isValidSignature(parsed, for: message)
            default:
                guard let verifying = try? P521.Signing.PublicKey(x963Representation: point), let rs = fixed(66),
                      let parsed = try? P521.Signing.ECDSASignature(rawRepresentation: rs)
                else { return false }
                return verifying.isValidSignature(parsed, for: message)
            }
        case "ssh-rsa":
            guard let exponent = key.mpint(), let modulus = key.mpint(), let top = modulus.first,
                  // OpenSSH 10.6p1 refuses RSA keys under 1024 bits
                  // (`sshkey_check_rsa_length()` in sshkey.c) and a modulus
                  // over 16384 bits (`SSHBUF_MAX_BIGNUM`, applied by
                  // `sshbuf_get_bignum2_bytes_direct()` in
                  // sshbuf-getput-basic.c).
                  (1024...16384).contains((modulus.count - 1) * 8 + (8 - top.leadingZeroBitCount)),
                  raw.count <= modulus.count,
                  let verifying = try? _RSA.Signing.PublicKey(n: modulus, e: exponent)
            else { return false }
            // OpenSSH pads a signature shorter than the modulus with leading
            // zeros before checking it (`ssh_rsa_verify()` in ssh-rsa.c of
            // OpenSSH 10.6p1).
            let parsed = _RSA.Signing.RSASignature(
                rawRepresentation: Data([UInt8](repeating: 0, count: modulus.count - raw.count) + raw))
            switch algorithm {
            case "rsa-sha2-512":
                return verifying.isValidSignature(parsed, for: SHA512.hash(data: message), padding: .insecurePKCS1v1_5)
            case "rsa-sha2-256":
                return verifying.isValidSignature(parsed, for: SHA256.hash(data: message), padding: .insecurePKCS1v1_5)
            case "ssh-rsa":
                return verifying.isValidSignature(
                    parsed, for: Insecure.SHA1.hash(data: message), padding: .insecurePKCS1v1_5)
            default:
                return false
            }
        default:
            return false
        }
    }
}

// MARK: - Session

/// The server of the route one agent socket serves: the user ssh signs in
/// as there, the key it signs in with, whether it may sign in with a SHA-1
/// RSA signature, and whether a host key is the one pinned for that server.
struct SSHAgentHop: Sendable {
    let username: String
    let identity: SSHIdentity
    /// Whether the user allowed SHA-1 `ssh-rsa` sign-in for this server
    /// (`SSHLegacyAlgorithm.rsaSHA1SignIn`). ssh asks for such a signature
    /// only when the configuration lists `ssh-rsa` for the server; the
    /// agent refuses one without the consent all the same, so a
    /// configuration that listed it by mistake still signs nothing with
    /// SHA-1.
    let allowsSHA1SignIn: Bool
    /// Told how the person's agent answered, where it holds the key.
    let outcome: SSHAgentOutcome
    /// Called with the plain host key ssh reports in `session-bind`.
    let trustsHostKey: @Sendable (SSHHostPublicKey) -> Bool

    init(
        username: String, identity: SSHIdentity, allowsSHA1SignIn: Bool = false,
        outcome: SSHAgentOutcome = SSHAgentOutcome(), trustsHostKey: @escaping @Sendable (SSHHostPublicKey) -> Bool
    ) {
        self.username = username
        self.identity = identity
        self.allowsSHA1SignIn = allowsSHA1SignIn
        self.outcome = outcome
        self.trustsHostKey = trustsHostKey
    }

    init(
        username: String, key: SSHPrivateKey, allowsSHA1SignIn: Bool = false,
        trustsHostKey: @escaping @Sendable (SSHHostPublicKey) -> Bool
    ) {
        self.init(
            username: username, identity: SSHIdentity(signer: .file(key)), allowsSHA1SignIn: allowsSHA1SignIn,
            trustsHostKey: trustsHostKey)
    }
}

/// One agent connection, from bytes in to bytes out, with no socket. It
/// signs only after a verified `session-bind@openssh.com`, and only a
/// userauth request of that session for this hop's user and key; anything
/// else gets a failure. A failed bind fails every later request.
final class SSHAgentSession {
    private let hop: SSHAgentHop
    private let keyBlob: [UInt8]
    private var bound: (hostKey: [UInt8], session: [UInt8])?
    private var bindFailed = false
    /// Becomes readable when the server closes, which ends a wait for the
    /// person's agent.
    private let interrupt: Int32

    init(hop: SSHAgentHop, interrupt: Int32 = -1) {
        self.hop = hop
        self.interrupt = interrupt
        self.keyBlob = hop.identity.publicKeyBlob
    }

    /// The reply to `message`, a message type and its contents.
    func response(to message: [UInt8]) -> [UInt8] {
        var reader = AgentReader(message)
        switch reader.byte() {
        case SSHAgentMessage.requestIdentities where reader.isAtEnd:
            // The public key only: one key, with an empty comment.
            return [SSHAgentMessage.identitiesAnswer] + SSHWire.uint32(1) + SSHWire.string(keyBlob) + SSHWire.string([])
        case SSHAgentMessage.signRequest:
            return sign(&reader) ?? [SSHAgentMessage.failure]
        case SSHAgentMessage.extension:
            guard let name = reader.name() else { return [SSHAgentMessage.failure] }
            guard name == "session-bind@openssh.com" else { return [SSHAgentMessage.extensionFailure] }
            let accepted = bind(&reader)
            if !accepted {
                bindFailed = true
                tunnelTrace("ssh agent: refused a session-bind")
            }
            return [accepted ? SSHAgentMessage.success : SSHAgentMessage.failure]
        default:
            return [SSHAgentMessage.failure]
        }
    }

    /// `session-bind@openssh.com`: string host key, string session
    /// identifier, string signature, boolean is_forwarding (PROTOCOL.agent
    /// of OpenSSH 10.6p1). Accepted once per connection, for sign-in only,
    /// when the signature verifies and the host key is the server's.
    private func bind(_ reader: inout AgentReader) -> Bool {
        guard bound == nil, !bindFailed,
              let hostKey = reader.string(), let session = reader.string(), let signature = reader.string(),
              let forwarding = reader.byte(), reader.isAtEnd,
              // ssh binds for forwarding only when it forwards the agent,
              // which the configuration turns off (`ForwardAgent no`).
              forwarding == 0,
              !session.isEmpty, session.count <= 64,
              SSHHostKeySignature.isValid(signature, of: session, by: hostKey),
              let plain = SSHHostKeySignature.plainKey(of: hostKey).flatMap({ SSHHostPublicKey(wireBlob: Data($0)) }),
              hop.trustsHostKey(plain)
        else { return false }
        bound = (hostKey, session)
        return true
    }

    /// SSH_AGENTC_SIGN_REQUEST: string key blob, string data, uint32 flags.
    private func sign(_ reader: inout AgentReader) -> [UInt8]? {
        guard let bound, !bindFailed,
              let blob = reader.string(), let data = reader.string(), let flags = reader.uint32(), reader.isAtEnd,
              blob == keyBlob,
              let algorithm = SSHAgentSigner.algorithm(keyType: hop.identity.keyType, flags: flags),
              algorithm != "ssh-rsa" || (hop.allowsSHA1SignIn && hop.identity.canSignWithSHA1),
              let method = userauthMethod(of: data, algorithm: algorithm, bound: bound),
              let signature = signed(data, flags: flags, algorithm: algorithm)
        else {
            tunnelTrace("ssh agent: refused a sign request")
            return nil
        }
        tunnelTrace("ssh agent: signed a \(method) request with \(algorithm)")
        return [SSHAgentMessage.signResponse] + SSHWire.string(signature)
    }

    private func signed(_ data: [UInt8], flags: UInt32, algorithm: String) -> [UInt8]? {
        let sign = { [identity = hop.identity, interrupt] in
            try identity.signature(of: data, flags: flags, algorithm: algorithm, interrupt: interrupt)
        }
        guard hop.identity.isInAgent else { return try? sign() }
        return hop.outcome.recording(sign)
    }

    /// The method of `data` when it is the `SSH_MSG_USERAUTH_REQUEST` ssh
    /// signs to sign in with this hop's key (RFC 4252 section 7), nil
    /// otherwise: string session identifier, byte 50, string user name,
    /// string "ssh-connection", string method, boolean TRUE, string
    /// algorithm, string key blob. With a certificate the last two are the
    /// certificate's, though ssh asks for the signature with the plain key
    /// (`sign_and_send_pubkey()` in sshconnect2.c of OpenSSH 9.8p1 and
    /// 10.6p1), and a request that names the plain key itself, which ssh
    /// tries after a refused certificate, is not signed.
    /// The method is "publickey", or
    /// "publickey-hostbound-v00@openssh.com",
    /// which ssh prefers when the server offers it and which adds the
    /// server's host key (section 3.1 of PROTOCOL of OpenSSH 10.6p1, and
    /// `parse_userauth_request()` in its ssh-agent.c, which accepts the
    /// same two).
    private func userauthMethod(
        of data: [UInt8], algorithm: String, bound: (hostKey: [UInt8], session: [UInt8])
    ) -> String? {
        var reader = AgentReader(data)
        guard reader.string() == bound.session, reader.byte() == 50,
              reader.string() == Array(hop.username.utf8), reader.name() == "ssh-connection",
              let method = reader.name(), reader.byte() == 1,
              reader.name() == hop.identity.signInAlgorithm(algorithm), reader.string() == hop.identity.signInKey
        else { return nil }
        switch method {
        case "publickey":
            break
        case "publickey-hostbound-v00@openssh.com":
            guard reader.string() == bound.hostKey else { return nil }
        default:
            return nil
        }
        return reader.isAtEnd ? method : nil
    }
}

// MARK: - Peer check

/// The process at the other end of an agent connection must be Apple's
/// ssh, in the process group of the ssh processes of this connection. The
/// same is asked of whoever listens at ssh's control socket and at the
/// sockets of its forwards, before anything is sent there.
///
/// The peer is identified by its audit token (`LOCAL_PEERTOKEN` at level
/// `SOL_LOCAL`, <sys/un.h>), the same way `RelayPeerCheck` of
/// BerryMCPRelay identifies a berrydb-mcp helper: unlike a process ID, the
/// token names one process for good, since it carries the process ID's
/// generation. The process group is read from the token's process ID first,
/// and the token's code signature is checked after it
/// (`SecCodeCopyGuestWithAttributes` with `kSecGuestAttributeAudit`, then
/// `SecCodeCheckValidity`), which fails for a token whose process is gone;
/// so a process ID reused between the two reads does not pass.
///
/// The group is the stopped member the supervisor starts first: ssh and
/// the ssh it starts for each jump host (`ProxyJump`) are in it. The group
/// lives in the supervisor's own session, which it is started in
/// (`POSIX_SPAWN_SETSID`), and `setpgid()` joins only a group of the
/// caller's own session, so only the supervisor and the processes it
/// started can enter the group. Of those, only ssh passes the code
/// signature check.
struct SSHAgentPeerCheck: @unchecked Sendable {
    /// /usr/bin/ssh is a platform binary signed with this identifier
    /// (`codesign -dv /usr/bin/ssh` on macOS 27.3: "Identifier=com.apple.ssh").
    static let systemSSH = #"anchor apple and identifier "com.apple.ssh""#

    struct InvalidRequirement: Error {}

    /// An immutable Core Foundation object, created once and only read.
    private let requirement: SecRequirement
    private let processGroup: pid_t

    /// A check that admits no peer until `admitting(processGroup:)` names
    /// the group, so an invalid requirement fails before ssh starts.
    init(requirement text: String, processGroup: pid_t = 0) throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { throw InvalidRequirement() }
        self.requirement = requirement
        self.processGroup = processGroup
    }

    private init(requirement: SecRequirement, processGroup: pid_t) {
        self.requirement = requirement
        self.processGroup = processGroup
    }

    /// The same requirement, for peers in `processGroup`.
    func admitting(processGroup: pid_t) -> SSHAgentPeerCheck {
        SSHAgentPeerCheck(requirement: requirement, processGroup: processGroup)
    }

    enum Peer { case admitted, foreign, ended }

    func admits(_ descriptor: Int32) -> Bool { peer(of: descriptor) == .admitted }

    static let ended = DriverError.connectionFailed("SSH: the connection to the server has ended")

    /// Throws where ssh does not answer at `descriptor`, a connection to one
    /// of its sockets.
    func requireSSH(at descriptor: Int32) throws {
        switch peer(of: descriptor) {
        case .admitted: return
        case .ended: throw Self.ended
        case .foreign:
            throw DriverError.connectionFailed(
                "SSH: another program answers in place of ssh, so nothing was sent to it. Disconnect and connect again")
        }
    }

    /// Who is at the other end. `ended` is a process that is gone, which can
    /// happen between the connect and the check.
    func peer(of descriptor: Int32) -> Peer {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 else {
            return errno == ENOTCONN ? .ended : .foreign
        }
        let pid = audit_token_to_pid(token)
        guard processGroup > 1, Int(length) == MemoryLayout<audit_token_t>.size, pid > 0 else { return .foreign }
        let group = getpgid(pid)
        guard group == processGroup else { return group < 0 && errno == ESRCH ? .ended : .foreign }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        if SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code,
           SecCodeCheckValidity(code, [], requirement) == errSecSuccess { return .admitted }
        return getpgid(pid) < 0 && errno == ESRCH ? .ended : .foreign
    }
}

// MARK: - Server

/// Serves one agent socket for each server of a route. The app creates the
/// sockets unbound; the supervisor binds each in the connection folder,
/// named relative to it so the path fits in `sun_path` however deep the
/// folder is, listens and closes its copy, so only this process accepts.
///
/// One thread accepts on each socket and one serves each connection. A
/// connection is checked by `SSHAgentPeerCheck` before anything is read.
/// `close()` ends them all; the engine calls it once ssh has signed in, or
/// as soon as the connect fails. The supervisor binds the sockets before it
/// starts ssh, so nothing can connect before then.
///
/// `@unchecked Sendable`: the mutable state is behind `state`; a
/// connection's descriptor is closed only by its own thread, after `close`
/// has at most shut it down under the same lock, so no descriptor number
/// is used after it was closed and reused.
final class SSHAgentServer: @unchecked Sendable {
    /// The unbound sockets, in the order of the route.
    let descriptors: [Int32]
    private let hops: [SSHAgentHop]
    private let wake: (read: Int32, write: Int32)
    private let threads = DispatchGroup()
    private let state = NIOLockedValueBox(State())
    private let onClose: @Sendable () -> Void

    private struct State {
        var started = false
        var closed = false
        var connections: [Int32: Int32] = [:]
    }

    /// ssh opens one connection to sign in; a few more cover a jump host's
    /// ssh retrying, and nothing beyond that is served.
    static let connectionsPerSocket = 4
    /// How long a connection may stay silent. ssh asks for the signature
    /// within a sign-in that `ConnectTimeout` and the readiness timeout
    /// already bound.
    static let idleTimeout: Int32 = 60_000

    /// `onClose` is called once, when `close` has ended every thread.
    init(hops: [SSHAgentHop], onClose: @escaping @Sendable () -> Void = {}) throws {
        var descriptors: [Int32] = []
        func fail(_ call: String) -> DriverError {
            let code = errno
            for descriptor in descriptors { Darwin.close(descriptor) }
            return DriverError.connectionFailed("SSH: \(call) failed for the agent socket: \(String(cString: strerror(code)))")
        }
        for _ in hops {
            let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
            guard descriptor >= 0 else { throw fail("socket") }
            descriptors.append(descriptor)
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { throw fail("fcntl") }
        }
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { throw fail("pipe") }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        self.descriptors = descriptors
        self.hops = hops
        self.wake = (ends[0], ends[1])
        self.onClose = onClose
    }

    /// Starts accepting, once the supervisor has bound the sockets. It may
    /// run on another thread than `close`: the accept threads are counted
    /// under the same lock that `close` marks the server closed under, so
    /// `close` either waits for them or keeps them from starting and
    /// closes the sockets itself.
    func start(peerCheck: SSHAgentPeerCheck) {
        let starting = state.withLockedValue { state -> Bool in
            guard !state.started && !state.closed else { return false }
            state.started = true
            for _ in descriptors { threads.enter() }
            return true
        }
        guard starting else { return }
        for (index, descriptor) in descriptors.enumerated() {
            let thread = Thread { [self] in
                accept(on: descriptor, hop: hops[index], peerCheck: peerCheck)
                threads.leave()
            }
            thread.name = "berrydb-ssh-agent accept"
            thread.start()
        }
    }

    /// Ends every connection and stops listening, and returns once every
    /// thread has, so no signature is made after it returns. Safe to call
    /// more than once and before `start`.
    func close() {
        let first = state.withLockedValue { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            for descriptor in state.connections.keys { shutdown(descriptor, SHUT_RDWR) }
            return true
        }
        guard first else { return }
        var byte: UInt8 = 0
        _ = Darwin.write(wake.write, &byte, 1)
        threads.wait()
        let started = state.withLockedValue { $0.started }
        // An accept thread closes its own socket; one never started is
        // closed here.
        if !started { for descriptor in descriptors { Darwin.close(descriptor) } }
        Darwin.close(wake.read)
        Darwin.close(wake.write)
        onClose()
    }

    deinit {
        close()
    }

    /// Waits for `descriptor` to be readable or for `close`. False on
    /// close, timeout or error.
    private func waitReadable(_ descriptor: Int32, timeout: Int32) -> Bool {
        var fds = [pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0)]
        while true {
            let ready = poll(&fds, 2, timeout)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0, fds[1].revents == 0, !state.withLockedValue({ $0.closed }) else { return false }
            return fds[0].revents != 0
        }
    }

    private func accept(on listener: Int32, hop: SSHAgentHop, peerCheck: SSHAgentPeerCheck) {
        defer { Darwin.close(listener) }
        let flags = fcntl(listener, F_GETFL)
        guard flags >= 0, fcntl(listener, F_SETFL, flags | O_NONBLOCK) == 0 else { return }
        while waitReadable(listener, timeout: -1) {
            let connection = Darwin.accept(listener, nil, nil)
            guard connection >= 0 else {
                if errno == EAGAIN || errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            let connectionFlags = fcntl(connection, F_GETFL)
            if connectionFlags >= 0 { _ = fcntl(connection, F_SETFL, connectionFlags & ~O_NONBLOCK) }
            // A client that closed before the accept leaves a socket that
            // refuses SO_NOSIGPIPE with EINVAL (observed on macOS 27.3), and
            // a reply written to it would raise SIGPIPE and end the app. The
            // peer check refuses that socket as well, since LOCAL_PEERTOKEN
            // fails on it with ENOTCONN, but the agent does not rely on it.
            var on: Int32 = 1
            guard setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(connection)
                continue
            }
            var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
            let admitted = state.withLockedValue { state -> Bool in
                guard !state.closed, state.connections.values.filter({ $0 == listener }).count < Self.connectionsPerSocket
                else { return false }
                state.connections[connection] = listener
                return true
            }
            guard admitted else {
                Darwin.close(connection)
                continue
            }
            guard peerCheck.admits(connection) else {
                tunnelTrace("ssh agent: refused a connection from a process that is not this tunnel's ssh")
                finish(connection)
                continue
            }
            threads.enter()
            let thread = Thread { [self] in
                serve(connection, hop: hop)
                threads.leave()
            }
            thread.name = "berrydb-ssh-agent connection"
            thread.start()
        }
    }

    private func serve(_ connection: Int32, hop: SSHAgentHop) {
        defer { finish(connection) }
        let session = SSHAgentSession(hop: hop, interrupt: wake.read)
        var frames = SSHAgentFrames()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while waitReadable(connection, timeout: Self.idleTimeout) {
            let count = Darwin.read(connection, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            frames.append(Array(buffer[0..<count]))
            do {
                while let message = try frames.next() {
                    guard !state.withLockedValue({ $0.closed }) else { return }
                    let reply = SSHAgentFrames.frame(session.response(to: message))
                    guard writeAll(connection, reply) else { return }
                }
            } catch {
                return
            }
        }
    }

    private func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private func finish(_ connection: Int32) {
        state.withLockedValue { state in
            state.connections[connection] = nil
            Darwin.close(connection)
        }
    }
}
