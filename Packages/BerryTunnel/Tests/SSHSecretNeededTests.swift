import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOConcurrencyHelpers
import Testing

@testable import BerryTunnel

/// The question an open ended with, nil for a tunnel or another error.
private func question(_ open: () async throws -> SSHTunnel) async -> SSHSecretNeeded? {
    do {
        await (try await open()).close()
        return nil
    } catch {
        return error as? SSHSecretNeeded
    }
}

/// The first phase of `tunnel` that `accepts` takes.
private func wait(for tunnel: SSHTunnel, _ accepts: (SSHTunnelStatus.Phase) -> Bool) async {
    for await status in tunnel.statuses() where accepts(status.phase) { return }
}

@Suite("SSH secrets asked for while connecting", .timeLimit(.minutes(5)))
struct SSHSecretNeededTests {
    private let knownHosts = makeIsolatedKnownHosts()

    private func config(port: Int, password: String? = nil, jumpHosts: [SSHJumpHost] = []) -> SSHConfig {
        SSHConfig(
            host: "127.0.0.1", port: port, username: LoopbackSSHServer.username, password: password,
            jumpHosts: jumpHosts, acceptsNewHostKeys: true)
    }

    private func open(
        _ ssh: SSHConfig, isAttended: Bool = true, typed: SSHTypedSecrets = SSHTypedSecrets()
    ) async throws -> SSHTunnel {
        try await SSHTunnel.open(
            ssh, targetHost: "db.internal", targetPort: 5432, knownHosts: knownHosts, isAttended: isAttended,
            typed: typed)
    }

    @Test func aMissingPasswordIsAskedForBeforeAnythingIsSentAndThenSignsIn() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let ssh = config(port: server.port)
        let asked = await question { try await open(ssh) }
        let needed = try #require(asked)
        #expect(needed.kind == .password)
        #expect(!needed.wasWrong)
        #expect(needed.server == "tester@127.0.0.1:\(server.port)")
        #expect(server.signInRequests == 0)

