import BerryMCPServer
import BerryMCPTransport
import Darwin
import Dispatch
import Foundation
import Synchronization

/// Why a relay could not start.
public enum MCPRelayError: Error, Equatable, CustomStringConvertible {
    /// The socket path does not fit in `sockaddr_un.sun_path`.
    case socketPathTooLong(bytes: Int, limit: Int)
    /// Another server holds the socket path, such as a second instance of
    /// the app; its socket file is left in place.
    case alreadyListening
    /// The peer requirement is not valid code signing requirement text.
    case invalidPeerRequirement
    /// A system call failed with `errno`.
    case system(String, Int32)

    public var description: String {
        switch self {
        case let .socketPathTooLong(bytes, limit):
            "the socket path is \(bytes) bytes long, more than the \(limit) a Unix socket address holds"
        case .alreadyListening:
            "another process already serves the socket"
        case .invalidPeerRequirement:
            "the peer requirement is not a valid code signing requirement"
        case let .system(call, code):
            "\(call) failed: \(String(cString: strerror(code)))"
        }
    }
}

/// What the relay serves one connection with.
public struct MCPRelaySession: Sendable {
    public let dependencies: BerryMCPServerFactory.Dependencies
    /// Runs once the session has ended, after its server stopped, on every
    /// path; `MCPRelayServer.stop()` waits for it. Live reads still in
    /// flight are cancelled here: the SDK server does not cancel the tasks
    /// of requests it is still handling when it stops (`stop` in Server.swift
    /// of swift-sdk 0.12.1).
    public let onEnd: @Sendable () async -> Void

    public init(dependencies: BerryMCPServerFactory.Dependencies, onEnd: @escaping @Sendable () async -> Void = {}) {
        self.dependencies = dependencies
        self.onEnd = onEnd
    }
}

/// Serves MCP sessions to berrydb-mcp helpers that connect to a Unix socket.
///
/// Each connection is checked against the peer requirement, then sends one
/// handshake line (`RelayHandshake`) and receives one answer line; after
/// that it carries newline-delimited MCP messages both ways, served by its
/// own server from `BerryMCPServerFactory`, so requests from the host to the
/// app and from the app to the host, such as `roots/list`, travel as they do
/// over standard input and output.
///
/// Nothing runs on the main actor, and nothing polls. Connections are
/// accepted by a dispatch source. The peer check and the handshake, which
/// block, run on a dedicated queue with a receive timeout, at most
/// `Limits.handshakes` at a time, so silent clients cannot hold an unbounded
/// number of threads. A session then reads and writes through dispatch
/// sources (`RelaySocketTransport`).
///
/// Invariant: a connection's descriptor is closed exactly once, by
/// `finish`, and only after its transport has stopped reading and writing.
/// `stop()` shuts the descriptors down under the same lock, so it never
/// touches a descriptor number that was closed and reused.
///
/// `@unchecked Sendable`: the mutable state is behind `state`; the other
/// stored properties are immutable, and a dispatch source may be cancelled
/// from any thread (https://developer.apple.com/documentation/dispatch/dispatchsourceprotocol/cancel()).
public final class MCPRelayServer: @unchecked Sendable {
    public typealias MakeSession = @Sendable (RelayHandshake) async throws -> MCPRelaySession

    /// Bounds on what clients can make the app hold.
    struct Limits: Sendable {
        /// Connections in the peer check or handshake at once, each holding
        /// a thread for up to `handshakeTimeout`.
        var handshakes = 8
        /// Connections at once, handshakes included. A host runs one helper
        /// per configured server entry, so real use stays in single digits.
        var sessions = 64
        /// Bytes queued for a host that does not read. One tool reply is at
        /// most about 1 MiB (`MCPResultLimits.maximumSerializedBytes` of a
        /// live read, an estimated 512 KB for a schema page), so 16 MiB is
        /// many replies behind; past it the session ends rather than letting
        /// memory grow without limit.
        var queuedWriteBytes = 16 * 1024 * 1024
        /// Bytes of one incoming message, for the same reason.
        var lineBytes = 16 * 1024 * 1024
    }

