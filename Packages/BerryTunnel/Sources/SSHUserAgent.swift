import BerryDriverKit
import Darwin
import Foundation
import NIOConcurrencyHelpers

/// The person's own ssh-agent: the one macOS starts for each login, or the
/// one an `IdentityAgent` setting names. BerryDB asks it for the list of its
/// keys and for signatures with the one key a connection signs in with, and
/// for nothing else: it adds, removes and locks no key.
///
/// The agent never meets ssh itself. ssh asks the agent BerryDB serves
/// (`SSHAgentSession`), which passes on only a sign-in request for the
/// connection's server, user and key.
public struct SSHUserAgent: Sendable, Equatable {
    public struct Key: Identifiable, Equatable, Sendable {
        /// What the key is called in the agent, with characters that would
        /// not be seen written as escapes.
        public let comment: String
        public let publicKey: SSHHostPublicKey

        public var fingerprint: String { publicKey.fingerprint }
        public var typeName: String { publicKey.typeName }
        public var id: String { fingerprint }

        /// Whether BerryDB signs in with it: Ed25519, ECDSA and RSA keys. A
        /// certificate or the key of a hardware security key is not one.
        public var isUsable: Bool { publicKey.isLoadableByOpenSSH }
    }

    /// Why the agent gave no list or no signature.
    public enum Problem: Error, Equatable, Sendable, LocalizedError {
        case noSocket
        case unreachable(path: String, reason: String)
        case noAnswer
        case refused
        case malformed
        /// Nobody waits for the answer any more.
        case interrupted

        public var errorDescription: String? {
            switch self {
            case .noSocket: "no SSH agent runs for this login: SSH_AUTH_SOCK is not set"
            case .unreachable(let path, let reason): "cannot reach the SSH agent at \(path): \(reason)"
            case .noAnswer:
                "the SSH agent did not answer in time. It may be waiting for you to agree or to touch a device"
            case .refused: "the SSH agent refused"
            case .malformed: "the SSH agent gave an answer that is not valid"
            case .interrupted: "the wait for the SSH agent was stopped"
            }
        }
    }

    public let socketPath: String

    public init(socketPath: String) { self.socketPath = socketPath }

    /// The agent of this login, nil when the environment names none.
    public static func standard(
        variables: [String: String] = ProcessInfo.processInfo.environment
    ) -> SSHUserAgent? {
        guard let path = variables["SSH_AUTH_SOCK"], !path.isEmpty else { return nil }
        return SSHUserAgent(socketPath: path)
    }

    /// The agent at `socket`, or the one of this login.
    static func named(_ socket: String?) throws -> SSHUserAgent {
        if let socket { return SSHUserAgent(socketPath: socket) }
        guard let agent = standard() else { throw Problem.noSocket }
        return agent
    }

    /// Whether something listens on the socket and this process may connect
    /// to it, which a sandboxed one may not.
    public func isReachable() -> Bool {
        guard let descriptor = try? Self.connection(to: socketPath) else { return false }
        Darwin.close(descriptor)
        return true
    }

    /// The keys the agent holds now. Blocks for up to `limit`. A locked
    /// agent gives an empty list, as one without keys does
    /// (`process_request_identities()` in ssh-agent.c of OpenSSH 10.6p1).
    public func keys(limit: Duration = .seconds(10)) throws -> [Key] {
        let reply = try answer(to: [SSHAgentMessage.requestIdentities], limit: limit)
        var reader = AgentReader(reply)
        guard reader.byte() == SSHAgentMessage.identitiesAnswer, let count = reader.uint32() else {
            throw reply.first == SSHAgentMessage.failure ? Problem.refused : Problem.malformed
        }
        var keys: [Key] = []
        for _ in 0..<count {
            guard let blob = reader.string(), let comment = reader.string() else { throw Problem.malformed }
            guard let publicKey = SSHHostPublicKey(wireBlob: Data(blob)) else { continue }
            let text = String(decoding: comment.prefix(200), as: UTF8.self)
            keys.append(Key(comment: SystemSSHConfig.shown(text), publicKey: publicKey))
        }
        return keys
    }

