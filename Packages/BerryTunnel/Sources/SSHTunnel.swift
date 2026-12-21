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
}

/// SSH tunnel: connects to a bastion through an `SSHTransport` and exposes
/// a local 127.0.0.1 port and a Unix domain socket; every accepted local
/// connection is piped through its own forwarded channel to the target
/// host. The socket is for the drivers on SwiftNIO SSL, which would match a
/// certificate's IP addresses against 127.0.0.1
/// (`ConnectionConfig.tunnelSocketPath`); the port is for everything else.
/// Both listeners sit in front of every engine, so drivers never depend on
/// which engine `SSHTransportPolicy` chose.
///
/// Host keys are pinned trust-on-first-use: the first
/// key seen for a bastion is recorded; a later mismatch hard-fails the connect
/// (`DriverError.sshHostKeyChanged`) as MITM protection.
///
/// When the SSH connection ends other than through `close()`, the tunnel
/// ends with it (`end`, `onEnd`): it does not reconnect, and every local
/// connection made after that is closed at once. The listeners stay bound
/// until `close()`, so a later tunnel cannot be given the same port while
/// a driver of this one may still dial it.
public final class SSHTunnel: Sendable {
    let transport: any SSHTransport
    private let serverChannel: Channel
    private let socketChannel: Channel
    private let socketDirectory: String
    private let ending = NIOLockedValueBox(Ending())

    private struct Ending {
        var end: SSHTunnelEnd?
        /// `close()` has started; the transport's end that follows is not
        /// reported.
        var closing = false
        var handlers: [@Sendable (SSHTunnelEnd) -> Void] = []
        /// The end's handlers are running; one added now waits in `late`
        /// for the thread running them, so it cannot overtake them.
        var reporting = false
        /// Handlers added after the end while `reporting`. `close()` leaves
        /// them: the end they are added for has already happened.
        var late: [@Sendable (SSHTunnelEnd) -> Void] = []
    }

    /// Local endpoint drivers should connect to.
    public let localPort: Int
    /// The Unix domain socket that reaches the same target.
    public let localSocketPath: String

    private init(
        transport: any SSHTransport, serverChannel: Channel, localPort: Int, socketChannel: Channel,
        socketDirectory: String
    ) {
        self.transport = transport
        self.serverChannel = serverChannel
        self.localPort = localPort
        self.socketChannel = socketChannel
        self.socketDirectory = socketDirectory
        self.localSocketPath = Self.socketPath(in: socketDirectory)
    }

    public static func open(
        _ ssh: SSHConfig,
        targetHost: String,
        targetPort: Int,
        knownHosts: KnownHostsStore = .standard(),
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHTunnel {
        let jumps = try await jumps(for: ssh, knownHosts: knownHosts, progress: progress)
        let hop: SSHHop
        do {
            hop = try await self.hop(for: ssh, knownHosts: knownHosts, progress: progress)
        } catch {
            let count = jumps.count + 1
            throw SSHRoute.naming(error, label: SSHRoute.label(index: count - 1, count: count, host: ssh.host, port: ssh.port))
        }
        let target = SSHForwardTarget(host: targetHost, port: targetPort)
        return try await open(
            jumps: jumps, hop: hop, targetHost: targetHost, targetPort: targetPort,
            engine: SSHTransportPolicy.engine(for: hop, jumps: jumps, target: target))
    }

    static func open(
        hop: SSHHop, targetHost: String, targetPort: Int, engine: any SSHTransportEngine
    ) async throws -> SSHTunnel {
        try await open(jumps: [], hop: hop, targetHost: targetHost, targetPort: targetPort, engine: engine)
    }

    static func open(
        jumps: [SSHHop], hop: SSHHop, targetHost: String, targetPort: Int, engine: any SSHTransportEngine
    ) async throws -> SSHTunnel {
        let transport = try await engine.connect(
            through: jumps, to: hop, forwardingTo: SSHForwardTarget(host: targetHost, port: targetPort))

        // Local listeners on an ephemeral port and a Unix domain socket; each
        // accepted connection gets its own forwarded channel glued to it. The
        // local glue attaches synchronously on accept and reads nothing until
        // the forwarded channel is active: the remote glue reports itself not
        // writable from its creation until then. A forwarded channel that fails
        // to open fails `openChannel`, and the local connection is closed, so it
        // does not hold its reads for ever. Once the SSH connection has ended, a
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
        let forward: @Sendable (Channel) -> EventLoopFuture<Void> = { localChannel in
            guard transport.isConnected else {
                tunnelTrace("refused a local connection: the SSH connection has ended")
                return localChannel.eventLoop.makeFailedFuture(SSHConnectionEnded())
            }
            tunnelTrace("accepted local connection, opening a forwarded channel…")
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
                    try await transport.openChannel { channel in
                        channel.pipeline.addHandler(remoteGlue)
                    }
                    tunnelTrace("forwarded channel open, glue complete")
                } catch {
                    tunnelTrace("forwarded channel FAILED: \(error)")
                    localChannel.close(promise: nil)
                }
            }
            return localChannel.eventLoop.makeSucceededVoidFuture()
        }

