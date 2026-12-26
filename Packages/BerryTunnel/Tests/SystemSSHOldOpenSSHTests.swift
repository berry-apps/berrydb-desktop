import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// The system SSH engine against `ssh-old-openssh`
/// (`BERRYDB_TEST_SSH_OLD_OPENSSH`), sshd 6.6.1p1 of Ubuntu 14.04. A server
/// older than OpenSSH 7.2 sends no `server-sig-algs` and verifies only SHA-1
/// `ssh-rsa` signatures, from an RSA key signing in and from its RSA host
/// key alike, so each is an outdated algorithm the user is asked about.
@Suite(
    "System SSH engine on an sshd older than OpenSSH 7.2", .enabled(if: TestServer.sshOldOpenSSH != nil),
    .serialized)
struct SystemSSHOldOpenSSHTests {
    private func open(_ server: TestServer, knownHosts: KnownHostsStore) async throws -> String {
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/rsa/unencrypted")), knownHosts: knownHosts)
        let log = URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        // A set of its own: what another test found out about this address
        // must not stand in for the question.
        let engine = AgreeingEngine(SystemSSHEngine(
            supervisor: SystemSSHEngineTests.supervisor, processLog: SystemSSHProcessLog(fileURL: log),
            readinessTimeout: .seconds(30), signInDiagnoses: SSHSignInDiagnoses()))
        let tunnel = try await SSHTunnel.open(
            hop: hop, targetHost: "ssh-old-openssh", targetPort: 22, engine: engine)
        do {
            let greeting = try await readGreeting(port: tunnel.localPort)
            await tunnel.close()
            return greeting
        } catch {
            await tunnel.close()
            throw error
        }
    }

    /// The algorithms a connect asked about for `server`, nil when it
    /// connected or failed otherwise (recorded as an issue).
    private func question(_ server: TestServer, knownHosts: KnownHostsStore) async -> [String]? {
        do {
            let greeting = try await open(server, knownHosts: knownHosts)
            Issue.record("expected a question, connected and read \(greeting)")
        } catch DriverError.sshLegacyAlgorithmsRequired(let host, let port, let algorithms) {
            #expect(host == server.host && port == server.port)
            return algorithms
        } catch {
            Issue.record("expected a question, got \(error)")
        }
        return nil
    }

    @Test func anRSAKeyAsksBeforeSigningInWithSHA1AndAsksAgainAfterARevoke() async throws {
        let server = try #require(TestServer.sshOldOpenSSH)
        let store = makeIsolatedKnownHosts()
        let signIn = DriverError.sshSHA1SignInAlgorithm

        // ssh checks the host key before it signs in.
        #expect(await question(server, knownHosts: store) == ["ssh-rsa"])
        store.allowLegacyAlgorithms(["ssh-rsa"], host: server.host, port: server.port)

        #expect(await question(server, knownHosts: store) == [signIn])
        #expect(store.legacyAlgorithms(host: server.host, port: server.port) == ["ssh-rsa"])

        store.allowLegacyAlgorithms([signIn], host: server.host, port: server.port)
        let greeting = try await open(server, knownHosts: store)
        #expect(greeting.hasPrefix("SSH-2.0-OpenSSH_6.6"), "read through the tunnel: \(greeting)")
        #expect(store.storedFingerprint(host: server.host, port: server.port) == SSHKeyFixtures.rsaHostFingerprint)

        // A revoke takes back both; with the host key allowed again, the
        // sign-in is asked about again.
        store.revokeLegacyAlgorithms(host: server.host, port: server.port)
        #expect(await question(server, knownHosts: store) == ["ssh-rsa"])
        store.allowLegacyAlgorithms(["ssh-rsa"], host: server.host, port: server.port)
        #expect(await question(server, knownHosts: store) == [signIn])
    }
}
