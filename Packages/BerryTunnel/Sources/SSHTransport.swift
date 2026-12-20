import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// How the tunnel signs in to an SSH server. A key is decoded in this
/// process before any engine sees it, so its passphrase never reaches an
/// engine at all.
enum SSHCredential: Sendable {
    case password(String)
    case privateKey(SSHPrivateKey)
}

/// How often an engine asks the server whether it is still there, and how
/// many unanswered asks end the connection: `ServerAliveInterval` and
/// `ServerAliveCountMax` in ssh_config(5), or keepalive@openssh.com
/// asks in the in-process engine (`KeepAliveHandler`). A connection that
/// ends this way is reported through `SSHTransport.onDisconnect`.
struct SSHKeepAlive: Sendable, Equatable {
    let interval: Duration
    let maxMissed: Int
}

/// Why an open tunnel's SSH connection ended other than through
/// `SSHTunnel.close()`. There is no reconnect: every local connection made
/// after the end is closed at once, and a new tunnel has to be opened.
public enum SSHTunnelEnd: Sendable, Equatable {
    /// The server started a key exchange after the sign-in, which the
    /// in-process engine refuses (`InitialKeyExchangeOnly` says why).
    case serverStartedKeyExchange
    /// The server answered none of the last keepalives (`SSHKeepAlive`).
    case keepAliveUnanswered
    /// The server or the network closed the connection, the connection
    /// broke, or the system ssh exited.
    case connectionClosed

    /// A sentence for the person using the tunnel, saying what ended it and
    /// what to do, in English. The app's workspace shows its own localized
    /// sentences; this one is for an owner without them, such as the MCP
    /// helper, which opens tunnels of its own.
    public var message: String {
        switch self {
        case .serverStartedKeyExchange:
            "The SSH server started a new key exchange, which this connection does not support yet; "
                + "reconnect to continue."
        case .keepAliveUnanswered:
            "The SSH server stopped answering keepalive messages, so the connection was closed; "
                + "reconnect to continue."
        case .connectionClosed:
            "The SSH server or the network closed the connection; reconnect to continue."
        }
    }
}

/// What ended a connection on its own, recorded by the part of the pipeline
/// that ends it, before it closes the connection, so the reason is there
/// when `SSHTransport.onDisconnect` runs. The first record wins: a jump
/// host's connection that ends takes the connections behind it down too,
/// and those ends are its consequence. One recorder belongs to one route.
final class SSHConnectionEndRecorder: Sendable {
    private let reason = NIOLockedValueBox<SSHTunnelEnd?>(nil)

    func record(_ end: SSHTunnelEnd) {
        reason.withLockedValue { if $0 == nil { $0 = end } }
    }

    var recorded: SSHTunnelEnd? { reason.withLockedValue { $0 } }
}

/// The SSH server a transport connects to, with what it signs in with and
/// the store that pins the server's host key.
struct SSHHop: Sendable {
    let host: String
    let port: Int
    let username: String
    let credential: SSHCredential
    let knownHosts: KnownHostsStore
    /// nil leaves liveness to TCP and the server. Tunnels ask for
    /// `SSHKeepAlive.standard`.
    var keepAlive: SSHKeepAlive? = nil
}

/// The host and port behind the hop that every channel of a transport
/// reaches. One tunnel forwards to one target, so an engine learns it when
/// it connects: an engine that runs `ssh -L` must name the target when the
/// process starts, and failing to set up that forward has to fail the
/// connect, as a refused key or a changed host key does.
struct SSHForwardTarget: Sendable, Equatable {
    let host: String
    let port: Int
}

/// An SSH connection that forwards TCP connections to targets behind it.
///
/// `SSHTunnel` owns the local listeners and puts them in front of whatever
/// transport an engine returns, so drivers only ever see 127.0.0.1 and a
/// Unix socket. Each accepted local connection asks the transport for one
/// forwarded channel.
protocol SSHTransport: AnyObject, Sendable {
    /// Opens one connection to the target the transport was connected for
    /// and runs `initializer` on its channel before any byte from the target is
    /// read, so a target that speaks first loses nothing. The channel reads
    /// and writes raw `ByteBuffer`s and reports the target's end of input as
    /// `ChannelEvent.inputClosed`, which `GlueHandler` passes on.
    ///
    /// An in-process engine returns an SSH direct-tcpip child channel. An
    /// engine that runs another program can return a socket channel
    /// connected to the local endpoint that program forwards from; the
    /// contract is the same. Such a channel must set
    /// `ChannelOptions.allowRemoteHalfClosure` to true: without it NIO closes
    /// a socket channel completely at end of input instead of sending
    /// `inputClosed`, and a target that half-closes then never receives what
    /// the client still writes. The in-process engine sets the option on its
    /// direct-tcpip channels (`NIOSSHTransport.openChannel`).
    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws

    /// Whether the SSH connection is still up. Reading it sends nothing to
    /// the server.
    var isConnected: Bool { get }

    /// Runs `handler` once when the connection ends for any reason: the
    /// server or the network dropping it, missed keepalives, or `close()`.
    /// A handler added after the end runs at once. An engine that runs
    /// another program reports that program exiting here.
    func onDisconnect(_ handler: @escaping @Sendable () -> Void)

