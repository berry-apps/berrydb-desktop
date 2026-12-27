import BerryDriverKit
import Darwin
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import os

/// The local ends of a tunnel. Each accepted connection is checked once,
/// before anything is read from it or an SSH channel is opened for it, and
/// closed when it comes from a process the listener is not for.
enum SSHTunnelListener {
    /// Pipes an accepted connection through the tunnel.
    typealias Forward = @Sendable (Channel) -> EventLoopFuture<Void>

    struct ForeignConnection: Error {}

    /// A listener on a Unix domain socket at `path`, for this process, and
    /// the address to dial. On a volume that numbers its files, which that of
    /// the user's folders does, the address leads to this socket only.
    static func socket(at path: String, forward: @escaping Forward) async throws -> (channel: Channel, address: String) {
        let descriptor = try SSHLocalSocket.listen(at: path)
        let address = SSHLocalSocket.numberedPath(of: path) ?? path
        do {
            try requireOwn(descriptor, at: address)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
        let listener = bootstrap(admits: isFromThisProcess, forward: forward)
        return (try await listener.withBoundSocket(descriptor).get(), address)
    }

    /// Checks that `address` leads to the socket `listener` and not to one
    /// that took its place before its number was read.
    private static func requireOwn(_ listener: Int32, at address: String) throws {
        let connection = try SSHLocalSocket.connect(to: address)
        defer { Darwin.close(connection) }
        guard SSHLocalSocket.peer(of: connection) == getpid() else { throw ForeignConnection() }
        // Takes the connection off the queue, so that it is not forwarded.
        let accepted = Darwin.accept(listener, nil, nil)
        if accepted >= 0 { Darwin.close(accepted) }
    }

    /// A listener on a free port of 127.0.0.1, for this process.
    static func port(forward: @escaping Forward) async throws -> Channel {
        let own = getpid()
        return try await bootstrap(admits: { SSHPortPeer(of: $0)?.isHeld(by: own) == true }, forward: forward)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0).get()
    }

    /// A socket that listens on a free port of 127.0.0.1. The caller closes it.
    static func openPort() throws -> (descriptor: Int32, port: Int) {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw IOError(errnoCode: errno, reason: "socket") }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && Darwin.listen(descriptor, 16) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard isListening else {
            let code = errno
            Darwin.close(descriptor)
            throw IOError(errnoCode: code, reason: "listen")
        }
        return (descriptor, Int(UInt16(bigEndian: address.sin_port)))
    }

    fileprivate static func bootstrap(
        admits: @escaping @Sendable (Channel) -> Bool, forward: @escaping Forward
    ) -> ServerBootstrap {
        ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                guard admits(channel) else {
                    tunnelTrace("refused a local connection of another process")
                    return channel.eventLoop.makeFailedFuture(ForeignConnection())
                }
                return forward(channel)
            }
    }

    /// Whether this process made the connection to the Unix domain socket. No
    /// other process gets its number while it runs, so unlike in
    /// `SSHAgentPeerCheck` the number is enough. False for a connection whose
    /// other end is closed already.
    private static let isFromThisProcess: @Sendable (Channel) -> Bool = { channel in
        let level = SocketOptionLevel(SOL_LOCAL)
        let name = SocketOptionName(LOCAL_PEERPID)
        let option = ChannelOptions.Types.SocketOption(level: level, name: name)
        let peer = try? channel.syncOptions?.getOption(option)
        return peer.map { pid_t($0) } == getpid()
    }
}

/// A port on 127.0.0.1 through a tunnel for one run of a client tool.
///
/// The arguments of the tool name the port, so it is open before the tool
/// runs. Connections wait until `admit(_:)` names the tool, and from then on
/// only those of that process are passed on. A tool that connects from
/// processes of its own, as `pg_restore --jobs` does, needs another check.
public final class SSHToolPort: Sendable {
    public let port: Int
    private let forward: SSHTunnelListener.Forward
    let state: NIOLockedValueBox<State>

    struct State {
        /// The listening socket until `admit(_:)` hands it to `listener`.
        var descriptor: Int32?
        var listener: EventLoopFuture<Channel>?
        var passedOne = false
        var refusedOne = false
        var takesAnyProcess = false
        var isClosed = false

        /// Whether a new connection is passed on. The event loop closes the
        /// listener a moment after `close()`, and one of 400 connections made
        /// right after it was still accepted.
        mutating func takes(isTool: Bool) -> Bool {
            guard !isClosed else { return false }
            if isTool { passedOne = true } else { refusedOne = true }
            return isTool
        }
    }
    private static let log = Logger(subsystem: "dev.berrydb", category: "ssh-tunnel")

    init(forward: @escaping SSHTunnelListener.Forward) throws {
        let (descriptor, port) = try SSHTunnelListener.openPort()
        self.port = port
        state = NIOLockedValueBox(State(descriptor: descriptor))
        self.forward = forward
    }

    deinit { close() }

    /// Whether connections were made and none of them was the tool's, also
    /// where macOS did not say whose they were.
    public var refusedEveryConnection: Bool { state.withLockedValue { $0.refusedOne && !$0.passedOne } }

    /// Called before the tool starts. Where macOS does not show which
    /// connections a tool makes, telling them apart would stop every run, so
    /// the port takes those of any program for as long as this tool runs.
    /// Returns whether it is for the tool only.
    @discardableResult
    public func prepare() async -> Bool { await prepare(recognizesTools: SSHToolRecognition.works) }

    func prepare(recognizesTools: () async -> Bool) async -> Bool {
        let isForToolOnly = await recognizesTools()
        state.withLockedValue { $0.takesAnyProcess = !isForToolOnly }
        if !isForToolOnly {
            Self.log.notice("""
                macOS does not show which connections a client tool makes: port \(self.port, privacy: .public) of \
                an SSH tunnel takes those of any program until the tool ends
                """)
        }
        return isForToolOnly
    }

    /// Passes on the connections of the process `tool` from now on.
    public func admit(_ tool: pid_t) {
        let takesAnyProcess = state.withLockedValue { $0.takesAnyProcess }
        let admits: @Sendable (Channel) -> Bool = { [state] channel in
            let isTool = takesAnyProcess || SSHPortPeer(of: channel)?.isHeld(by: tool) == true
            return state.withLockedValue { $0.takes(isTool: isTool) }
        }
        let bootstrap = SSHTunnelListener.bootstrap(admits: admits, forward: forward)
        state.withLockedValue { state in
            guard let descriptor = state.descriptor else { return }
            state.descriptor = nil
            state.listener = bootstrap.withBoundSocket(descriptor)
        }
    }

    /// Takes no further connection. One that is open ends with the tool.
    public func close() {
        let (descriptor, listener) = state.withLockedValue { state in
            defer { (state.descriptor, state.listener, state.isClosed) = (nil, nil, true) }
            return (state.descriptor, state.listener)
        }
        if let descriptor { Darwin.close(descriptor) }
        listener?.whenSuccess { $0.close(promise: nil) }
    }
}

extension SSHToolPort: Equatable {
    public static func == (one: SSHToolPort, other: SSHToolPort) -> Bool { one === other }
}