    /// The signature blob the agent makes over `data`. `interrupt` is a
    /// descriptor that becomes readable when nobody waits any more, and
    /// `onWait` runs once after `patience`: the agent may be asking the
    /// person to agree.
    func signature(
        of data: [UInt8], with keyBlob: [UInt8], flags: UInt32, limit: Duration, interrupt: Int32 = -1,
        patience: Duration, onWait: () -> Void
    ) throws -> [UInt8] {
        let request = [SSHAgentMessage.signRequest] + SSHWire.string(keyBlob) + SSHWire.string(data)
            + SSHWire.uint32(Int(flags))
        let reply = try answer(
            to: request, limit: limit, interrupt: interrupt, patience: patience, onWait: onWait)
        var reader = AgentReader(reply)
        switch reader.byte() {
        case SSHAgentMessage.signResponse:
            guard let signature = reader.string(), reader.isAtEnd else { throw Problem.malformed }
            return signature
        case SSHAgentMessage.failure:
            throw Problem.refused
        default:
            throw Problem.malformed
        }
    }

    // MARK: - Socket

    /// A connection to the Unix domain socket at `socketPath` that does not
    /// block. The caller closes it.
    static func connection(to socketPath: String) throws -> Int32 {
        func unreachable(_ code: Int32) -> Problem {
            .unreachable(path: SystemSSHConfig.shown(socketPath), reason: String(cString: strerror(code)))
        }
        let descriptor: Int32
        do {
            descriptor = try SSHLocalSocket.connect(to: socketPath)
        } catch {
            throw unreachable(error.code)
        }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        return descriptor
    }

    private func answer(
        to request: [UInt8], limit: Duration, interrupt: Int32 = -1, patience: Duration? = nil,
        onWait: () -> Void = {}
    ) throws -> [UInt8] {
        let descriptor = try Self.connection(to: socketPath)
        defer { Darwin.close(descriptor) }
        var frames = SSHAgentFrames()
        return try Self.answer(
            on: descriptor, to: request, frames: &frames, limit: limit, interrupt: interrupt, patience: patience,
            onWait: onWait)
    }

    /// Sends `request` and returns the first message `isAnswer` accepts.
    /// `frames` holds what was read of the next one.
    static func answer(
        on descriptor: Int32, to request: [UInt8], frames: inout SSHAgentFrames, limit: Duration,
        interrupt: Int32 = -1, patience: Duration? = nil, onWait: () -> Void = {},
        isAnswer: ([UInt8]) -> Bool = { _ in true }
    ) throws -> [UInt8] {
        var unsent = SSHAgentFrames.frame(request)[...]
        var buffer = [UInt8](repeating: 0, count: 4096)
        var patience = patience
        let start = ContinuousClock.now
        while true {
            let waited = start.duration(to: .now)
            guard waited < limit else { throw Problem.noAnswer }
            var pause = limit - waited
            if let left = patience.map({ $0 - waited }) {
                if left > .zero {
                    pause = min(pause, left)
                } else {
                    patience = nil
                    onWait()
                }
            }
            let events = unsent.isEmpty ? POLLIN : POLLIN | POLLOUT
            var fds = [pollfd(fd: descriptor, events: Int16(events), revents: 0),
                       pollfd(fd: interrupt, events: Int16(POLLIN), revents: 0)]
            // Rounded up, so that the last wait does not become a busy one.
            let ready = poll(&fds, 2, Int32(clamping: Int(pause / .milliseconds(1)) + 1))
            if ready < 0, errno != EINTR { throw Problem.malformed }
            guard ready > 0 else { continue }
            guard fds[1].revents == 0 else { throw Problem.interrupted }
            if !unsent.isEmpty, fds[0].revents & Int16(POLLOUT) != 0 {
                let written = unsent.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                if written > 0 {
                    unsent = unsent.dropFirst(written)
                } else if errno != EAGAIN, errno != EINTR {
                    throw Problem.malformed
                }
            }
            guard fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 else { continue }
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EAGAIN || errno == EINTR { continue }
            guard count > 0 else { throw Problem.malformed }
            frames.append(Array(buffer[0..<count]))
            do {
                while let message = try frames.next() {
                    if isAnswer(message) { return message }
                }
            } catch {
                throw Problem.malformed
            }
        }
    }
}

/// A key of the person's agent that a connection signs in with.
struct SSHAgentKey: Sendable {
    let agent: SSHUserAgent
    let key: SSHUserAgent.Key
    /// Hears `.waitingForAgent` when a signature takes longer than
    /// `patience`, and `.waitingForAgentEnded` after it.
    var progress: (@Sendable (SSHTunnelProgress) -> Void)?
    var patience: Duration = .seconds(1)
    /// How long the agent may take to sign, the person's time included.
    var limit: Duration = .seconds(600)
    /// The same where nobody is there to be asked.
    static let limitWithoutThePerson: Duration = .seconds(10)

