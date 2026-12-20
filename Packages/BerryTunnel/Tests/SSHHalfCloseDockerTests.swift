import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// A client that shuts its writing side down after its last byte, through
/// a tunnel to `ssh-rekey-echo` behind the bastion `ssh-keys` of
/// Tests/docker/compose.yml, which starts no key exchange after the
/// sign-in. The echo server ends its output once it has echoed everything
/// and read the client's end of input, so the client gets every byte back
/// and then the end of input, through the tunnel's port and its socket and
/// with either engine.
@Suite(
    "SSH tunnel half-close", .enabled(if: TestServer.sshKeys != nil), .serialized, .timeLimit(.minutes(2)))
struct SSHHalfCloseDockerTests {
    static let echo = SSHForwardTarget(host: "ssh-rekey-echo", port: 7000)
    /// Several times the channel window of either engine, so the end of
    /// output is sent while the echo is still coming back.
    static let bytes = 16 << 20

    enum Listener: String, CaseIterable, CustomStringConvertible {
        case port
        case socket

        var description: String { rawValue }

        func endpoint(of tunnel: SSHTunnel) -> EchoTransfer.Endpoint {
            switch self {
            case .port: .port(tunnel.localPort)
            case .socket: .socket(tunnel.localSocketPath)
            }
        }
    }

    @Test(arguments: SSHRekeyDockerTests.Engine.allCases, Listener.allCases)
    func everyByteComesBackBeforeTheEndOfInput(engine: SSHRekeyDockerTests.Engine, listener: Listener) async throws {
        let server = TestServer.sshKeys!
        let config = SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted"))
        let hop = try await SSHTunnel.hop(for: config, knownHosts: makeIsolatedKnownHosts())
        let log = URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        let tunnel = try await SSHTunnel.open(
            hop: hop, targetHost: Self.echo.host, targetPort: Self.echo.port, engine: engine.make(log: log))

        let result = await EchoTransfer.run(to: listener.endpoint(of: tunnel), bytes: Self.bytes, halfClose: true)
        // A second connection after the first has ended both ways: the
        // tunnel and its SSH connection are still usable.
        let again = await EchoTransfer.run(to: listener.endpoint(of: tunnel), bytes: 1 << 10, halfClose: true)
        let stillConnected = tunnel.transport.isConnected
        await tunnel.close()

        print("SSHHalfCloseDockerTests \(engine) \(listener): \(result); then \(again)")
        for transfer in [result, again] {
            #expect(transfer.failure == nil, "\(engine) \(listener): \(transfer)")
            #expect(transfer.firstDifference == nil, "\(engine) \(listener): \(transfer)")
            #expect(transfer.received == transfer.sent, "\(engine) \(listener): \(transfer)")
            #expect(transfer.receivedDigest == transfer.sentDigest, "\(engine) \(listener): \(transfer)")
            #expect(transfer.endOfInput, "\(engine) \(listener): \(transfer)")
        }
        #expect(result.sent == Self.bytes)
        #expect(stillConnected)
    }
}