    private struct State {
        var stopped = false
        var nextConnection = 0
        var connections: [Int: Int32] = [:]
        var handshaking = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    /// How long a connection may take to send its handshake line.
    static var handshakeTimeout: timeval { timeval(tv_sec: 10, tv_usec: 0) }

    private let state = Mutex(State())
    private let socket: RelaySocket.Listener
    private let peerCheck: RelayPeerCheck?
    private let makeSession: MakeSession
    private let limits: Limits
    private let acceptSource: any DispatchSourceRead
    private let handshakeQueue = DispatchQueue(label: "dev.berrydb.mcp-relay.handshake", attributes: .concurrent)

    private init(
        socket: RelaySocket.Listener, peerCheck: RelayPeerCheck?, makeSession: @escaping MakeSession,
        limits: Limits, acceptSource: any DispatchSourceRead
    ) {
        self.socket = socket
        self.peerCheck = peerCheck
        self.makeSession = makeSession
        self.limits = limits
        self.acceptSource = acceptSource
    }

    /// Listens at `socketURL` and serves each connection with the session
    /// `makeSession` builds from its handshake.
    ///
    /// - Parameter peerRequirement: Code signing requirement text the
    ///   connecting process must meet; a connection that fails it is closed
    ///   without a reply. Nil admits any process of the same user, which the
    ///   socket file's mode 0600 already limits it to; only tests and debug
    ///   builds pass nil.
    /// - Parameter peerTeamIdentifier: When non-nil, the connecting process
    ///   must also be signed by this team. Ignored when `peerRequirement` is
    ///   nil.
    /// - Throws: `MCPRelayError`. A live server at the same path is left
    ///   alone (`alreadyListening`); a socket file nobody listens on is
    ///   replaced.
    public static func start(
        socketURL: URL, peerRequirement: String?, peerTeamIdentifier: String?, makeSession: @escaping MakeSession
    ) throws -> MCPRelayServer {
        try start(
            socketURL: socketURL, peerRequirement: peerRequirement, peerTeamIdentifier: peerTeamIdentifier,
            limits: Limits(), makeSession: makeSession
        )
    }

    static func start(
        socketURL: URL, peerRequirement: String?, peerTeamIdentifier: String?, limits: Limits,
        makeSession: @escaping MakeSession
    ) throws -> MCPRelayServer {
        let peerCheck = try peerRequirement.map { try RelayPeerCheck(requirement: $0, teamIdentifier: peerTeamIdentifier) }
        let socket = try RelaySocket.listen(at: socketURL.path)
        let listener = socket.descriptor
        let source = DispatchSource.makeReadSource(
            fileDescriptor: listener, queue: DispatchQueue(label: "dev.berrydb.mcp-relay.accept")
        )
        let server = MCPRelayServer(
            socket: socket, peerCheck: peerCheck, makeSession: makeSession, limits: limits, acceptSource: source
        )
        source.setEventHandler { [weak server] in
            server?.acceptPending(on: listener)
        }
        source.setCancelHandler {
            close(listener)
        }
        source.resume()
        return server
    }

    /// Stops accepting, removes the socket file if it is still the one this
    /// server created, ends every session and returns once each has ended,
    /// its `onEnd` included.
    public func stop() async {
        let first = state.withLock { state in
            guard !state.stopped else { return false }
            state.stopped = true
            for descriptor in state.connections.values {
                shutdown(descriptor, SHUT_RDWR)
            }
            return true
        }
        if first {
            acceptSource.cancel()
            socket.release()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ended = state.withLock { state in
                guard state.connections.isEmpty else {
                    state.waiters.append(continuation)
                    return false
                }
                return true
            }
            if ended { continuation.resume() }
        }
    }