    /// Finds the key with `fingerprint` in the agent, which is asked on a
    /// thread that may block.
    static func find(
        _ fingerprint: String, socket: String?, progress: (@Sendable (SSHTunnelProgress) -> Void)?
    ) async throws -> SSHAgentKey {
        let agent: SSHUserAgent
        let keys: [SSHUserAgent.Key]
        do {
            agent = try SSHUserAgent.named(socket)
            keys = try await KeyDecodingPool.shared.run { [agent] in try agent.keys() }
        } catch let problem as SSHUserAgent.Problem {
            throw DriverError.connectionFailed("SSH: \(problem.localizedDescription)")
        }
        guard let key = keys.first(where: { $0.fingerprint == fingerprint }) else {
            throw DriverError.connectionFailed(
                keys.isEmpty
                    ? "SSH: the SSH agent answers but lists no key. It is empty or locked: add the key "
                        + "\(fingerprint) with ssh-add, or unlock the agent with ssh-add -X"
                    : "SSH: the SSH agent does not hold the key \(fingerprint) that this connection signs in with. "
                        + "Add it with ssh-add, or choose another key")
        }
        guard key.isUsable else {
            throw DriverError.connectionFailed(
                "SSH: BerryDB cannot sign in with the key \(key.comment) (\(key.typeName)) of the SSH agent. It signs "
                    + "in with Ed25519, ECDSA and RSA keys")
        }
        return SSHAgentKey(agent: agent, key: key, progress: progress)
    }

    /// The signature blob over `data`, checked: an agent that ignores the
    /// flags signs with SHA-1 (draft-ietf-sshm-ssh-agent leaves an unknown
    /// flag to the agent), and such a signature is not passed on. `onWait`
    /// runs once when the signature takes longer than `patience`.
    func signature(
        of data: [UInt8], flags: UInt32, algorithm: String, interrupt: Int32, onWait: () -> Void = {}
    ) throws -> [UInt8] {
        let blob = [UInt8](key.publicKey.wireBlob)
        var waited = false
        defer { if waited { progress?(.waitingForAgentEnded) } }
        let signature = try agent.signature(
            of: data, with: blob, flags: flags, limit: limit, interrupt: interrupt, patience: patience
        ) {
            waited = true
            progress?(.waitingForAgent)
            onWait()
        }
        var reader = AgentReader(signature)
        guard reader.name() == algorithm, SSHHostKeySignature.isValid(signature, of: data, by: blob) else {
            throw SSHUserAgent.Problem.malformed
        }
        return signature
    }

    /// The error of a sign-in that got no signature. A server that is asked
    /// again does not mend it, so it is not inside `SSHUnreachable`: a
    /// connection that comes back by itself does not ask the agent, and with
    /// it the person, again and again.
    func error(for problem: SSHUserAgent.Problem) -> DriverError {
        .connectionFailed(
            "SSH: no signature with the key \(key.comment) (\(key.fingerprint)): \(problem.localizedDescription)")
    }
}

/// Names of what needed the person at a sign-in, kept while the app runs.
typealias SSHPersonNeeded = NIOLockedValueBox<Set<String>>

extension SSHPersonNeeded {
    /// The first of `names` that needs the person, who is not there. With
    /// one there the names are forgotten: this sign-in tells anew.
    func first(of names: [String], isAttended: Bool) -> String? {
        withLockedValue { known in
            if isAttended { known.subtract(names) }
            return names.first { known.contains($0) }
        }
    }
}

/// Keeps a try that nobody asked for from making the person's agent ask
/// them. An agent does not say beforehand whether it will, so the last
/// sign-in they asked for is what tells. That is kept for each key while the
/// app runs: work without a window opens a tunnel of its own each time.
final class SSHAgentQuestions: Sendable {
    /// The fingerprints of the keys whose agent waited for the person.
    typealias Asked = SSHPersonNeeded
    private static let everyone = Asked([])
    private let asked: Asked

    init(asked: Asked = SSHAgentQuestions.everyone) { self.asked = asked }

    private static func keys(of ssh: SSHConfig) -> [String] {
        ([ssh.agentKey] + ssh.jumpHosts.map(\.agentKey)).compactMap { $0 }
    }

    /// Throws where `request` would need the person again.
    func begin(_ request: SSHSignInRequest, for ssh: SSHConfig) throws {
        guard asked.first(of: Self.keys(of: ssh), isAttended: !request.isAutomatic) != nil else { return }
        throw DriverError.connectionFailed(
            "SSH: the SSH agent waited for you at the last sign-in, so BerryDB does not ask it by itself")
    }