    /// Why the connection ended, read once `onDisconnect` has run for an
    /// end `close()` did not cause.
    var endReason: SSHTunnelEnd { get }

    func close() async
}

/// Connects transports of one kind.
protocol SSHTransportEngine: Sendable {
    /// Connects and signs in to each of `jumps` in order and then to `hop`,
    /// for channels to `target`: the first server is reached over TCP from
    /// this machine, and each next one through a direct-tcpip channel of
    /// the one before, as OpenSSH's `ProxyJump` does. Each server's host
    /// key is checked against its own `knownHosts` entry, under the host
    /// and port that server is reached at. Throws `DriverError`:
    /// `sshHostKeyChanged` when a key differs from the pinned one,
    /// `connectionFailed` otherwise, its message naming the server that
    /// failed when there are jump hosts (`SSHRoute`).
    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport
}

extension SSHTransportEngine {
    /// Connects to `hop` directly, with no jump host.
    func connect(to hop: SSHHop, forwardingTo target: SSHForwardTarget) async throws -> any SSHTransport {
        try await connect(through: [], to: hop, forwardingTo: target)
    }
}

/// How errors name the servers of a route with jump hosts. A route without
/// any names no server, so its messages read as they always have.
enum SSHRoute {
    /// "jump host 2 (edge.example:22)", or "SSH host (bastion:22)" for the
    /// last server; nil when `count` is 1.
    static func label(index: Int, count: Int, hop: SSHHop) -> String? {
        label(index: index, count: count, host: hop.host, port: hop.port)
    }

    static func label(index: Int, count: Int, host: String, port: Int) -> String? {
        guard count > 1 else { return nil }
        let address = "\(host):\(port)"
        return index == count - 1 ? "SSH host (\(address))" : "jump host \(index + 1) (\(address))"
    }

    /// Refuses an IPv6 interface zone (`fe80::1%en0`) on any server after
    /// the first. The server before it opens the connection to it, with
    /// `ssh -W` of the system ssh or a direct-tcpip channel of the
    /// in-process engine, and a zone names an interface of this Mac, which
    /// means nothing there; the forwarding target is refused one for the
    /// same reason (`SystemSSHConfig.forwardTarget`).
    static func refuseZonesBehindJumps(_ route: [SSHHop]) throws {
        for index in route.indices.dropFirst() {
            let server = route[index]
            guard let percent = server.host.firstIndex(of: "%") else { continue }
            let zone = server.host[percent...]
            let before = label(index: index - 1, count: route.count, hop: route[index - 1]) ?? ""
            throw naming(
                DriverError.connectionFailed(
                    "SSH: the interface zone \(zone) means something only on this Mac, and \(before) connects to "
                        + "this address; remove the zone"),
                label: label(index: index, count: route.count, hop: server))
        }
    }

    /// `error` with its "SSH: " message prefixed by `label`, as
    /// "SSH, jump host 2 (edge.example:22): …". Other errors, among them
    /// `sshHostKeyChanged`, which names the host and port itself, pass
    /// unchanged.
    static func naming(_ error: any Error, label: String?) -> any Error {
        guard let label, case DriverError.connectionFailed(let message) = error else { return error }
        let detail = message.hasPrefix("SSH: ") ? String(message.dropFirst("SSH: ".count)) : message
        return DriverError.connectionFailed("SSH, \(label): \(detail)")
    }
}

/// Runs each handler once when a connection ends, handlers added after the
/// end included, however many times the end is reported.
final class DisconnectSignal: Sendable {
    private let state = NIOLockedValueBox((ended: false, handlers: [@Sendable () -> Void]()))

    func observe(_ handler: @escaping @Sendable () -> Void) {
        let ended = state.withLockedValue { state in
            if !state.ended { state.handlers.append(handler) }
            return state.ended
        }
        if ended { handler() }
    }

    func fire() {
        let handlers = state.withLockedValue { state -> [@Sendable () -> Void] in
            guard !state.ended else { return [] }
            state.ended = true
            defer { state.handlers = [] }
            return state.handlers
        }
        for handler in handlers { handler() }
    }
}

/// Chooses the engine for a route. SwiftNIO SSH, in this process, is the
/// default. A route where any server signs in with an RSA key, which
/// SwiftNIO SSH cannot sign with, runs on the system ssh as a whole; so
/// does a route that signs in with keys only when one of its servers turns
/// out to share no algorithm with SwiftNIO SSH (`NIOSSHEngine.fallback`).
/// Without the supervisor, the case of a build that does not bundle it,
/// both fail with an error saying so. The system ssh signs in with keys
/// only, so a route that mixes an RSA key with a password fails there,
/// naming the server with the password.
enum SSHTransportPolicy {
    static func engine(
        for hop: SSHHop, jumps: [SSHHop] = [], target: SSHForwardTarget,
        supervisor: URL? = SystemSSHEngine.bundledSupervisor()
    ) -> any SSHTransportEngine {
        let system = supervisor.map { SystemSSHEngine(supervisor: $0) }
        let needsSystem = (jumps + [hop]).contains { hop in
            if case .privateKey(let key) = hop.credential, case .rsa = key.material { return true }
            return false
        }
        if needsSystem, let system {
            return system
        }
        return NIOSSHEngine(fallback: system)
    }
}
