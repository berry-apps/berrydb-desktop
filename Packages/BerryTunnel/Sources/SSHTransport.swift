import BerryDriverKit
import NIOCore

/// How the tunnel signs in to an SSH server. A key is decoded in this
/// process before any engine sees it, so its passphrase never reaches an
/// engine at all.
enum SSHCredential: Sendable {
    case password(String)
    case privateKey(SSHPrivateKey)
}

/// The SSH server a transport connects to, with what it signs in with and
/// the store that pins the server's host key.
struct SSHHop: Sendable {
    let host: String
    let port: Int
    let username: String
    let credential: SSHCredential
    let knownHosts: KnownHostsStore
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
    /// the client still writes. Citadel sets the option on its direct-tcpip
    /// channels (`DataToBufferCodec.handlerAdded` at the pinned revision
    /// aef7eebf).
    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws

    /// Whether the SSH connection is still up. Reading it sends nothing to
    /// the server.
    var isConnected: Bool { get }

    func close() async
}

/// Connects transports of one kind.
protocol SSHTransportEngine: Sendable {
    /// Connects and signs in to `hop`, checking its host key against
    /// `hop.knownHosts`, for channels to `target`. Throws `DriverError`:
    /// `sshHostKeyChanged` when the key differs from the pinned one,
    /// `connectionFailed` otherwise.
    func connect(to hop: SSHHop, forwardingTo target: SSHForwardTarget) async throws -> any SSHTransport
}

/// Chooses the engine for a hop. Every hop runs on the Citadel engine.
enum SSHTransportPolicy {
    static func engine(for hop: SSHHop) -> any SSHTransportEngine {
        CitadelTransportEngine()
    }
}