    /// Passes everything on to `progress`.
    func hearing(
        _ progress: (@Sendable (SSHTunnelProgress) -> Void)?, for ssh: SSHConfig
    ) -> @Sendable (SSHTunnelProgress) -> Void {
        let keys = Self.keys(of: ssh)
        return { [asked] step in
            if step == .waitingForAgent { asked.withLockedValue { $0.formUnion(keys) } }
            progress?(step)
        }
    }
}

/// A key to sign in to a server with: its public half, and who signs for
/// it.
struct SSHIdentity: Sendable {
    enum Signer: Sendable {
        /// A key read from its file. It signs in this process.
        case file(SSHPrivateKey)
        case agent(SSHAgentKey)
    }

    var signer: Signer
    /// What the server is shown in place of the plain key, which is then
    /// not signed in with.
    var certificate: SSHCertificate?

    var keyType: String {
        switch signer {
        case .file(let key): key.keyType
        case .agent(let key): key.key.publicKey.algorithm
        }
    }

    var publicKeyBlob: [UInt8] {
        switch signer {
        case .file(let key): key.publicKeyBlob
        case .agent(let key): [UInt8](key.key.publicKey.wireBlob)
        }
    }

    /// What a sign-in request names and carries (RFC 4252 section 7), where
    /// `algorithm` is the one of the signature: with a certificate, both are
    /// the certificate's (PROTOCOL.certkeys of OpenSSH 10.0p1).
    func signInAlgorithm(_ algorithm: String) -> String {
        certificate == nil ? algorithm : algorithm + SSHCertificate.suffix
    }

    var signInKey: [UInt8] { certificate?.blob ?? publicKeyBlob }

    /// The signature blob over `data`. It can wait for the person.
    func signature(
        of data: [UInt8], flags: UInt32, algorithm: String, interrupt: Int32, onWait: () -> Void = {}
    ) throws -> [UInt8] {
        switch signer {
        case .file(let key):
            return try SSHAgentSigner.signature(of: data, with: key, flags: flags)
        case .agent(let key):
            return try key.signature(
                of: data, flags: flags, algorithm: algorithm, interrupt: interrupt, onWait: onWait)
        }
    }

    /// The algorithm of the signature where this process writes the request
    /// itself. RSA signs with SHA-512, never with the SHA-1 of `ssh-rsa`
    /// (RFC 8332 section 3).
    var ownAlgorithm: String { keyType == "ssh-rsa" ? "rsa-sha2-512" : keyType }

    /// The signature blob with `ownAlgorithm`. The error is one to show.
    func ownSignature(of data: [UInt8], interrupt: Int32, onWait: () -> Void) throws -> [UInt8] {
        let flags = keyType == "ssh-rsa" ? SSHAgentSigner.rsaSHA512 : 0
        do {
            return try signature(
                of: data, flags: flags, algorithm: ownAlgorithm, interrupt: interrupt, onWait: onWait)
        } catch {
            if case .agent(let key) = signer { throw key.error(for: error as? SSHUserAgent.Problem ?? .malformed) }
            throw DriverError.connectionFailed("SSH: \(SSHKeyError.malformed.userMessage)")
        }
    }

    /// Whether signing can wait for the person.
    var isInAgent: Bool {
        if case .agent = signer { return true }
        return false
    }

    /// Whether a SHA-1 signature can be asked for once the person allowed
    /// it. A key in an agent and a certificate sign with SHA-2 only.
    var canSignWithSHA1: Bool {
        if certificate == nil, case .file(let key) = signer, case .rsa = key.material { return true }
        return false
    }
}

/// What became of the signature asked of the person's agent for one server
/// of a route, for the error when the sign-in fails.
final class SSHAgentOutcome: Sendable {
    private let state = NIOLockedValueBox<SSHUserAgent.Problem?>(nil)

    var problem: SSHUserAgent.Problem? { state.withLockedValue { $0 } }

    /// Runs `sign`. One that is interrupted counts as not answered.
    func recording(_ sign: () throws -> [UInt8]) -> [UInt8]? {
        state.withLockedValue { $0 = .noAnswer }
        do {
            let signature = try sign()
            state.withLockedValue { $0 = nil }
            return signature
        } catch SSHUserAgent.Problem.interrupted {
            return nil
        } catch {
            state.withLockedValue { $0 = error as? SSHUserAgent.Problem ?? .malformed }
            return nil
        }
    }
}
