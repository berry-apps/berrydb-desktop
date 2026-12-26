import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// The route `ssh-jump-edge` → `ssh-jump-inner` → `ssh-jump-target` of
/// Tests/docker/compose.yml (`BERRYDB_TEST_SSH_JUMP`). The target is on a
/// network only `ssh-jump-inner` is on, so a greeting read from it has
/// come through both servers. The engine is the one the app would choose,
/// with the supervisor `swift test` builds standing in for the app's.
@Suite("SSH tunnel through a jump host", .enabled(if: TestServer.sshJump != nil), .serialized)
struct SSHJumpHostDockerTests {
    /// The SSH host of the route and the target, by service name, as the
    /// servers before them resolve it.
    static let inner = (host: "ssh-jump-inner", port: 2222)
    static let target = (host: "ssh-jump-target", port: 2222)

    /// How the route signs in, and so which engine runs it.
    enum Route: String, CaseIterable, CustomStringConvertible {
        /// An ed25519 key on the jump host and the password on the SSH host:
        /// SwiftNIO SSH, in this process.
        case keyThenPassword
        /// An RSA key on the jump host and an ed25519 key on the SSH host:
        /// the system ssh, since SwiftNIO SSH cannot sign with RSA.
        case rsaKeyThenKey

        var description: String { rawValue }

        func config(_ edge: TestServer) -> SSHConfig {
            switch self {
            case .keyThenPassword:
                SSHConfig(
                    host: SSHJumpHostDockerTests.inner.host, port: SSHJumpHostDockerTests.inner.port,
                    username: "berry", password: "berrypass",
                    jumpHosts: [
                        SSHJumpHost(
                            host: edge.host, port: edge.port, username: edge.username,
                            privateKeyPath: SSHKeyFixtures.clientPath("OpenSSHKeys/ed25519/unencrypted")),
                    ], acceptsNewHostKeys: true)
            case .rsaKeyThenKey:
                SSHConfig(
                    host: SSHJumpHostDockerTests.inner.host, port: SSHJumpHostDockerTests.inner.port,
                    username: "berry", privateKeyPath: SSHKeyFixtures.clientPath("OpenSSHKeys/ed25519/unencrypted"),
                    jumpHosts: [
                        SSHJumpHost(
                            host: edge.host, port: edge.port, username: edge.username,
                            privateKeyPath: SSHKeyFixtures.clientPath("OpenSSHKeys/rsa/unencrypted")),
                    ], acceptsNewHostKeys: true)
            }
        }
    }

    private func open(
        _ config: SSHConfig, to target: (host: String, port: Int), knownHosts: KnownHostsStore
    ) async throws -> SSHTunnel {
        let jumps = try await SSHTunnel.jumps(for: config, knownHosts: knownHosts, progress: nil)
        let hop = try await SSHTunnel.hop(for: config, knownHosts: knownHosts)
        let forward = SSHForwardTarget(host: target.host, port: target.port)
        return try await SSHTunnel.open(
            jumps: jumps, hop: hop, targetHost: target.host, targetPort: target.port,
            engine: AgreeingEngine(SSHTransportPolicy.engine(
                for: hop, jumps: jumps, target: forward, supervisor: SystemSSHEngineTests.supervisor)))
    }

    private func greeting(_ tunnel: SSHTunnel) async throws -> String {
        do {
            let line = try await readGreeting(port: tunnel.localPort)
            await tunnel.close()
            return line
        } catch {
            await tunnel.close()
            throw error
        }
    }

    private func failure(_ body: () async throws -> Void) async -> (any Error)? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    @Test(arguments: Route.allCases)
    func theTargetBehindTheSSHHostIsReachedAndEachHostKeyIsPinned(route: Route) async throws {
        let edge = TestServer.sshJump!
        let knownHosts = makeIsolatedKnownHosts()
        let tunnel = try await open(route.config(edge), to: Self.target, knownHosts: knownHosts)
        #expect((tunnel.transport is SystemSSHTransport) == (route == .rsaKeyThenKey))
        let line = try await greeting(tunnel)
        #expect(line.hasPrefix("SSH-2.0-OpenSSH_"), "read through the route: \(line)")
        #expect(knownHosts.storedFingerprint(host: edge.host, port: edge.port) == SSHKeyFixtures.ecdsaHostFingerprint)
        #expect(knownHosts.storedFingerprint(host: Self.inner.host, port: Self.inner.port)
            == SSHKeyFixtures.ed25519HostFingerprint)

