import BerryDriverKit
// Citadel's SSHClient predates strict concurrency; it is thread-safe in
// practice (NIO event-loop bound), so its Sendable gaps are treated as
// warnings.
@preconcurrency import Citadel
import NIOCore
import NIOSSH

/// Connects through Citadel, in this process.
struct CitadelTransportEngine: SSHTransportEngine {
    /// Citadel asks the server for the target in each direct-tcpip channel
    /// open, so the target is kept for `openChannel` and not used here.
    ///
    /// `hop.keepAlive` is ignored: the swift-nio-ssh this engine runs on
    /// (Wellz26/swift-nio-ssh 0.3.8, revision 053c2aaa) can send no global
    /// request other than tcpip-forward (`NIOSSHHandler.sendTCPForwardingRequest`;
    /// `sendGlobalRequestMessage` is internal), so it cannot send
    /// keepalive@openssh.com. A dropped connection is still reported through
    /// `onDisconnect` once TCP or the server ends it.
    func connect(to hop: SSHHop, forwardingTo target: SSHForwardTarget) async throws -> any SSHTransport {
        let validator = TOFUHostKeyValidator(store: hop.knownHosts, host: hop.host, port: hop.port)
        let authentication = try Self.authenticationMethod(username: hop.username, credential: hop.credential)
        do {
            let client = try await SSHClient.connect(
                host: hop.host,
                port: hop.port,
                authenticationMethod: authentication,
                hostKeyValidator: .custom(validator),
                reconnect: .never
            )
            return CitadelTransport(client: client, target: target)
        } catch {
            throw Self.connectError(error, host: hop.host, port: hop.port, hostKeyMismatch: validator.mismatch)
        }
    }

    /// The error a failed connect is reported as. The handshake fails with a
    /// generic error when the validator refuses the host key, so a mismatch
    /// the validator recorded is reported as `sshHostKeyChanged` instead.
    static func connectError(
        _ error: any Error, host: String, port: Int, hostKeyMismatch: (stored: String, presented: String)?
    ) -> any Error {
        if error is DriverError { return error }
        if let mismatch = hostKeyMismatch {
            return DriverError.sshHostKeyChanged(
                host: host, port: port, stored: mismatch.stored, presented: mismatch.presented)
        }
        return DriverError.connectionFailed("SSH: \(error)")
    }

    static func authenticationMethod(username: String, credential: SSHCredential) throws -> SSHAuthenticationMethod {
        switch credential {
        case .password(let password):
            return .passwordBased(username: username, password: password)
        case .privateKey(let key):
            do {
                return try CitadelPrivateKey(key).authenticationMethod(username: username)
            } catch let error as SSHKeyError {
                throw DriverError.connectionFailed("SSH: \(error.userMessage)")
            }
        }
    }
}

final class CitadelTransport: SSHTransport {
    private let client: SSHClient
    private let target: SSHForwardTarget
    private let disconnect = DisconnectSignal()

    init(client: SSHClient, target: SSHForwardTarget) {
        self.client = client
        self.target = target
        // SSHClient holds one disconnect handler and calls it when its
        // session channel closes, `close()` included (`SSHClient.onClose` at
        // the pinned revision aef7eebf). A connection that ended before the
        // handler was set never calls it, so the state is checked after.
        let disconnect = disconnect
        client.onDisconnect { disconnect.fire() }
        if !client.isConnected { disconnect.fire() }
    }

    var isConnected: Bool { client.isConnected }

    func onDisconnect(_ handler: @escaping @Sendable () -> Void) {
        disconnect.observe(handler)
    }

    func openChannel(initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws {
        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        // Citadel adds its DataToBufferCodec to a direct-tcpip channel before
        // running `initializer` (`createDirectTCPIPChannel` at the pinned
        // revision aef7eebf), so the channel already carries raw ByteBuffers.
        _ = try await client.createDirectTCPIPChannel(
            using: SSHChannelType.DirectTCPIP(
                targetHost: target.host,
                targetPort: target.port,
                originatorAddress: originator
            ),
            initialize: initializer
        )
    }

    func close() async {
        try? await client.close()
    }
}
