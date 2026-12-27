import BerryDriverKit
import Foundation
import NIOConcurrencyHelpers
import NIOCore

/// How the tunnel signs in to an SSH server. A key is decoded in this
/// process before any engine sees it, so its passphrase never reaches an
/// engine at all.
enum SSHCredential: Sendable {
    /// Nothing is saved, and somebody is there to answer what the server asks.
    case nothing
    case password(String)
    case privateKey(SSHPrivateKey)
    /// A key of an agent, or one with a certificate.
    case identity(SSHIdentity)

    /// The key to sign in with, nil for a password. The system ssh takes
    /// nothing else.
    var systemIdentity: SSHIdentity? {
        switch self {
        case .nothing, .password: nil
        case .privateKey(let key): SSHIdentity(signer: .file(key))
        case .identity(let identity): identity
        }
    }

    /// Whether it is a key, which the system ssh can sign in with too. A
    /// password never goes to another process.
    var isKey: Bool { systemIdentity != nil }

    /// Whether a route with it starts on the system ssh
    /// (`SSHTransportPolicy`).
    var prefersSystemSSH: Bool {
        switch self {
        case .nothing, .password: false
        case .privateKey(let key): if case .rsa = key.material { true } else { false }
        case .identity: true
        }
    }
}

/// How often an engine asks the server whether it is still there, and how
/// many unanswered asks end the connection: `ServerAliveInterval` and
/// `ServerAliveCountMax` in ssh_config(5), or keepalive@openssh.com
/// asks in the in-process engine (`KeepAliveHandler`). A connection that
/// ends this way is reported through `SSHTransport.onDisconnect`.
struct SSHKeepAlive: Sendable, Equatable {
    let interval: Duration
    let maxMissed: Int
    /// How long the server has to answer `SSHTransport.probe`. The regular
    /// asks take about a minute to find a connection dead, and every
    /// statement sent on it meanwhile would hang. Wi-Fi can need several
    /// seconds after a wake, and a connection dropped too early takes the
    /// open transaction with it.
    var probeLimit = Duration.seconds(15)
    /// By when ssh has ended a connection whose server is gone:
    /// `server_alive_check()` in clientloop.c of OpenSSH 10.6p1 gives up at
    /// the first interval after `maxMissed` requests without an answer.
    var answerLimit: Duration { interval * (maxMissed + 1) }
}

/// Why a tunnel's SSH connection ended other than through
/// `SSHTunnel.close()`.
public enum SSHTunnelEnd: Sendable, Equatable {
    /// The server answered none of the last keepalives (`SSHKeepAlive`).
    case keepAliveUnanswered
    /// The server or the network closed the connection, the connection
    /// broke, or the system ssh exited.
    case connectionClosed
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
    var credential: SSHCredential
    let knownHosts: KnownHostsStore
    /// nil leaves liveness to TCP and the server. Tunnels ask for
    /// `SSHKeepAlive.standard`.
    var keepAlive: SSHKeepAlive? = nil
    /// `SSHConfig.isUsualKey`.
    var isUsualKey = false
    /// The password for a server that does not accept the key, or wants both.
    var password: String? = nil
    /// Puts the server's questions to the person, nil when nobody is there.
    var ask: SSHServerAsker? = nil
    /// Set once the in-process engine found no algorithm in common.
    var sharesNoAlgorithm = false

    /// "user@host:port"
    var address: String { SSHSecretNeeded.address(username: username, host: host, port: port) }

    /// Whether the pinned host key is an RSA key. SwiftNIO SSH 0.15.5 asks a
    /// server for no such key, so it can only be shown another one.
    var isKnownByRSAKey: Bool { knownHosts.storedKey(host: host, port: port)?.algorithm == "ssh-rsa" }

    var passwordToSend: String? {
        if case .password(let password) = credential { return password }
        return password
    }

    /// The same server for a try nobody asked for: an agent that does not
    /// sign at once may be asking the person, and is not waited for.
    func leavingThePersonAlone() -> SSHHop {
        guard case .identity(var identity) = credential, case .agent(var key) = identity.signer else { return self }
        key.limit = SSHAgentKey.limitWithoutThePerson
        identity.signer = .agent(key)
        var hop = self
        hop.credential = .identity(identity)
        return hop
    }
}

