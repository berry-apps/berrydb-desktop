import BerryDriverTestKit
import NIOConcurrencyHelpers
import Testing

@testable import BerryTunnel

/// The in-process engine against `ssh-codes` (`BERRYDB_TEST_SSH_CODES`), an
/// OpenSSH server that wants a key and then an answer.
@Suite("Questions of an OpenSSH server", .enabled(if: TestServer.sshCodes != nil))
struct SSHOpenSSHQuestionTests {
    @Test func aKeyAndThenAnAnswerSignInAndAWrongOneIsAskedForAgain() async throws {
        let server = try #require(TestServer.sshCodes)
        let questions = NIOLockedValueBox([SSHServerQuestion]())
        var typed = SSHTypedSecrets()
        typed.ask = { question in
            questions.withLockedValue { $0.append(question) }
            let answer = question.refusals == [.answers] ? server.password : "wrong"
            return question.prompts.map { _ in answer }
        }
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted")),
            knownHosts: makeIsolatedKnownHosts(), typed: typed)
        let tunnel = try await SSHTunnel.open(
            hop: hop, targetHost: "127.0.0.1", targetPort: 2222, engine: AgreeingEngine(NIOSSHEngine()))
        let greeting = try await readGreeting(port: tunnel.localPort)
        await tunnel.close()
        #expect(greeting.hasPrefix("SSH-2.0-OpenSSH"))
        let asked = questions.withLockedValue { $0 }
        #expect(asked.map(\.refusals) == [[], [.answers]])
        #expect(asked.first?.prompts.first?.echoes == false)
    }

    /// The route starts on the system ssh, whose key the server accepts, and
    /// goes on in this process. The next one starts there.
    @Test func anRSAKeyAndThenAnAnswerSignIn() async throws {
        let server = try #require(TestServer.sshCodes)
        var typed = SSHTypedSecrets()
        typed.ask = { question in question.prompts.map { _ in server.password } }
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/rsa/unencrypted")),
            knownHosts: makeIsolatedKnownHosts(), typed: typed)
        let diagnoses = SSHSignInDiagnoses()
        let target = SSHForwardTarget(host: "127.0.0.1", port: 2222)
        for startsOnSystem in [true, false] {
            let engine = SSHTransportPolicy.engine(
                for: hop, target: target, supervisor: SystemSSHEngineTests.supervisor, diagnoses: diagnoses)
            #expect((engine is SystemSSHEngine) == startsOnSystem)
            let tunnel = try await SSHTunnel.open(
                hop: hop, targetHost: target.host, targetPort: target.port, engine: AgreeingEngine(engine))
            #expect(tunnel.transport is NIOSSHTransport)
            #expect(try await readGreeting(port: tunnel.localPort).hasPrefix("SSH-2.0-OpenSSH"))
            await tunnel.close()
        }
    }
}
