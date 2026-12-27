import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix

/// Dev-only tracing, enabled with BERRYDB_TUNNEL_DEBUG=1.
@inline(__always)
func tunnelTrace(_ message: @autoclosure () -> String) {
    if ProcessInfo.processInfo.environment["BERRYDB_TUNNEL_DEBUG"] != nil {
        FileHandle.standardError.write(Data("[tunnel] \(message())\n".utf8))
    }
}

/// A step of opening a tunnel that can take long enough to show.
public enum SSHTunnelProgress: Sendable, Equatable {
    /// The private key's passphrase is running through a key derivation
    /// that takes about a second or more. It is reported from the task
    /// opening the tunnel, before the derivation starts.
    case unlockingKey
    /// The derivation reported by `unlockingKey` has ended, whether the key
    /// opened or not, or the caller was cancelled.
    case unlockingKeyEnded
    /// The person's ssh-agent has not answered for a second. It may be
    /// waiting for them to agree or to touch a device.
    case waitingForAgent
    case waitingForAgentEnded
}

/// SSH tunnel: connects to a bastion through an `SSHTransport` and exposes
/// a Unix domain socket and, for a driver that cannot dial one, a port on
/// 127.0.0.1 (`ConnectionConfig.dialsTunnelSocket`); every accepted local
/// connection is piped through its own forwarded channel to the target
/// host. Both listeners sit in front of every engine, so drivers never
/// depend on which engine `SSHTransportPolicy` chose.
///
/// Both take connections from this process alone, checked once for each
/// (`SSHTunnelListener`). A client tool the app starts gets a port of its own
/// for as long as it runs (`openToolPort()`). ssh, where it is the engine,
/// cannot check who connects to its own socket: that one is kept from other
/// users by its folder, and from other programs of this user by macOS, which
/// asks before one enters the container of the sandboxed app.
///
/// A server is signed in to only with the host key that is pinned for it.
/// Another key fails the connect (`DriverError.sshHostKeyChanged`), and so
/// does the first key seen (`sshHostKeyUnknown`), before anything is sent to
/// the server. The caller asks the person, pins the key they agreed to and
/// opens the tunnel again, so no connection waits while they read.
///
/// When the SSH connection ends other than through `close()`, the tunnel
/// signs in again (`SSHReconnectMachine`), and `statuses()` says how that
/// goes. Meanwhile every local connection is closed at once. The listeners
/// stay bound until `close()`: bound again, the port could belong to another
/// program by then, which would be sent the database password.
///
/// Tunnels through the same servers share one SSH connection
/// (`SSHRouteRegistry`).
public final class SSHTunnel: Sendable {
    private let route: SSHSharedRoute
    private let target: SSHForwardTarget
    private let releaseRoute: @Sendable () async -> Void
    private let isClosed = NIOLockedValueBox(false)
    private let serverChannel: Channel?
    private let socketChannel: Channel
    let socketDirectory: String
    private let forward: SSHTunnelListener.Forward
    /// The local connections that are open. The SSH connection can outlive
    /// this tunnel, so they would not end with it.
    private let accepted: NIOLockedValueBox<[ObjectIdentifier: Channel]>
    /// Why the last local connection was not passed on, nil since one was.
    private let refusal: NIOLockedValueBox<DriverError?>

    var transport: any SSHTransport { route.transport }

    /// The port for this process, 0 where the tunnel has none.
    public let localPort: Int
    /// The address of the Unix domain socket that reaches the same target. It
    /// names the file by its number, so that one put in its place is not
    /// dialed (`SSHLocalSocket.numberedPath(of:)`).
    public let localSocketPath: String

    private init(
        route: SSHSharedRoute, target: SSHForwardTarget, releaseRoute: @escaping @Sendable () async -> Void,
        serverChannel: Channel?, socket: (channel: Channel, address: String), socketDirectory: String,
        forward: @escaping SSHTunnelListener.Forward,
        accepted: NIOLockedValueBox<[ObjectIdentifier: Channel]>, refusal: NIOLockedValueBox<DriverError?>
    ) {
        self.route = route
        self.target = target
        self.releaseRoute = releaseRoute
        self.serverChannel = serverChannel
        self.localPort = serverChannel?.localAddress?.port ?? 0
        self.socketChannel = socket.channel
        self.socketDirectory = socketDirectory
        self.accepted = accepted
        self.refusal = refusal
        self.localSocketPath = socket.address
        self.forward = forward
    }

