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

/// An SSH connection that forwards TCP connections to targets behind it.
///
/// `SSHTunnel` owns the local listeners and puts them in front of whatever
/// transport an engine returns, so drivers only ever see 127.0.0.1 and a
/// Unix socket. Each accepted local connection asks the transport for one
/// forwarded channel.
protocol SSHTransport: AnyObject, Sendable {
    /// Opens one connection to `targetHost:targetPort` and runs
    /// `initializer` on its channel before any byte from the target is
    /// read, so a target that speaks first loses nothing. The channel reads
    /// and writes raw `ByteBuffer`s and reports the target's end of input as
    /// `ChannelEvent.inputClosed`, which `GlueHandler` passes on.
    ///
    /// An in-process engine returns an SSH direct-tcpip child channel. An
    /// engine that runs another program can return a socket channel
    /// connected to the local endpoint that program forwards from; the
    /// contract is the same.
    func openChannel(
        targetHost: String,
        targetPort: Int,
        initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws

    /// Whether the SSH connection is still up. Reading it sends nothing to
    /// the server.
    var isConnected: Bool { get }

    func close() async
}

/// Connects transports of one kind.
protocol SSHTransportEngine: Sendable {
    /// Connects and signs in to `hop`, checking its host key against
    /// `hop.knownHosts`. Throws `DriverError`: `sshHostKeyChanged` when the
    /// key differs from the pinned one, `connectionFailed` otherwise.
    func connect(to hop: SSHHop) async throws -> any SSHTransport
}

/// Chooses the engine for a hop. Every hop runs on the Citadel engine.
enum SSHTransportPolicy {
    static func engine(for hop: SSHHop) -> any SSHTransportEngine {
        CitadelTransportEngine()
    }
}
