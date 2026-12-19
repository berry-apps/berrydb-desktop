import BerryDriverKit
// Citadel's SSHClient predates strict concurrency; it is thread-safe in
// practice (NIO event-loop bound) — treat its Sendable gaps as warnings.
@preconcurrency import Citadel
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Dev-only tracing, enabled with BERRYDB_TUNNEL_DEBUG=1.
@inline(__always)
func tunnelTrace(_ message: @autoclosure () -> String) {
    if ProcessInfo.processInfo.environment["BERRYDB_TUNNEL_DEBUG"] != nil {
        FileHandle.standardError.write(Data("[tunnel] \(message())\n".utf8))
    }
}

/// SSH tunnel: connects to a bastion via
/// Citadel and exposes a local 127.0.0.1 port and a Unix domain socket; every
/// accepted local connection is piped through an SSH direct-tcpip channel to
/// the target host. The socket is for the drivers on SwiftNIO SSL, which
/// would match a certificate's IP addresses against 127.0.0.1
/// (`ConnectionConfig.tunnelSocketPath`); the port is for everything else.
///
/// Host keys are pinned trust-on-first-use: the first
/// key seen for a bastion is recorded; a later mismatch hard-fails the connect
/// (`DriverError.sshHostKeyChanged`) as MITM protection.
public final class SSHTunnel: Sendable {
    private let client: SSHClient
    private let serverChannel: Channel
    private let socketChannel: Channel
    private let socketDirectory: String

    /// Local endpoint drivers should connect to.
    public let localPort: Int
    /// The Unix domain socket that reaches the same target.
    public let localSocketPath: String