    private func acceptPending(on listener: Int32) {
        while true {
            let descriptor = accept(listener, nil, nil)
            if descriptor < 0 {
                if errno == EINTR { continue }
                // EAGAIN: nothing left to accept until the source fires again.
                return
            }
            guard let connection = register(descriptor) else {
                close(descriptor)
                continue
            }
            handshakeQueue.async { [self] in
                admit(descriptor, connection: connection)
            }
        }
    }

    /// Records a new connection, or returns nil when the server is stopped
    /// or at a limit; the caller then closes it without a reply.
    private func register(_ descriptor: Int32) -> Int? {
        // An accepted socket inherits O_NONBLOCK from the listener (accept(2)),
        // and the handshake is read with blocking calls bounded by a timeout.
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return nil }
        // A host that disconnects while a response is being written would
        // otherwise raise SIGPIPE, whose default action ends the app. A host
        // that closed before the accept leaves a socket that refuses the
        // option with EINVAL (observed on macOS 27.3) yet still yields the
        // handshake it sent. Without a peer check, as in a debug build, the
        // reply to that handshake would raise SIGPIPE; such a socket is
        // closed unanswered instead.
        var on: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            return nil
        }
        var timeout = Self.handshakeTimeout
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return state.withLock { state in
            guard !state.stopped,
                  state.handshaking < limits.handshakes,
                  state.connections.count < limits.sessions
            else { return nil }
            let connection = state.nextConnection
            state.nextConnection += 1
            state.connections[connection] = descriptor
            state.handshaking += 1
            return connection
        }
    }

    /// Checks the peer and reads the handshake; blocks, so it runs on the
    /// handshake queue.
    private func admit(_ descriptor: Int32, connection: Int) {
        let handshake = handshake(on: descriptor)
        state.withLock { $0.handshaking -= 1 }
        guard let handshake else {
            finish(descriptor, connection: connection)
            return
        }
        Task {
            await serve(descriptor, connection: connection, handshake: handshake)
        }
    }

    private func handshake(on descriptor: Int32) -> RelayHandshake? {
        if let peerCheck, !peerCheck.admits(descriptor) { return nil }
        do {
            return try RelayHandshake.read(from: descriptor)
        } catch let error as RelayHandshakeError {
            if error != .endOfStream {
                Self.write(RelayHandshake.refusedLine(error), to: descriptor)
            }
            return nil
        } catch {
            return nil
        }
    }

    private func serve(_ descriptor: Int32, connection: Int, handshake: RelayHandshake) async {
        let session: MCPRelaySession
        do {
            session = try await makeSession(handshake)
        } catch {
            Self.write(RelayHandshake.refusedLine("the session could not start"), to: descriptor)
            finish(descriptor, connection: connection)
            return
        }
        if Self.write(RelayHandshake.acceptedLine, to: descriptor) {
            let transport = RelaySocketTransport(
                descriptor: descriptor,
                maximumQueuedBytes: limits.queuedWriteBytes,
                maximumLineBytes: limits.lineBytes
            )
            let (server, start) = await BerryMCPServerFactory.makeServer(session.dependencies)
            do {
                try await start(HostCompatibleTransport(base: transport))
                // Ends when the host closes the connection, the transport
                // ends the session, or `stop()` shuts it down; each finishes
                // the receive stream.
                await server.waitUntilCompleted()
            } catch {}
            // Stopping the server disconnects the transport and fails pending
            // requests to the host, such as `roots/list`. The transport's
            // own disconnect returns only once its dispatch sources are
            // cancelled, so nothing reads or writes the descriptor after it.
            await server.stop()
            await transport.disconnect()
        }
        await session.onEnd()
        finish(descriptor, connection: connection)
    }

    private func finish(_ descriptor: Int32, connection: Int) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.connections[connection] = nil
            close(descriptor)
            guard state.connections.isEmpty else { return [] }
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Writes `data` whole to the blocking socket; false if it failed, after
    /// at most the send timeout per call.
    @discardableResult
    private static func write(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }
}