    /// Throws `SSHSecretNeeded` for a password or passphrase that is missing
    /// or wrong. `typed` holds what the person answered to that. It serves
    /// this sign-in only: a connection that drops later needs them again
    /// (`tryNow(with:)`). Its `ask` answers a server that asks something
    /// itself, such as a one-time code; without it such a server ends the
    /// sign-in with `SSHQuestionError`.
    ///
    /// Without `isAttended` nobody can answer a question: a missing secret, a
    /// server whose key is neither pinned nor in the person's own
    /// `known_hosts`, and an agent that does not sign at once are errors.
    ///
    /// Without `needsPort` the tunnel has its socket only.
    public static func open(
        _ written: SSHConfig,
        targetHost: String,
        targetPort: Int,
        knownHosts: KnownHostsStore = .standard(),
        isAttended: Bool = true,
        needsPort: Bool = true,
        typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHTunnel {
        let target = SSHForwardTarget(host: targetHost, port: targetPort)
        let signIn: @Sendable (
            SSHConfig, SSHSignInRequest, (@Sendable (SSHTunnelProgress) -> Void)?
        ) async throws -> any SSHTransport = { ssh, request, progress in
            var jumps = try await Self.jumps(
                for: ssh, knownHosts: knownHosts, typed: request.typed, progress: progress)
            var hop: SSHHop
            do {
                hop = try await Self.hop(for: ssh, knownHosts: knownHosts, typed: request.typed, progress: progress)
            } catch {
                let count = jumps.count + 1
                let label = SSHRoute.label(index: count - 1, count: count, host: ssh.host, port: ssh.port)
                throw SSHRoute.naming(error, label: label)
            }
            if request.isAutomatic {
                jumps = jumps.map { $0.leavingThePersonAlone() }
                hop = hop.leavingThePersonAlone()
            }
            let target = request.target ?? target
            return try await SSHTransportPolicy.engine(for: hop, jumps: jumps, target: target)
                .connect(through: jumps, to: hop, forwardingTo: target)
        }
        let ssh = try SSHConfigFiles.resolving(written)
        // An empty name can stand for this Mac.
        guard !ssh.host.isEmpty, !ssh.username.isEmpty else {
            throw DriverError.connectionFailed("SSH: this connection has no SSH server or user name. Edit the connection")
        }
        let agent = SSHAgentQuestions()
        let questions = SSHQuestionsAsked()
        let connect: @Sendable (
            SSHSignInRequest, (@Sendable (SSHTunnelProgress) -> Void)?
        ) async throws -> any SSHTransport = { request, progress in
            // The file can say something else by the time of another sign-in.
            let ssh = try SSHConfigFiles.resolving(written)
            try agent.begin(request, for: ssh)
            try questions.begin(addresses(of: ssh), canAsk: request.typed.ask != nil)
            defer { questions.end() }
            let heard = agent.hearing(progress, for: ssh)
            let answered = request.noting(questions)
            do {
                let transport = try await settlingHostKeys(
                    of: servers(of: ssh), in: knownHosts, acceptsNew: isAttended && ssh.acceptsNewHostKeys,
                    pinsKeys: request.acceptsNewKeys
                ) { try await signIn(ssh, answered, heard) }
                request.typed.signedIn?()
                return transport
            } catch let needed as SSHSecretNeeded {
                throw needed.explaining(written, resolvedAs: ssh)
            } catch let unanswered as SSHQuestionError where unanswered.reason == .nobodyThere {
                questions.note(unanswered.server)
                throw unanswered
            }
        }
        // Also before a shared connection is joined.
        try refuseRevokedKeys(of: servers(of: ssh), in: knownHosts)
        let current: @Sendable () -> [(host: String, port: Int)] = {
            // A file that cannot be read fails the sign-in, with its reason.
            servers(of: (try? SSHConfigFiles.resolving(written)) ?? ssh)
        }
        let pins: @Sendable () -> [String?] = {
            current().map { knownHosts.storedFingerprint(host: $0.host, port: $0.port) }
        }
        let allowed: @Sendable () -> [[String]] = {
            current().map { knownHosts.legacyAlgorithms(host: $0.host, port: $0.port) }
        }
        let key = SSHRouteRegistry.Key(ssh, knownHosts: knownHosts)
        let lease: SSHRouteRegistry.Lease
        do {
            lease = try await SSHRouteRegistry.shared.lease(
                key, to: target, isAttended: isAttended, typed: typed, questions: questions
            ) {
                let request = SSHSignInRequest(isAutomatic: !isAttended, typed: typed)
                return try await signedInRoute(
                    pins: pins, allowed: allowed, questions: questions,
                    first: { try await connect(request, progress) },
                    again: { try await connect($0, nil) })
            }
        } catch var needed as SSHSecretNeeded where !isAttended {
            let message = needed.message.hasSuffix(".") ? needed.message : needed.message + "."
            needed.message = "\(message) Nobody can be asked for it here. Save it with the connection in BerryDB."
            throw needed
        }
        return try await listen(for: target, through: lease.route, needsPort: needsPort, release: lease.release)
    }

    /// The servers of the route, in the order they are signed in to.
    private static func servers(of ssh: SSHConfig) -> [(host: String, port: Int)] {
        ssh.jumpHosts.map { (host: $0.host, port: $0.port) } + [(host: ssh.host, port: ssh.port)]
    }

    /// The same servers with their users, as `SSHSecretNeeded.server`.
    private static func addresses(of ssh: SSHConfig) -> [String] {
        let jumps = ssh.jumpHosts.map { SSHSecretNeeded.address(username: $0.username, host: $0.host, port: $0.port) }
        return jumps + [SSHSecretNeeded.address(username: ssh.username, host: ssh.host, port: ssh.port)]
    }

    /// Runs `signIn` until it meets no server without a pin that can be
    /// pinned without asking: one listed with the same key in the person's
    /// own `known_hosts`, or any where the connection `acceptsNew` keys.
    /// A server the person took off the list is not one of them, and without
    /// `pinsKeys` there is none: each one without a pin is a question for the
    /// person. An engine never accepts such a key itself, so nothing is sent
    /// to the server before it is settled here.
    static func settlingHostKeys(
        of servers: [(host: String, port: Int)], in store: KnownHostsStore, acceptsNew: Bool, pinsKeys: Bool = true,
        _ signIn: @Sendable () async throws -> any SSHTransport
    ) async throws -> any SSHTransport {
        // One more try for each server.
        for _ in servers {
            try refuseRevokedKeys(of: servers, in: store)
            do {
                return try await signIn()
            } catch let DriverError.sshHostKeyUnknown(host, port, keyType, fingerprint, _) {
                let mayPin = pinsKeys && !store.wasRemoved(host: host, port: port)
                switch store.userFile()?.verdict(host: host, port: port, keyType: keyType, fingerprint: fingerprint) {
                case .revoked:
                    throw DriverError.sshHostKeyRevoked(host: host, port: port, fingerprint: fingerprint)
                case .changed(let stored):
                    throw DriverError.sshHostKeyChanged(host: host, port: port, stored: stored, presented: fingerprint)
                case .otherType(let listed):
                    throw DriverError.sshHostKeyUnknown(
                        host: host, port: port, keyType: keyType, fingerprint: fingerprint, listed: listed)
                case .trusted where mayPin:
                    break
                case .trusted, .unknown, nil:
                    guard acceptsNew, mayPin else {
                        throw DriverError.sshHostKeyUnknown(
                            host: host, port: port, keyType: keyType, fingerprint: fingerprint, listed: nil)
                    }
                }
                // Where another key was pinned meanwhile, the next try finds
                // that this one differs from it.
                if let failure = store.trust(host: host, port: port, fingerprint: fingerprint) { throw failure }
            }
        }
        return try await signIn()
    }

    /// A key the person's own `known_hosts` marks as revoked is refused also
    /// where it is pinned. Nothing is known of a key while the list of trusted
    /// servers cannot be read, which ends the sign-in here.
    private static func refuseRevokedKeys(of servers: [(host: String, port: Int)], in store: KnownHostsStore) throws {
        try store.requireReadable(for: servers.map(\.host))
        guard let file = store.userFile() else { return }
        for (host, port) in servers {
            guard let pin = store.storedFingerprint(host: host, port: port),
                  file.isRevoked(host: host, port: port, fingerprint: pin) else { continue }
            throw DriverError.sshHostKeyRevoked(host: host, port: port, fingerprint: pin)
        }
    }

    /// Signs in and returns a route that signs in again through `again`.
    private static func signedInRoute(
        pins: @escaping @Sendable () -> [String?], allowed: @escaping @Sendable () -> [[String]] = { [] },
        questions: SSHQuestionsAsked = SSHQuestionsAsked(),
        first: @Sendable () async throws -> any SSHTransport, again: @escaping SSHSharedRoute.Connect
    ) async throws -> SSHSharedRoute {
        do {
            let transport = try await first()
            return SSHSharedRoute(
                transport: transport, pins: pins, allowed: allowed, questions: questions, connect: again)
        } catch {
            throw SSHUnreachable.reason(of: error)
        }
    }

    static func open(
        hop: SSHHop, targetHost: String, targetPort: Int, engine: any SSHTransportEngine
    ) async throws -> SSHTunnel {
        try await open(jumps: [], hop: hop, targetHost: targetHost, targetPort: targetPort, engine: engine)
    }

    /// Opens a tunnel that shares its SSH connection with no other.
    static func open(
        jumps: [SSHHop], hop: SSHHop, targetHost: String, targetPort: Int, needsPort: Bool = true,
        engine: any SSHTransportEngine
    ) async throws -> SSHTunnel {
        let target = SSHForwardTarget(host: targetHost, port: targetPort)
        let connect: SSHSharedRoute.Connect = { _ in
            try await engine.connect(through: jumps, to: hop, forwardingTo: target)
        }
        let route = try await signedInRoute(
            pins: { (jumps + [hop]).map { $0.knownHosts.storedFingerprint(host: $0.host, port: $0.port) } },
            first: { try await connect(SSHSignInRequest()) }, again: connect)
        return try await listen(for: target, through: route, needsPort: needsPort) { await route.close() }
    }

    static func listen(
        for target: SSHForwardTarget, through route: SSHSharedRoute, needsPort: Bool = true,
        release: @escaping @Sendable () async -> Void
    ) async throws -> SSHTunnel {
        // Each accepted connection gets its own forwarded channel glued to it.
        // The local glue attaches synchronously on accept and reads nothing until
        // the forwarded channel is active: the remote glue reports itself not
        // writable from its creation until then. A forwarded channel that fails
        // to open fails `openChannel`, and the local connection is closed, so it
        // does not hold its reads for ever. While the SSH connection is down, a
        // failed initializer makes the bootstrap close the accepted connection
        // at once (`AcceptHandler` in NIOPosix), so a driver reads the end of
        // input instead of waiting for a channel that cannot open. The accepted
        // connections allow half-closure: without it NIO closes a connection
        // completely at the client's end of input, and the rest of the reply is
        // lost. A client that wrote several channel windows of bytes to an echo
        // server and then shut its writing side down got only part of the echo
        // back, through the in-process engine and through the system ssh alike:
        // the system ssh forwards from its own socket, which the glue closed the
        // same way (`SSHHalfCloseDockerTests`).
        let accepted = NIOLockedValueBox<[ObjectIdentifier: Channel]>([:])
        let refusal = NIOLockedValueBox<DriverError?>(nil)
        let forward: SSHTunnelListener.Forward = { localChannel in
            guard route.isConnected, route.reaches(target) else {
                tunnelTrace("refused a local connection: the SSH connection is down")
                return localChannel.eventLoop.makeFailedFuture(SSHConnectionEnded())
            }
            tunnelTrace("accepted local connection, opening a forwarded channel…")
            let id = ObjectIdentifier(localChannel)
            accepted.withLockedValue { $0[id] = localChannel }
            localChannel.closeFuture.whenComplete { _ in accepted.withLockedValue { $0[id] = nil } }
            let (localGlue, remoteGlue) = GlueHandler.matchedPair()
            localGlue.label = "local"
            remoteGlue.label = "ssh"
            do {
                try localChannel.pipeline.syncOperations.addHandler(localGlue)
            } catch {
                return localChannel.eventLoop.makeFailedFuture(error)
            }

            Task {
                do {
                    try await route.openChannel(to: target) { channel in
                        channel.pipeline.addHandler(remoteGlue)
                    }
                    refusal.withLockedValue { $0 = nil }
                    tunnelTrace("forwarded channel open, glue complete")
                } catch {
                    tunnelTrace("forwarded channel FAILED: \(error)")
                    // Before the close, which is all the driver sees.
                    if let reason = error as? DriverError { refusal.withLockedValue { $0 = reason } }
                    localChannel.close(promise: nil)
                }
            }
            return localChannel.eventLoop.makeSucceededVoidFuture()
        }

        do {
            let directory = try makeSocketDirectory()
            do {
                let socket = try await SSHTunnelListener.socket(at: socketPath(in: directory), forward: forward)
                do {
                    let port = needsPort ? try await SSHTunnelListener.port(forward: forward) : nil
                    return SSHTunnel(
                        route: route, target: target, releaseRoute: release, serverChannel: port,
                        socket: socket, socketDirectory: directory,
                        forward: forward, accepted: accepted, refusal: refusal)
                } catch {
                    try? await socket.channel.close()
                    throw error
                }
            } catch {
                try? FileManager.default.removeItem(atPath: directory)
                throw error
            }
        } catch {
            await release()
            throw error is DriverError ? error : DriverError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
    }

    /// Opens a port for one client tool, such as psql, that the app is about
    /// to start.
    public func openToolPort() throws -> SSHToolPort {
        do {
            return try SSHToolPort(forward: forward)
        } catch {
            throw DriverError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
    }

    // MARK: - Coming back after a drop

    /// Whether a local connection made now is passed on.
    public var isConnected: Bool { route.isConnected && route.reaches(target) }

    public var status: SSHTunnelStatus { route.status(for: target) }

    /// What protects the connection to each server of the route, empty while
    /// it is down or when it is not known.
    public var algorithms: [SSHServerAlgorithms] { route.algorithms }

    /// The certificates the servers of the route were signed in to with,
    /// empty while it is down. The connection outlives them.
    public var certificates: [SSHCertificateInUse] { route.certificates }

    /// What the last try ended in, nil since the connection stands.
    public var lastError: (any Error)? { route.lastError(for: target) }

    /// The status now and after each change, in order, until the tunnel's
    /// SSH connection is closed.
    public func statuses() -> AsyncStream<SSHTunnelStatus> { route.statuses(for: target) }

    /// Signs in again at once if the connection is down, with what the
    /// person typed after `lastError` asked for it.
    public func tryNow(with secrets: SSHTypedSecrets = SSHTypedSecrets()) { route.tryNow(with: secrets) }

    /// Gives up signing in again until `tryNow()`.
    public func stopTrying() { route.stop() }

    /// Checks every open SSH connection, since a server can have dropped it
    /// while the Mac slept.
    public static func macDidWake() { SSHNetwork.current.report(.woke) }

    /// Ends the ssh and supervisor processes an earlier run of
    /// the app started and could not end (`SystemSSHProcessLog`), where
    /// this run may signal them: not in the App Sandbox. Called once at
    /// launch; it can block for a second while processes exit.
    public static func endProcessesLeftByEarlierRuns() {
        SystemSSHProcessLog.standard().endProcessesOfEndedRuns()
    }

    public func close() async {
        let wasClosed = isClosed.withLockedValue { isClosed in
            defer { isClosed = true }
            return isClosed
        }
        guard !wasClosed else { return }
        try? await serverChannel?.close()
        try? await socketChannel.close()
        try? FileManager.default.removeItem(atPath: socketDirectory)
        for channel in accepted.withLockedValue({ Array($0.values) }) { channel.close(promise: nil) }
        await releaseRoute()
    }

    /// Closes the tunnel after a driver failed to connect through it with
    /// `error`, and returns the error to show. Where the SSH connection opened
    /// no way to the database, the driver only saw its connection end.
    public func close(after error: any Error) async -> any Error {
        let refusal = refusal.withLockedValue { $0 }
        await close()
        if error is CancellationError { return error }
        if case DriverError.cancelled? = error as? DriverError { return error }
        return refusal ?? error
    }

    /// A new directory only this user can enter, for the tunnel's socket. In
    /// the App Sandbox it is in the app's container (`Data/tmp`), which other
    /// programs of the user enter only with their permission. The name is
    /// short because the length of a socket's path is limited.
    static func makeSocketDirectory(in base: String = NSTemporaryDirectory(), prefix: String = "bt-") throws -> String {
        let name = prefix + UUID().uuidString.prefix(8).lowercased()
        let directory = (base as NSString).appendingPathComponent(name)
        guard mkdir(directory, 0o700) == 0 else {
            throw DriverError.connectionFailed("Could not create \(directory): \(String(cString: strerror(errno)))")
        }
        return directory
    }

    static func socketPath(in directory: String) -> String {
        (directory as NSString).appendingPathComponent("s")
    }

    /// Something needed the SSH connection while it was down.
    struct SSHConnectionEnded: Error {}

    // MARK: - Authentication

    /// The server `ssh` names, with its credential. The key file is read and
    /// decoded here, in this process, before any engine is chosen.
    static func hop(
        for ssh: SSHConfig, knownHosts: KnownHostsStore, typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHHop {
        let credential = try await credential(for: ssh, typed: typed, progress: progress)
        let server = SSHSecretNeeded.address(username: ssh.username, host: ssh.host, port: ssh.port)
        return SSHHop(
            host: ssh.host, port: ssh.port, username: ssh.username, credential: credential, knownHosts: knownHosts,
            keepAlive: .standard, isUsualKey: ssh.isUsualKey,
            password: typed.secret(.password, for: server) ?? ssh.password, ask: typed.ask)
    }

    /// The jump hosts of `ssh`, in order, each with its credential loaded
    /// as `hop(for:)` loads the SSH host's. An error names the jump host.
    static func jumps(
        for ssh: SSHConfig, knownHosts: KnownHostsStore, typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> [SSHHop] {
        var hops: [SSHHop] = []
        for jump in ssh.jumpHosts {
            let server = SSHSecretNeeded.address(username: jump.username, host: jump.host, port: jump.port)
            let credential: SSHCredential
            do {
                credential = try await self.credential(
                    keyPath: jump.privateKeyPath, passphrase: jump.keyPassphrase, password: jump.password,
                    agentKey: jump.agentKey, agentSocket: jump.agentSocket, certificatePaths: jump.certificatePaths,
                    server: server, typed: typed, progress: progress)
            } catch {
                let label = SSHRoute.label(
                    index: hops.count, count: ssh.jumpHosts.count + 1, host: jump.host, port: jump.port)
                throw SSHRoute.naming(error, label: label)
            }
            hops.append(SSHHop(
                host: jump.host, port: jump.port, username: jump.username, credential: credential,
                knownHosts: knownHosts, keepAlive: .standard, isUsualKey: jump.isUsualKey,
                password: typed.secret(.password, for: server) ?? jump.password, ask: typed.ask))
        }
        return hops
    }

    /// A key of the person's agent wins over a private key file, and that
    /// over a password, which can follow it (`SSHHop.password`). A
    /// certificate goes with the key.
    static func credential(
        for ssh: SSHConfig, typed: SSHTypedSecrets = SSHTypedSecrets(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHCredential {
        try await credential(
            keyPath: ssh.privateKeyPath, passphrase: ssh.keyPassphrase, password: ssh.password,
            agentKey: ssh.agentKey, agentSocket: ssh.agentSocket, certificatePaths: ssh.certificatePaths,
            server: SSHSecretNeeded.address(username: ssh.username, host: ssh.host, port: ssh.port),
            typed: typed, progress: progress)
    }

    private static func credential(
        keyPath: String?, passphrase: String?, password: String?, agentKey: String?, agentSocket: String?,
        certificatePaths: [String], server: String, typed: SSHTypedSecrets,
        progress: (@Sendable (SSHTunnelProgress) -> Void)?
    ) async throws -> SSHCredential {
        let typedPassword = typed.secret(.password, for: server)
        let certificates = try SSHCertificateFiles(paths: certificatePaths, keyPath: keyPath)
        if let agentKey {
            let key = try await SSHAgentKey.find(agentKey, socket: agentSocket, progress: progress)
            return .identity(try certificates.adding(to: SSHIdentity(signer: .agent(key))))
        }
        if let keyPath, !keyPath.isEmpty {
            let passphrase = typed.secret(.passphrase(keyPath: keyPath), for: server) ?? passphrase
            do {
                let key = try await loadPrivateKey(atPath: keyPath, passphrase: passphrase, progress: progress)
                let identity = try certificates.adding(to: SSHIdentity(signer: .file(key)))
                return identity.certificate == nil ? .privateKey(key) : .identity(identity)
            } catch var needed as SSHSecretNeeded {
                needed.server = server
                throw needed
            }
        }
        try certificates.refusePassword()
        if let password = typedPassword ?? password { return .password(password) }
        // Whether the server takes a password at all is found out first.
        guard typed.ask != nil else { throw SSHSecretNeeded.missingPassword(server: server) }
        return .nothing
    }

    /// Reads and decodes a private key file (OpenSSH format, or PKCS#1, SEC1
    /// or PKCS#8 PEM) entirely in this process, so the passphrase never
    /// leaves it. The decoded key does not leave it either: both engines
    /// sign in this process. The file is read and parsed in one
    /// job on `pool`, and an OpenSSH key's bcrypt KDF runs in another
    /// (`KeyDecodingPool` says why), so a key that needs no KDF never waits
    /// for one and is never refused. `progress` hears `.unlockingKey`
    /// before a KDF that takes about a second or more, and
    /// `.unlockingKeyEnded` after it. Throws `SSHSecretNeeded`, without the
    /// server, for a passphrase that is missing or wrong.
    static func loadPrivateKey(
        atPath keyPath: String, passphrase: String?, pool: KeyDecodingPool = .shared,
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHPrivateKey {
        let path = (keyPath as NSString).expandingTildeInPath
        do {
            let prepared = try await pool.run {
                try withKeyFile(atPath: path, displayPath: keyPath) { bytes in
                    // Borrows the buffer, which is wiped when `withKeyFile` returns.
                    let file = Data(
                        bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                        count: bytes.count, deallocator: .none)
                    return try SSHPrivateKey.prepare(fileContents: file, passphrase: passphrase)
                }
            }
            switch prepared {
            case .decoded(let key):
                return key
            case .needsKeyDerivation(let envelope):
                let reported = envelope.keyDerivationBlockRounds >= slowKeyDerivationBlockRounds
                if reported { progress?(.unlockingKey) }
                defer { if reported { progress?(.unlockingKeyEnded) } }
                return try await pool.runKeyDerivation { try SSHPrivateKey.decode(envelope, passphrase: passphrase) }
            }
        } catch let error as SSHKeyError {
            let message = "SSH: \(error.userMessage)"
            guard error == .passphraseRequired || error == .wrongPassphrase else {
                throw DriverError.connectionFailed(message)
            }
            throw SSHSecretNeeded(
                kind: .passphrase(keyPath: keyPath), wasWrong: error == .wrongPassphrase, server: "", message: message)
        }
    }

    /// The bcrypt work from which unlocking a key is reported, in rounds
    /// times 32-byte output blocks (`Envelope.keyDerivationBlockRounds`).
    /// The vendored bcrypt_pbkdf, compiled with -Os and with -O2, took 4.1
    /// to 4.6 ms per round for each block on an Apple M1 Pro, so 256 is
    /// about a second: 128 rounds of aes256-ctr, or 256 rounds of
    /// aes128-ctr. The 32 rounds of aes256-ctr that `ssh-keygen` writes by
    /// default take about a quarter of a second and are not reported.
    static let slowKeyDerivationBlockRounds = 256

    /// Reads a key file into a buffer that is wiped when `body` returns,
    /// refusing anything that cannot be a key file before reading it whole.
    ///
    /// The file is opened first and its type checked on the open descriptor,
    /// so the check applies to what a symbolic link points to and cannot be
    /// raced by replacing the file. `O_NONBLOCK` keeps the open of a named
    /// pipe from waiting for a writer (open(2)); for a regular file it has no
    /// effect. At most one byte more than a key file may hold is read, so a
    /// file that grows after the size check is still refused without being
    /// read into memory.
    static func withKeyFile<Result>(
        atPath path: String, displayPath: String, _ body: (UnsafeRawBufferPointer) throws -> Result
    ) throws -> Result {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw DriverError.connectionFailed("SSH: cannot read private key at \(displayPath)")
        }
        defer { Darwin.close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw DriverError.connectionFailed("SSH: cannot read private key at \(displayPath)")
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw DriverError.connectionFailed("SSH: the private key path \(displayPath) is not a regular file")
        }
        guard status.st_size <= SSHPrivateKey.maximumFileSize else { throw SSHKeyError.malformed }

        var length = 0
        var readError: Int32 = 0
        let buffer = SecretBytes(count: SSHPrivateKey.maximumFileSize + 1) { destination in
            while length < destination.count {
                let result = Darwin.read(descriptor, destination.baseAddress! + length, destination.count - length)
                if result > 0 {
                    length += result
                } else if result == 0 {
                    break
                } else if errno != EINTR {
                    readError = errno
                    break
                }
            }
        }
        guard readError == 0 else {
            throw DriverError.connectionFailed("SSH: cannot read private key at \(displayPath)")
        }
        guard length <= SSHPrivateKey.maximumFileSize else { throw SSHKeyError.malformed }
        return try buffer.withUnsafeBytes { try body(UnsafeRawBufferPointer(rebasing: $0[0..<length])) }
    }
}