/// The host and port behind the hop that a tunnel forwards to. An engine
/// learns the first tunnel's when it connects: an engine that runs `ssh -L`
/// must name the target when the process starts, and failing to set up that
/// forward has to fail the connect, as a refused key or a changed host key
/// does.
struct SSHForwardTarget: Sendable, Hashable {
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
    /// Opens one connection to `target`, which is `onlyTarget` where that is
    /// not nil, and runs `initializer` on its channel before any byte from the target is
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
    func openChannel(
        to target: SSHForwardTarget, initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws

    /// The one target the transport reaches, nil when it reaches any.
    var onlyTarget: SSHForwardTarget? { get }

    /// Opens the way to `target` before its first channel, for an engine
    /// that needs one. Where it throws, another connection can still reach
    /// the target.
    func prepare(for target: SSHForwardTarget) async throws

    /// Closes the ways to the targets that are not in use. `isUsed` is asked
    /// at the moment a way is taken off, so one that a tunnel has just come
    /// for stays.
    func closeWays(unless isUsed: @Sendable (SSHForwardTarget) -> Bool) async

    /// Whether the SSH connection is still up. Reading it sends nothing to
    /// the server.
    var isConnected: Bool { get }

    /// Runs `handler` once when the connection ends for any reason: the
    /// server or the network dropping it, missed keepalives, or `close()`.
    /// A handler added after the end runs at once. An engine that runs
    /// another program reports that program exiting here.
    func onDisconnect(_ handler: @escaping @Sendable () -> Void)

    /// Asks the server at once whether it is there and ends the connection
    /// when no answer comes soon. Called when the Mac woke or changed its
    /// network.
    func probe()

    /// What protects the connection to each server of the route, empty when
    /// it is not known.
    var algorithms: [SSHServerAlgorithms] { get }

    /// The certificates the servers of the route were signed in to with.
    var certificates: [SSHCertificateInUse] { get }

    /// For each server of the route, the outdated algorithms that were allowed
    /// when the connection was made, so it may use them. Empty for an engine
    /// that has none.
    var outdatedAlgorithms: [[String]] { get }

    /// Why the connection ended, read once `onDisconnect` has run for an
    /// end `close()` did not cause.
    var endReason: SSHTunnelEnd { get }

    func close() async
}

extension SSHTransport {
    var algorithms: [SSHServerAlgorithms] { [] }
    var certificates: [SSHCertificateInUse] { [] }
    var outdatedAlgorithms: [[String]] { [] }
    func prepare(for target: SSHForwardTarget) async throws {}
    func closeWays(unless isUsed: @Sendable (SSHForwardTarget) -> Bool) async {}
}

/// Connects transports of one kind.
protocol SSHTransportEngine: Sendable {
    /// Connects and signs in to each of `jumps` in order and then to `hop`,
    /// for channels to `target` at least: the first server is reached over TCP from
    /// this machine, and each next one through a direct-tcpip channel of
    /// the one before, as OpenSSH's `ProxyJump` does. Each server's host
    /// key is checked against its own `knownHosts` entry, under the host
    /// and port that server is reached at. Throws `DriverError`:
    /// `sshHostKeyUnknown` when none is pinned, `sshHostKeyChanged` when a key differs from the pinned one,
    /// `connectionFailed` otherwise, its message naming the server that
    /// failed when there are jump hosts (`SSHRoute`); inside
    /// `SSHUnreachable` when the same connect can succeed later.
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

    /// Why `route` can run on the system ssh only, with the server it does
    /// so for.
    static func reasonForSystemSSH(_ route: [SSHHop]) -> String? {
        let index = route.firstIndex(where: \.sharesNoAlgorithm) ?? route.firstIndex(where: \.isKnownByRSAKey)
        guard let index else { return nil }
        let hop = route[index]
        let server = label(index: index, count: route.count, hop: hop) ?? "\(hop.host):\(hop.port)"
        let start = "this route needs the ssh of this Mac because \(server)"
        guard !hop.sharesNoAlgorithm else { return "\(start) offers no algorithm the built-in SSH supports" }
        return "\(start) is trusted with its RSA host key, which the built-in SSH cannot check. If the server also has "
            + "an Ed25519 or ECDSA host key, remove it from the trusted servers in Settings → SSH, connect again and "
            + "compare the fingerprint of the key it then shows"
    }

    /// The certificates `route` is signed in to with.
    static func certificates(of route: [SSHHop]) -> [SSHCertificateInUse] {
        route.compactMap { hop in
            hop.credential.systemIdentity?.certificate.map {
                SSHCertificateInUse(server: "\(hop.host):\(hop.port)", certificate: $0)
            }
        }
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
        if let unreachable = error as? SSHUnreachable {
            return SSHUnreachable(error: naming(unreachable.error, label: label))
        }
        guard let label else { return error }
        func named(_ message: String) -> String {
            let detail = message.hasPrefix("SSH: ") ? String(message.dropFirst("SSH: ".count)) : message
            return "SSH, \(label): \(detail)"
        }
        if var needed = error as? SSHSecretNeeded {
            needed.message = named(needed.message)
            return needed
        }
        guard case DriverError.connectionFailed(let message) = error else { return error }
        return DriverError.connectionFailed(named(message))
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
/// default, and the only one that sends a password or puts a question to the
/// person.
///
/// A route that signs in with keys only, one of them an RSA key, a key of the
/// person's ssh-agent or one with a certificate, starts on the system ssh.
/// It has RSA host keys and, where the person allowed it, SHA-1. When a
/// server wants more than the key, the route goes on in this process
/// (`SystemSSHEngine.goOn`), and starts there from then on. A server pinned
/// by its RSA host key keeps the route on the system ssh, since this process
/// would find another key and report a changed one.
///
/// A route with keys only also goes to the system ssh when one of its servers
/// shares no algorithm with SwiftNIO SSH (`NIOSSHEngine.fallback`). A build
/// without the supervisor has no system ssh and does everything in this
/// process.
enum SSHTransportPolicy {
    static func engine(
        for hop: SSHHop, jumps: [SSHHop] = [], target: SSHForwardTarget,
        supervisor: URL? = SystemSSHEngine.bundledSupervisor(), diagnoses: SSHSignInDiagnoses = .shared
    ) -> any SSHTransportEngine {
        guard let supervisor else { return NIOSSHEngine() }
        var system = SystemSSHEngine(supervisor: supervisor)
        system.signInDiagnoses = diagnoses
        let route = jumps + [hop]
        let startsOnSystem = route.allSatisfy(\.credential.isKey)
            && route.contains(where: \.credential.prefersSystemSSH)
            && (!diagnoses.wantsMoreThanKeys(route) || route.contains(where: \.isKnownByRSAKey))
        guard startsOnSystem else { return NIOSSHEngine(fallback: system) }
        system.inProcess = NIOSSHEngine(fallback: SystemSSHWasTried())
        return system
    }
}