        let serverChannel: Channel
        do {
            serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer(forward)
                .bind(host: "127.0.0.1", port: 0).get()
        } catch {
            await transport.close()
            throw DriverError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
        guard let localPort = serverChannel.localAddress?.port else {
            try? await serverChannel.close()
            await transport.close()
            throw DriverError.connectionFailed("SSH tunnel has no local port")
        }
        let socketDirectory: String
        let socketChannel: Channel
        do {
            socketDirectory = try makeSocketDirectory()
            do {
                socketChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                    .childChannelInitializer(forward)
                    .bind(unixDomainSocketPath: socketPath(in: socketDirectory)).get()
            } catch {
                try? FileManager.default.removeItem(atPath: socketDirectory)
                throw error
            }
        } catch {
            try? await serverChannel.close()
            await transport.close()
            throw DriverError.connectionFailed("SSH tunnel socket bind failed: \(error)")
        }
        let tunnel = SSHTunnel(
            transport: transport, serverChannel: serverChannel, localPort: localPort,
            socketChannel: socketChannel, socketDirectory: socketDirectory
        )
        // Weak: the transport holds the handler until it ends, and the
        // tunnel holds the transport. A transport that ended while the
        // listeners were being bound runs the handler here, at once.
        transport.onDisconnect { [weak tunnel] in tunnel?.transportEnded() }
        return tunnel
    }

    /// Why the tunnel ended on its own; nil while it is up, and when
    /// `close()` ended it.
    public var end: SSHTunnelEnd? { ending.withLockedValue { $0.end } }

    /// Runs `handler` once, with the reason, when the SSH connection ends
    /// other than through `close()`; when it already has, even after
    /// `close()`, without waiting for another end. An end that `close()`
    /// causes is never reported: a handler added before any end and still
    /// waiting when `close()` starts is dropped, and one added after
    /// `close()` with no end never runs. A handler added after the end
    /// runs whether or not `close()` has started, including one queued
    /// while the end's handlers still run.
    ///
    /// Handlers run one at a time, in the order they were added, on
    /// whatever thread saw the end, an event loop for the in-process engine,
    /// so a handler must not block. A handler added after the end runs on
    /// the caller's thread before `onEnd` returns once every earlier handler
    /// has returned; while one still runs, it runs after them on that
    /// thread instead, and `onEnd` returns at once. A handler that adds
    /// another therefore sees it run after every handler added before it,
    /// not inside its own call.
    public func onEnd(_ handler: @escaping @Sendable (SSHTunnelEnd) -> Void) {
        let ended = ending.withLockedValue { state -> SSHTunnelEnd? in
            guard let end = state.end else {
                if !state.closing { state.handlers.append(handler) }
                return nil
            }
            if state.reporting {
                state.late.append(handler)
                return nil
            }
            return end
        }
        if let ended { handler(ended) }
    }

    /// Runs the end's handlers outside the lock, then those added while
    /// they ran, until none is left.
    private func transportEnded() {
        let reason = transport.endReason
        let first = ending.withLockedValue { state -> [@Sendable (SSHTunnelEnd) -> Void]? in
            guard !state.closing, state.end == nil else { return nil }
            state.end = reason
            state.reporting = true
            defer { state.handlers = [] }
            return state.handlers
        }
        guard var handlers = first else { return }
        tunnelTrace("SSH connection ended: \(reason)")
        // At least one pass, so `reporting` ends even with no handler.
        repeat {
            for handler in handlers { handler(reason) }
            handlers = ending.withLockedValue { state in
                defer { state.late = [] }
                if state.late.isEmpty { state.reporting = false }
                return state.late
            }
        } while !handlers.isEmpty
    }

