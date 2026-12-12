import BerryMCPServer
import Darwin
import Dispatch
import Foundation
import Synchronization
import System

/// Why a relay could not start.
public enum MCPRelayError: Error, Equatable, CustomStringConvertible {
    /// The socket path does not fit in `sockaddr_un.sun_path`.
    case socketPathTooLong(bytes: Int, limit: Int)
    /// Another server answers on the socket path, such as a second instance
    /// of the app; its socket file is left in place.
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

/// Serves MCP sessions to berrydb-mcp helpers that connect to a Unix socket.
///
/// Each connection is checked against the peer requirement, then sends one
/// handshake line (`RelayHandshake`) and receives one answer line; after
/// that it carries newline-delimited MCP messages both ways, served by its
/// own server from `BerryMCPServerFactory`, so requests from the host to the
/// app and from the app to the host, such as `roots/list`, travel as they do
/// over standard input and output.
///
/// Nothing runs on the main actor. Connections are accepted by a dispatch
/// source, never by a thread blocked in `accept`. The peer check and the
/// handshake, which block, run on a dispatch thread per connection with a
/// receive timeout, outside the Swift concurrency pool, so a client that
/// connects and stays silent holds neither the pool nor other connections.
///
/// Invariant: a connection's descriptor is closed exactly once, by
/// `finish`, and only after its transport can no longer read or write it.
/// `stop()` shuts the descriptors down under the same lock, so it never
/// touches a descriptor number that was closed and reused.
///
/// `@unchecked Sendable`: the mutable state is behind `state`; the other
/// stored properties are immutable, and a dispatch source may be cancelled
/// from any thread (https://developer.apple.com/documentation/dispatch/dispatchsourceprotocol/cancel()).
public final class MCPRelayServer: @unchecked Sendable {
    public typealias MakeDependencies = @Sendable (RelayHandshake) async throws -> BerryMCPServerFactory.Dependencies

    private struct State {
        var stopped = false
        var nextConnection = 0
        var connections: [Int: Int32] = [:]
    }

    /// How long a connection may take to send its handshake line.
    static var handshakeTimeout: timeval { timeval(tv_sec: 10, tv_usec: 0) }

    private let state = Mutex(State())
    private let path: String
    private let file: RelaySocket.FileIdentity
    private let peerCheck: RelayPeerCheck?
    private let makeDependencies: MakeDependencies
    private let acceptSource: any DispatchSourceRead

    private init(
        path: String, file: RelaySocket.FileIdentity, peerCheck: RelayPeerCheck?,
        makeDependencies: @escaping MakeDependencies, acceptSource: any DispatchSourceRead
    ) {
        self.path = path
        self.file = file
        self.peerCheck = peerCheck
        self.makeDependencies = makeDependencies
        self.acceptSource = acceptSource
    }

    /// Listens at `socketURL` and serves each connection with the
    /// dependencies `makeDependencies` builds from its handshake.
    ///
    /// - Parameter peerRequirement: Code signing requirement text the
    ///   connecting process must meet; a connection that fails it is closed
    ///   without a reply. Nil admits any process of the same user, which the
    ///   socket file's mode 0600 already limits it to; only tests and debug
    ///   builds pass nil.
    /// - Throws: `MCPRelayError`. A live server at the same path is left
    ///   alone (`alreadyListening`); a socket file nobody listens on is
    ///   replaced.
    public static func start(
        socketURL: URL, peerRequirement: String?, makeDependencies: @escaping MakeDependencies
    ) throws -> MCPRelayServer {
        let peerCheck = try peerRequirement.map(RelayPeerCheck.init(requirement:))
        let path = socketURL.path
        let (listener, file) = try RelaySocket.listen(at: path)
        let source = DispatchSource.makeReadSource(
            fileDescriptor: listener, queue: DispatchQueue(label: "dev.berrydb.mcp-relay.accept")
        )
        let server = MCPRelayServer(
            path: path, file: file, peerCheck: peerCheck, makeDependencies: makeDependencies, acceptSource: source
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

    /// Stops accepting, ends every session, and removes the socket file if
    /// it is still the one this server created. Sessions end asynchronously:
    /// each sees end of input, stops its server and closes its descriptor.
    public func stop() {
        let first = state.withLock { state in
            guard !state.stopped else { return false }
            state.stopped = true
            for descriptor in state.connections.values {
                shutdown(descriptor, SHUT_RDWR)
            }
            return true
        }
        guard first else { return }
        acceptSource.cancel()
        if RelaySocket.FileIdentity(path: path) == file {
            unlink(path)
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
                return
            }
            DispatchQueue.global().async { [self] in
                admit(descriptor, connection: connection)
            }
        }
    }

    private func register(_ descriptor: Int32) -> Int? {
        // An accepted socket inherits O_NONBLOCK from the listener (accept(2)),
        // and the handshake is read with blocking calls bounded by a timeout.
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return nil }
        // A host that disconnects while a response is being written would
        // otherwise raise SIGPIPE, whose default action ends the app.
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = Self.handshakeTimeout
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return state.withLock { state in
            guard !state.stopped else { return nil }
            let connection = state.nextConnection
            state.nextConnection += 1
            state.connections[connection] = descriptor
            return connection
        }
    }

    /// Checks the peer and reads the handshake; blocks, so it runs on a
    /// dispatch thread.
    private func admit(_ descriptor: Int32, connection: Int) {
        if let peerCheck, !peerCheck.admits(descriptor) {
            finish(descriptor, connection: connection)
            return
        }
        let handshake: RelayHandshake
        do {
            handshake = try RelayHandshake.read(from: descriptor)
        } catch {
            if let error = error as? RelayHandshakeError, error != .endOfStream {
                Self.write(RelayHandshake.refusedLine(error), to: descriptor)
            }
            finish(descriptor, connection: connection)
            return
        }
        // The MCP transport reads without a timeout: a session stays open
        // for as long as the host keeps it.
        var none = timeval()
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        Task {
            await serve(descriptor, connection: connection, handshake: handshake)
        }
    }

    private func serve(_ descriptor: Int32, connection: Int, handshake: RelayHandshake) async {
        let dependencies: BerryMCPServerFactory.Dependencies
        do {
            dependencies = try await makeDependencies(handshake)
        } catch {
            Self.write(RelayHandshake.refusedLine("the session could not start"), to: descriptor)
            finish(descriptor, connection: connection)
            return
        }
        guard Self.write(RelayHandshake.acceptedLine, to: descriptor) else {
            finish(descriptor, connection: connection)
            return
        }
        let transport = HostCompatibleStdioTransport(
            input: FileDescriptor(rawValue: descriptor), output: FileDescriptor(rawValue: descriptor)
        )
        let (server, start) = await BerryMCPServerFactory.makeServer(dependencies)
        do {
            try await start(transport)
            // Ends when the host closes the connection or `stop()` shuts it
            // down; either way the transport reads end of input.
            await server.waitUntilCompleted()
        } catch {}
        // A request still being handled may write its response after the
        // receive loop ended. Shutting the socket down fails that write with
        // EPIPE instead of letting it wait for a host that reads no more;
        // stopping the server disconnects the transport and fails pending
        // requests to the host, such as `roots/list`.
        shutdown(descriptor, SHUT_RDWR)
        await server.stop()
        await transport.waitForPendingWrites()
        finish(descriptor, connection: connection)
    }

    private func finish(_ descriptor: Int32, connection: Int) {
        state.withLock { state in
            state.connections[connection] = nil
            close(descriptor)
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