        var typed = SSHTypedSecrets()
        typed.set(LoopbackSSHServer.password, for: needed)
        let tunnel = try await open(ssh, typed: typed)
        #expect(tunnel.isConnected)
        await tunnel.close()
    }

    /// Some servers lock an account after a few wrong passwords.
    @Test func aRefusedPasswordIsTriedOnceAndAskedForAgain() async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let ssh = config(port: server.port, password: "outdated")
        let asked = await question { try await open(ssh) }
        let needed = try #require(asked)
        #expect(needed.kind == .password)
        #expect(needed.wasWrong)
        #expect(server.signInRequests == 1)
        #expect(!needed.localizedDescription.contains("outdated"))

        // What was typed counts in place of what was saved.
        var typed = SSHTypedSecrets()
        typed.set(LoopbackSSHServer.password, for: needed)
        let tunnel = try await open(ssh, typed: typed)
        #expect(tunnel.isConnected)
        await tunnel.close()
    }

    @Test func thePassphraseOfAKeyIsAskedForWithItsFile() async throws {
        let path = try OpenSSHKeyFixtures.directory.appendingPathComponent("ed25519/aes256-ctr-a16").path
        var ssh = SSHConfig(host: "bastion.example", port: 22, username: "deploy", privateKeyPath: path)
        func asked(_ typed: SSHTypedSecrets) async -> SSHSecretNeeded? {
            do {
                _ = try await SSHTunnel.credential(for: ssh, typed: typed)
                return nil
            } catch {
                return error as? SSHSecretNeeded
            }
        }
        let missingAsked = await asked(SSHTypedSecrets())
        let missing = try #require(missingAsked)
        #expect(missing.kind == .passphrase(keyPath: path))
        #expect(missing.server == "deploy@bastion.example:22")
        #expect(!missing.wasWrong)
        var typed = SSHTypedSecrets()
        typed.set(OpenSSHKeyFixtures.passphrase, for: missing)
        let opened = await asked(typed)
        #expect(opened == nil)

        ssh = SSHConfig(
            host: "bastion.example", port: 22, username: "deploy", privateKeyPath: path, keyPassphrase: "not-this")
        let wrongAsked = await asked(SSHTypedSecrets())
        let wrong = try #require(wrongAsked)
        #expect(wrong.wasWrong)
        #expect(!wrong.localizedDescription.contains("not-this"))
        // One password for two servers is not taken for the other's.
        #expect(typed.secret(.passphrase(keyPath: path), for: "deploy@other.example:22") == nil)
    }

    /// ssh tries the keys with the usual names first and then asks for the
    /// password. A key that somebody named is refused with an error.
    @Test(arguments: [true, false])
    func aRefusedKeyLeadsToThePasswordWhereNobodyNamedIt(isUsualKey: Bool) async throws {
        let server = try await LoopbackSSHServer.start()
        defer { Task { await server.close() } }
        let key = FileManager.default.temporaryDirectory.appendingPathComponent("berry-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: key) }
        try OpenSSHKeyFixtures.unencrypted("ed25519").write(to: key)
        let ssh = SSHConfig(
            host: "127.0.0.1", port: server.port, username: LoopbackSSHServer.username, privateKeyPath: key.path,
            acceptsNewHostKeys: true, isUsualKey: isUsualKey)
        let asked = await question { try await open(ssh) }
        guard isUsualKey else {
            #expect(asked == nil)
            return
        }
        let needed = try #require(asked)
        #expect(needed.kind == .password)
        #expect(needed.followsKey)
        #expect(!needed.wasWrong)
        #expect(needed.server == "tester@127.0.0.1:\(server.port)")

        var typed = SSHTypedSecrets()
        typed.set(LoopbackSSHServer.password, for: needed)
        let tunnel = try await open(ssh, typed: typed)
        #expect(tunnel.isConnected)
        await tunnel.close()
    }

    /// The question says why a password that is saved was not sent. One that
    /// was typed and refused, or is not saved at all, reads as before.
    @Test func theQuestionSaysWhatTheSavedPasswordIsFor() {
        func explained(
            saved: String?, for passwordServer: String?, sent: String? = nil, wasWrong: Bool = false,
            asksFor server: String = "ops@new:22"
        ) -> SSHSecretNeeded {
            let written = SSHConfig(
                host: "", port: 0, username: "", password: saved, configHost: "db", passwordServer: passwordServer)
            let resolved = SSHConfig(host: "new", username: "ops", password: sent, configHost: "db")
            let needed = SSHSecretNeeded(kind: .password, wasWrong: wasWrong, server: server, message: "SSH: x")
            return needed.explaining(written, resolvedAs: resolved)
        }
        let moved = explained(saved: "p", for: "ops@old:22")
        #expect(moved.withheldPassword == .savedFor("ops@old:22"))
        #expect(moved.message.contains("ops@old:22"))
        #expect(moved.message.contains("ops@new:22"))
        // A try nobody asked for keeps that reason.
        #expect(moved.whileNobodyWasAsked == moved)
        #expect(explained(saved: "p", for: nil).withheldPassword == .savedForUnknownServer)
        #expect(explained(saved: nil, for: nil).withheldPassword == nil)
        #expect(explained(saved: "p", for: "ops@new:22", sent: "p").withheldPassword == nil)
        #expect(explained(saved: "p", for: "ops@old:22", wasWrong: true).withheldPassword == nil)
        // A jump host has a password of its own.
        #expect(explained(saved: "p", for: "ops@old:22", asksFor: "ops@jump:22").withheldPassword == nil)
    }

    /// A right-to-left override would make another server of it.
    @Test func theServerIsShownWithoutHiddenCharacters() {
        let server = "ops\u{202E}@edge:22"
        let needed = SSHSecretNeeded(kind: .password, wasWrong: false, server: server, message: "SSH: x")
        #expect(needed.shownServer == "ops\\u{202E}@edge:22")
        #expect(needed.whileNobodyWasAsked.message.contains(needed.shownServer))
        // The answer is still found under the server's own name.
        var typed = SSHTypedSecrets()
        typed.set("secret", for: needed)
        #expect(typed.secret(.password, for: server) == "secret")
    }

    /// What the system ssh prints when a server refuses the key.
    @Test func aServerThatTakesNoPasswordIsNotAskedAbout() throws {
        let refusal = DriverError.connectionFailed("SSH: ops@edge: Permission denied")
        func asks(_ methods: String, isUsualKey: Bool = true) -> Bool {
            let hop = SSHHop(
                host: "edge", port: 22, username: "ops", credential: .password(""), knownHosts: knownHosts,
                isUsualKey: isUsualKey)
            let error = SystemSSHEngine.askingForPassword(
                of: hop, stderr: "ops@edge: Permission denied (\(methods)).\n", after: refusal)
            return (error as? SSHSecretNeeded)?.server == "ops@edge:22"
        }
        #expect(asks("publickey,password"))
        #expect(!asks("publickey"))
        #expect(!asks("publickey,keyboard-interactive"))
        #expect(!asks("publickey,password", isUsualKey: false))
    }

    @Test func eachServerOfTheRouteIsAskedAboutInTurn() async throws {
        let ssh = config(port: 1, jumpHosts: [SSHJumpHost(host: "edge.example", port: 2200, username: "ops")])
        let firstAsked = await question { try await open(ssh) }
        let first = try #require(firstAsked)
        #expect(first.server == "ops@edge.example:2200")
        #expect(first.localizedDescription.contains("jump host 1 (edge.example:2200)"))
        var typed = SSHTypedSecrets()
        typed.set("one", for: first)
        let secondAsked = await question { try await open(ssh, typed: typed) }
        let second = try #require(secondAsked)
        #expect(second.server == "tester@127.0.0.1:1")
    }

    /// Nobody may be there when the connection comes back, so nothing is
    /// asked or sent until somebody asks for it.
    @Test func aDroppedConnectionWaitsForAnotherAnswer() async throws {
        let server = try await LoopbackSSHServer.start()
        let ssh = config(port: server.port)
        let asked = await question { try await open(ssh) }
        let needed = try #require(asked)
        var typed = SSHTypedSecrets()
        typed.set(LoopbackSSHServer.password, for: needed)
        let tunnel = try await open(ssh, typed: typed)
        await server.close()
        let back = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port)
        await wait(for: tunnel) { $0 == .stopped(.refused) }
        #expect((tunnel.lastError as? SSHSecretNeeded)?.server == needed.server)
        #expect(back.signInRequests == 0)

        tunnel.tryNow(with: typed)
        await wait(for: tunnel) { $0 == .connected }
        #expect(tunnel.isConnected)
        await tunnel.close()
        await back.close()
    }

    @Test func workWithoutAWindowFailsAndSaysWhatToDo() async throws {
        do {
            await (try await open(config(port: 1), isAttended: false)).close()
            Issue.record("opened a tunnel without a password")
        } catch let error as SSHSecretNeeded {
            #expect(error.localizedDescription.contains("missing password or private key. Nobody can be asked"))
        }
    }

    @Test func whatWasTypedIsNotPrinted() {
        let needed = SSHSecretNeeded(kind: .password, wasWrong: false, server: "ops@edge:22", message: "SSH: x")
        var typed = SSHTypedSecrets()
        #expect(typed.isEmpty)
        typed.set("hunter2", for: needed)
        var dumped = ""
        dump(typed, to: &dumped)
        for text in ["\(typed)", String(reflecting: typed), String(describing: [typed]), dumped] {
            #expect(!text.contains("hunter2"))
        }
    }
}