    /// Ends the ssh and supervisor processes an earlier run of
    /// the app started and could not end (`SystemSSHProcessLog`), where
    /// this run may signal them: not in the App Sandbox. Called once at
    /// launch; it can block for a second while processes exit.
    public static func endProcessesLeftByEarlierRuns() {
        SystemSSHProcessLog.standard().endProcessesOfEndedRuns()
    }

    public func close() async {
        ending.withLockedValue {
            $0.closing = true
            $0.handlers = []
        }
        try? await serverChannel.close()
        try? await socketChannel.close()
        try? FileManager.default.removeItem(atPath: socketDirectory)
        await transport.close()
    }

    /// A new directory only this user can enter, for the tunnel's socket,
    /// so the socket adds no route for another local user. It closes no
    /// route either: the tunnel's TCP port on 127.0.0.1 accepts every local
    /// user, as it did before the socket existed. The name is short because a
    /// socket path holds at most 104 bytes on macOS (`sun_path` in
    /// sys/un.h), and the sandboxed app's temporary directory already takes
    /// about 70 of them.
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

    /// A local connection arrived after the SSH connection ended.
    struct SSHConnectionEnded: Error {}

    // MARK: - Authentication

    /// The server `ssh` names, with its credential. The key file is read and
    /// decoded here, in this process, before any engine is chosen.
    static func hop(
        for ssh: SSHConfig, knownHosts: KnownHostsStore,
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHHop {
        SSHHop(
            host: ssh.host, port: ssh.port, username: ssh.username,
            credential: try await credential(for: ssh, progress: progress), knownHosts: knownHosts,
            keepAlive: .standard)
    }

    /// The jump hosts of `ssh`, in order, each with its credential loaded
    /// as `hop(for:)` loads the SSH host's. An error names the jump host.
    static func jumps(
        for ssh: SSHConfig, knownHosts: KnownHostsStore,
        progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> [SSHHop] {
        var hops: [SSHHop] = []
        for jump in ssh.jumpHosts {
            let credential: SSHCredential
            do {
                credential = try await self.credential(
                    keyPath: jump.privateKeyPath, passphrase: jump.keyPassphrase, password: jump.password,
                    progress: progress)
            } catch {
                let label = SSHRoute.label(
                    index: hops.count, count: ssh.jumpHosts.count + 1, host: jump.host, port: jump.port)
                throw SSHRoute.naming(error, label: label)
            }
            hops.append(SSHHop(
                host: jump.host, port: jump.port, username: jump.username, credential: credential,
                knownHosts: knownHosts, keepAlive: .standard))
        }
        return hops
    }

    /// A configured private key wins over a password.
    static func credential(
        for ssh: SSHConfig, progress: (@Sendable (SSHTunnelProgress) -> Void)? = nil
    ) async throws -> SSHCredential {
        try await credential(
            keyPath: ssh.privateKeyPath, passphrase: ssh.keyPassphrase, password: ssh.password, progress: progress)
    }

    private static func credential(
        keyPath: String?, passphrase: String?, password: String?,
        progress: (@Sendable (SSHTunnelProgress) -> Void)?
    ) async throws -> SSHCredential {
        if let keyPath, !keyPath.isEmpty {
            return .privateKey(try await loadPrivateKey(atPath: keyPath, passphrase: passphrase, progress: progress))
        }
        guard let password else {
            throw DriverError.connectionFailed("SSH: missing password or private key")
        }
        return .password(password)
    }

    /// Reads and decodes a private key file (OpenSSH format, or PKCS#1, SEC1
    /// or PKCS#8 PEM) entirely in this process, so the passphrase never
    /// leaves it. The decoded key does not leave it either: both engines
    /// sign in this process. The file is read and parsed in one
    /// job on `pool`, and an OpenSSH key's bcrypt KDF runs in another
    /// (`KeyDecodingPool` says why), so a key that needs no KDF never waits
    /// for one and is never refused. `progress` hears `.unlockingKey`
    /// before a KDF that takes about a second or more, and
    /// `.unlockingKeyEnded` after it.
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
            throw DriverError.connectionFailed("SSH: \(error.userMessage)")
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
