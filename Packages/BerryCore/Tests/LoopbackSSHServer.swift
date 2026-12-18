import Crypto
import NIOCore
import NIOPosix
// Package.resolved pins Citadel's Wellz26/swift-nio-ssh dependency at 0.3.8
// (revision 053c2aa), which declares NIOSSHUserAuthenticationOutcome without Sendable, so the
// compiler flags completing the delegate's EventLoopPromise with it. The
// delegate protocol offers no other way to answer. Upstream made the type
// Sendable in https://github.com/apple/swift-nio-ssh/pull/151. Remove the
// @preconcurrency once the swift-nio-ssh that Citadel resolves includes it.
@preconcurrency import NIOSSH

/// An SSH server on an ephemeral 127.0.0.1 port that accepts one username
/// and password and opens no channels. It lets `SSHTunnel.open` complete its
/// handshake inside the test process, so a test can hold a real tunnel with
/// a real local port without the docker bastion. Forwarding through it fails,
/// which is fine for tests that only read the tunnel's endpoint.
struct LoopbackSSHServer {
    static let username = "tester"
    static let password = "loopback-only"

    let port: Int
    private let channel: Channel

    static func start() async throws -> LoopbackSSHServer {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { child in
                child.eventLoop.makeCompletedFuture {
                    // Each connection gets a fresh host key; the tunnel trusts
                    // the first key it sees for a host and the tests connect once.
                    let configuration = SSHServerConfiguration(
                        hostKeys: [NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())],
                        userAuthDelegate: PasswordAuthentication()
                    )
                    try child.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(configuration),
                        allocator: child.allocator,
                        inboundChildChannelInitializer: nil
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw ServerError.noLocalPort
        }
        return LoopbackSSHServer(port: port, channel: channel)
    }

    func close() async {
        try? await channel.close()
    }

    private enum ServerError: Error {
        case noLocalPort
    }

    private final class PasswordAuthentication: NIOSSHServerUserAuthenticationDelegate {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password

        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            if case .password(let password) = request.request,
               request.username == LoopbackSSHServer.username,
               password.password == LoopbackSSHServer.password {
                responsePromise.succeed(.success)
            } else {
                responsePromise.succeed(.failure)
            }
        }
    }
}