        // Both servers pinned now, the next connect checks each against its
        // own pin.
        let again = try await greeting(try await open(route.config(edge), to: Self.target, knownHosts: knownHosts))
        #expect(again.hasPrefix("SSH-2.0-OpenSSH_"))
    }

    /// The jump host alone cannot reach the target, so the test above did
    /// not pass by skipping the SSH host.
    @Test func theJumpHostAloneCannotReachTheTarget() async throws {
        let edge = TestServer.sshJump!
        let config = SSHConfig(
            host: edge.host, port: edge.port, username: edge.username,
            privateKeyPath: SSHKeyFixtures.clientPath("OpenSSHKeys/ed25519/unencrypted"), acceptsNewHostKeys: true)
        let tunnel = try await open(config, to: Self.target, knownHosts: makeIsolatedKnownHosts())
        let error = await failure { _ = try await greeting(tunnel) }
        #expect(error != nil)
    }

    /// The SSH host presents a key other than the one pinned for it: the
    /// refusal names it, by its own host and port, and leaves the jump
    /// host's pin as it was.
    @Test(arguments: Route.allCases)
    func aChangedKeyOnTheSSHHostIsRefusedForThatHost(route: Route) async throws {
        let edge = TestServer.sshJump!
        let knownHosts = makeIsolatedKnownHosts()
        knownHosts.record(host: edge.host, port: edge.port, fingerprint: SSHKeyFixtures.ecdsaHostFingerprint)
        knownHosts.record(
            host: Self.inner.host, port: Self.inner.port, fingerprint: SSHKeyFixtures.rsaHostFingerprint)

        let error = await failure {
            _ = try await greeting(try await open(route.config(edge), to: Self.target, knownHosts: knownHosts))
        }
        guard case DriverError.sshHostKeyChanged(let host, let port, let stored, let presented)? = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(host == Self.inner.host && port == Self.inner.port)
        #expect(stored == SSHKeyFixtures.rsaHostFingerprint && presented == SSHKeyFixtures.ed25519HostFingerprint)
        #expect(knownHosts.storedFingerprint(host: edge.host, port: edge.port) == SSHKeyFixtures.ecdsaHostFingerprint)
        #expect(knownHosts.storedFingerprint(host: Self.inner.host, port: Self.inner.port)
            == SSHKeyFixtures.rsaHostFingerprint)
    }

    /// The same for the jump host: its changed key stops the route before
    /// the SSH host is reached, which therefore gets no pin.
    @Test(arguments: Route.allCases)
    func aChangedKeyOnTheJumpHostIsRefusedForTheJumpHost(route: Route) async throws {
        let edge = TestServer.sshJump!
        let knownHosts = makeIsolatedKnownHosts()
        knownHosts.record(host: edge.host, port: edge.port, fingerprint: SSHKeyFixtures.ed25519HostFingerprint)

        let error = await failure {
            _ = try await greeting(try await open(route.config(edge), to: Self.target, knownHosts: knownHosts))
        }
        guard case DriverError.sshHostKeyChanged(let host, let port, let stored, let presented)? = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(host == edge.host && port == edge.port)
        #expect(stored == SSHKeyFixtures.ed25519HostFingerprint && presented == SSHKeyFixtures.ecdsaHostFingerprint)
        #expect(knownHosts.storedFingerprint(host: Self.inner.host, port: Self.inner.port) == nil)
    }

    @Test func aWrongPasswordOnTheSSHHostNamesIt() async throws {
        let edge = TestServer.sshJump!
        var config = Route.keyThenPassword.config(edge)
        config = SSHConfig(
            host: config.host, port: config.port, username: config.username, password: "wrong",
            jumpHosts: config.jumpHosts, acceptsNewHostKeys: true)
        let error = await failure {
            _ = try await greeting(try await open(config, to: Self.target, knownHosts: makeIsolatedKnownHosts()))
        }
        guard let needed = error as? SSHSecretNeeded else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(needed.wasWrong)
        #expect(
            needed.message.hasPrefix("SSH, SSH host (\(Self.inner.host):\(Self.inner.port)): "),
            "got \(needed.message)")
    }
}