    private init(client: SSHClient, serverChannel: Channel, localPort: Int, socketChannel: Channel, socketDirectory: String) {
        self.client = client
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
        knownHosts: KnownHostsStore = .standard()
    ) async throws -> SSHTunnel {
        let validator = TOFUHostKeyValidator(store: knownHosts, host: ssh.host, port: ssh.port)
        // Outside the `do` below, whose generic catch would turn a
        // cancellation into a connection failure.
        let authentication = try await authMethod(for: ssh)
        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: ssh.host,
                port: ssh.port,
                authenticationMethod: authentication,
                hostKeyValidator: .custom(validator),
                reconnect: .never
            )
        } catch let error as DriverError {
            throw error
        } catch {
            // A host-key mismatch surfaces as a generic handshake failure; turn
 // it into the precise, actionable error.
            if let mismatch = validator.mismatch {
                throw DriverError.sshHostKeyChanged(
                    host: ssh.host, port: ssh.port,
                    stored: mismatch.stored, presented: mismatch.presented
                )
            }
            throw DriverError.connectionFailed("SSH: \(error)")
        }

        // Local listeners on an ephemeral port and a Unix domain socket;
        // each accepted connection gets its own direct-tcpip channel glued
        // to it. The local glue attaches SYNCHRONOUSLY on accept (no
        // autoRead games — early bytes are buffered by the SSH-side glue
        // until its channel opens).
        let forward: @Sendable (Channel) -> EventLoopFuture<Void> = { localChannel in
            tunnelTrace("accepted local connection, opening direct-tcpip…")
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
                    let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                    _ = try await client.createDirectTCPIPChannel(
                        using: SSHChannelType.DirectTCPIP(
                            targetHost: targetHost,
                            targetPort: targetPort,
                            originatorAddress: originator
                        )
                    ) { channel in
                        // Citadel already installs its DataToBufferCodec on
                        // direct-tcpip channels — the child speaks raw
                        // ByteBuffer, so the glue attaches directly.
                        channel.pipeline.addHandler(remoteGlue)
                    }
                    tunnelTrace("direct-tcpip open, glue complete")
                } catch {
                    tunnelTrace("direct-tcpip FAILED: \(error)")
                    localChannel.close(promise: nil)
                }
            }
            return localChannel.eventLoop.makeSucceededVoidFuture()
        }

        let serverChannel: Channel
        do {
            serverChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer(forward)
                .bind(host: "127.0.0.1", port: 0).get()
        } catch {
            try? await client.close()
            throw DriverError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
        guard let localPort = serverChannel.localAddress?.port else {
            try? await serverChannel.close()
            try? await client.close()
            throw DriverError.connectionFailed("SSH tunnel has no local port")
        }
        let socketDirectory: String
        let socketChannel: Channel
        do {
            socketDirectory = try makeSocketDirectory()
            do {
                socketChannel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .childChannelInitializer(forward)
                    .bind(unixDomainSocketPath: socketPath(in: socketDirectory)).get()
            } catch {
                try? FileManager.default.removeItem(atPath: socketDirectory)
                throw error
            }
        } catch {
            try? await serverChannel.close()
            try? await client.close()
            throw DriverError.connectionFailed("SSH tunnel socket bind failed: \(error)")
        }
        return SSHTunnel(
            client: client, serverChannel: serverChannel, localPort: localPort,
            socketChannel: socketChannel, socketDirectory: socketDirectory
        )
    }

    public func close() async {
        try? await serverChannel.close()
        try? await socketChannel.close()
        try? FileManager.default.removeItem(atPath: socketDirectory)
        try? await client.close()
    }

    /// A new directory only this user can enter, for the tunnel's socket,
    /// so the socket adds no route for another local user. It closes no
    /// route either: the tunnel's TCP port on 127.0.0.1 accepts every local
    /// user, as it did before the socket existed. The name is short because a
    /// socket path holds at most 104 bytes on macOS (`sun_path` in
    /// sys/un.h), and the sandboxed app's temporary directory already takes
    /// about 70 of them.
    static func makeSocketDirectory(in base: String = NSTemporaryDirectory()) throws -> String {
        let name = "bt-" + UUID().uuidString.prefix(8).lowercased()
        let directory = (base as NSString).appendingPathComponent(name)
        guard mkdir(directory, 0o700) == 0 else {
            throw DriverError.connectionFailed("Could not create \(directory): \(String(cString: strerror(errno)))")
        }
        return directory
    }

    static func socketPath(in directory: String) -> String {
        (directory as NSString).appendingPathComponent("s")
    }

    // MARK: - Authentication

    static func authMethod(for ssh: SSHConfig) async throws -> SSHAuthenticationMethod {
        if let keyPath = ssh.privateKeyPath, !keyPath.isEmpty {
            let key = try await loadPrivateKey(atPath: keyPath, passphrase: ssh.keyPassphrase)
            do {
                return try CitadelPrivateKey(key).authenticationMethod(username: ssh.username)
            } catch let error as SSHKeyError {
                throw DriverError.connectionFailed("SSH: \(error.userMessage)")
            }
        }
        guard let password = ssh.password else {
            throw DriverError.connectionFailed("SSH: missing password or private key")
        }
        return .passwordBased(username: ssh.username, password: password)
    }

    /// Reads and decodes a private key file (OpenSSH format, or PKCS#1, SEC1
    /// or PKCS#8 PEM) entirely in this process, so no other process ever
    /// sees the key or its passphrase.
    static func loadPrivateKey(atPath keyPath: String, passphrase: String?) async throws -> SSHPrivateKey {
        let path = (keyPath as NSString).expandingTildeInPath
        return try await decodeOffTheCallersActor {
            try withKeyFile(atPath: path, displayPath: keyPath) { bytes in
                // Borrows the buffer, which is wiped when `withKeyFile` returns.
                let file = Data(
                    bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!),
                    count: bytes.count, deallocator: .none)
                return try SSHPrivateKey.decode(fileContents: file, passphrase: passphrase)
            }
        }
    }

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

    /// Key files are decoded one at a time on this queue.
    ///
    /// An encrypted OpenSSH key runs the bcrypt KDF: about a quarter of a
    /// second at the 32 rounds `ssh-keygen` writes by default, and hours at
    /// the 2^20 rounds OpenSSH accepts at most. The KDF is C code that cannot
    /// be interrupted, so it must not run on Swift's cooperative thread pool,
    /// which has one thread per core and would lose one for as long as the
    /// KDF runs. A serial queue keeps repeated connection attempts from
    /// occupying a thread each; the cost is that a key with a very high
    /// round count delays every key load after it until its KDF ends.
    private static let keyDecodingQueue = DispatchQueue(label: "dev.berrydb.tunnel.key-decoding", qos: .userInitiated)

    /// Runs `decode` on `keyDecodingQueue`. A cancelled caller returns at once
    /// with `CancellationError`: work not yet started is skipped, and work
    /// already running finishes on the queue and its result is dropped,
    /// which wipes a decoded key's secret buffers.
    static func decodeOffTheCallersActor<Value: Sendable>(
        _ decode: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let job = KeyDecodingJob<Value>()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard job.start(continuation) else { return }
                    keyDecodingQueue.async {
                        guard job.isWaiting else { return }
                        job.complete(Result { try decode() })
                    }
                }
            } onCancel: {
                job.cancel()
            }
        } catch let error as SSHKeyError {
            throw DriverError.connectionFailed("SSH: \(error.userMessage)")
        }
    }
}

/// The one-time handoff between a key decode on `keyDecodingQueue` and the
/// task waiting for it. Whichever of completion and cancellation comes
/// first resumes the task; the other is ignored. Cancellation can arrive
/// before the continuation exists, so that case is recorded and the task
/// resumes as soon as it would have started waiting.
private final class KeyDecodingJob<Value: Sendable>: @unchecked Sendable {
    private enum State {
        case notStarted
        case cancelledBeforeStart
        case waiting(CheckedContinuation<Value, any Error>)
        case finished
    }

    private let lock = NSLock()
    private var state = State.notStarted

    /// Returns false, after resuming the continuation with
    /// `CancellationError`, when the task was cancelled before it got here.
    func start(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        lock.lock()
        if case .cancelledBeforeStart = state {
            state = .finished
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return false
        }
        state = .waiting(continuation)
        lock.unlock()
        return true
    }

    var isWaiting: Bool {
        lock.withLock {
            if case .waiting = state { return true }
            return false
        }
    }

    func complete(_ result: Result<Value, any Error>) {
        lock.lock()
        guard case .waiting(let continuation) = state else {
            lock.unlock()
            return
        }
        state = .finished
        lock.unlock()
        continuation.resume(with: result)
    }

    func cancel() {
        lock.lock()
        switch state {
        case .notStarted:
            state = .cancelledBeforeStart
            lock.unlock()
        case .waiting(let continuation):
            state = .finished
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        case .cancelledBeforeStart, .finished:
            lock.unlock()
        }
    }
}
