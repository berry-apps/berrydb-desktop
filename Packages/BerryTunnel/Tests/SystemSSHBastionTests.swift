import BerryDriverKit
import BerryDriverTestKit
import BerrySSHSupervisorCore
import Foundation
import Testing

@testable import BerryTunnel

/// The system SSH engine against the public-key bastions of
/// Tests/docker/compose.yml, with the built supervisor and the ssh of this
/// Mac. Each tunnel reaches the bastion's own sshd by its service name.
private func systemEngine(log: URL) -> SystemSSHEngine {
    SystemSSHEngine(
        supervisor: SystemSSHEngineTests.supervisor, processLog: SystemSSHProcessLog(fileURL: log),
        readinessTimeout: .seconds(30))
}

private func greetingOnSystemSSH(
    _ server: TestServer, key: SSHKeyFixtures.ClientKey, service: String, knownHosts: KnownHostsStore
) async throws -> String {
    let hop = try await SSHTunnel.hop(for: SSHKeyFixtures.config(server, key: key), knownHosts: knownHosts)
    let log = URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: log) }
    let tunnel = try await SSHTunnel.open(
        hop: hop, targetHost: service, targetPort: 2222, engine: systemEngine(log: log))
    do {
        let greeting = try await readGreeting(port: tunnel.localPort)
        await tunnel.close()
        return greeting
    } catch {
        await tunnel.close()
        throw error
    }
}

/// The error `body` throws, or nil.
private func failure(_ body: () async throws -> Void) async -> (any Error)? {
    do {
        try await body()
        return nil
    } catch {
        return error
    }
}

/// A host key of the fixtures that the `ssh-rsa-host` bastion does not
/// offer, read from its `.pub` file.
private func fixtureHostKey(_ file: String) throws -> SSHHostPublicKey {
    let line = try String(contentsOfFile: SSHKeyFixtures.path(file), encoding: .utf8)
    let fields = line.split(separator: " ")
    return try #require(Data(base64Encoded: String(fields[1])).flatMap(SSHHostPublicKey.init(wireBlob:)))
}

/// `ssh-rsa-host` (`BERRYDB_TEST_SSH_RSA_HOST`) offers only an RSA host
/// key, which SwiftNIO SSH cannot use.
@Suite(
    "System SSH engine on the RSA-only bastion", .enabled(if: TestServer.sshRSAHost != nil), .serialized)
struct SystemSSHRSABastionTests {
    static let rsaKeys: [SSHKeyFixtures.ClientKey] = [
        .plain("OpenSSHKeys/rsa/unencrypted"),
        .encrypted("OpenSSHKeys/rsa/aes256-ctr-a32"),
        .encrypted("OpenSSHKeys/pem/rsa-pkcs1-encrypted"),
    ]

    @Test(arguments: rsaKeys)
    func anRSAKeyTunnelsAndTheRSAHostKeyIsRecorded(key: SSHKeyFixtures.ClientKey) async throws {
        let server = TestServer.sshRSAHost!
        let knownHosts = makeIsolatedKnownHosts()
        let greeting = try await greetingOnSystemSSH(server, key: key, service: "ssh-rsa-host", knownHosts: knownHosts)
        #expect(greeting.hasPrefix("SSH-2.0-OpenSSH_"), "read through the tunnel: \(greeting)")
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.rsaHostFingerprint)
        #expect(knownHosts.storedKey(host: server.host, port: server.port)?.algorithm == "ssh-rsa")

        // Pinned now by its full key, so the next connect checks it strictly.
        let again = try await greetingOnSystemSSH(server, key: key, service: "ssh-rsa-host", knownHosts: knownHosts)
        #expect(again.hasPrefix("SSH-2.0-OpenSSH_"))
    }

    @Test func anotherPinnedKeyIsRefusedAsAChangedKey() async throws {
        let server = TestServer.sshRSAHost!
        let knownHosts = makeIsolatedKnownHosts()
        let pinned = try fixtureHostKey("host/ssh_host_ed25519_key.pub")
        _ = knownHosts.evaluate(host: server.host, port: server.port, key: pinned)

        let error = await failure {
            _ = try await greetingOnSystemSSH(
                server, key: .plain("OpenSSHKeys/rsa/unencrypted"), service: "ssh-rsa-host", knownHosts: knownHosts)
        }
        guard case DriverError.sshHostKeyChanged(_, let port, let stored, let presented)? = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(port == server.port)
        #expect(stored == SSHKeyFixtures.ed25519HostFingerprint)
        #expect(presented == SSHKeyFixtures.rsaHostFingerprint)
        #expect(knownHosts.storedKey(host: server.host, port: server.port) == pinned)
    }

    @Test func anotherPinnedFingerprintIsRefusedAsAChangedKey() async throws {
        let server = TestServer.sshRSAHost!
        let knownHosts = makeIsolatedKnownHosts()
        _ = knownHosts.evaluate(host: server.host, port: server.port, fingerprint: SSHKeyFixtures.ecdsaHostFingerprint)

        let error = await failure {
            _ = try await greetingOnSystemSSH(
                server, key: .plain("OpenSSHKeys/rsa/unencrypted"), service: "ssh-rsa-host", knownHosts: knownHosts)
        }
        guard case DriverError.sshHostKeyChanged(_, _, let stored, let presented)? = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(stored == SSHKeyFixtures.ecdsaHostFingerprint)
        #expect(presented == SSHKeyFixtures.rsaHostFingerprint)
        #expect(knownHosts.storedKey(host: server.host, port: server.port) == nil)
    }

    /// The app killed outright while ssh holds a live connection: the
    /// supervisor, started here under a shell that stands in for the app,
    /// sees its parent exit and ends ssh and the agent.
    @Test func theParentBeingKilledEndsSSHAndTheAgent() async throws {
        let server = TestServer.sshRSAHost!
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/rsa/unencrypted")),
            knownHosts: makeIsolatedKnownHosts())
        guard case .privateKey(let key) = hop.credential, case .rsa = key.material else {
            Issue.record("not an RSA key")
            return
        }
        let directory = try SSHTunnel.makeSocketDirectory(prefix: "bs-")
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let files = SystemSSHFiles(directory: directory)
        let config = SystemSSHConfig(
            host: hop.host, port: hop.port, username: hop.username,
            target: SSHForwardTarget(host: "ssh-rsa-host", port: 2222), forwardSocketPath: files.forwardSocket,
            keepAlive: .standard, hostKeyCheck: .firstUse, agentSocketPath: files.agentSocket,
            publicKeyPath: files.publicKey(at: 0), knownHostsPath: files.knownHosts)
        try files.write(config.render(), to: files.config)
        try files.write("", to: files.knownHosts)
        try files.write("ssh-rsa \(Data(key.publicKeyBlob).base64EncodedString())\n", to: files.publicKey(at: 0))
        let options = SupervisorOptions(
            configPath: files.config, alias: SystemSSHConfig.alias(0), agentSocketPath: files.agentSocket,
            keyLifetimeSeconds: 120, askpass: .init(hosts: [AskpassHost(alias: "hop0")], reportDirectory: directory))

        let quoted = ([SystemSSHEngineTests.supervisor.path] + options.arguments).map { "'\($0)'" }
            .joined(separator: " ")
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        // A background command's input would be /dev/null without the
        // explicit redirection.
        parent.arguments = ["-c", "exec 3<&0; \(quoted) <&3 & wait"]
        parent.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        let input = Pipe()
        let output = Pipe()
        parent.standardInput = input
        parent.standardOutput = output
        try parent.run()
        let frame = OpenSSHKeyEncoding.privateKeyPEM(key).withUnsafeBytes { Data($0) }
        input.fileHandleForWriting.write(Data(KeyFrame.header(length: frame.count)) + frame)

        var reports: [ChildReport] = []
        var text = ""
        // The supervisor reports its stopped group member, the agent and
        // then ssh.
        for _ in 0..<500 where !reports.contains(where: { $0.role == .ssh }) {
            text += String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            reports = text.split(separator: "\n").compactMap(ChildReport.init(line:))
        }
        let ssh = try #require(reports.first { $0.role == .ssh }.flatMap { ProcessIdentity.of(pid: $0.pid) })
        let agent = try #require(reports.first { $0.role == .agent }.flatMap { ProcessIdentity.of(pid: $0.pid) })
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: files.forwardSocket) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: files.forwardSocket), "ssh never listened")
        #expect(ssh.isRunning && agent.isRunning)

        kill(parent.processIdentifier, SIGKILL)
        for _ in 0..<500 where ssh.isRunning || agent.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!ssh.isRunning && !agent.isRunning)
        #expect(!FileManager.default.fileExists(atPath: files.agentSocket))
        try input.fileHandleForWriting.close()
    }
}

/// `ssh-keys` (`BERRYDB_TEST_SSH_KEYS`) offers ed25519, ECDSA and RSA host
/// keys. Pins are shared by both engines, so the system ssh must pick the
/// key the in-process engine records and honour a pin it recorded.
@Suite("System SSH engine on the three-key bastion", .enabled(if: TestServer.sshKeys != nil), .serialized)
struct SystemSSHThreeKeyBastionTests {
    @Test func aFirstUseRecordsTheEd25519KeyAsTheInProcessEngineDoes() async throws {
        let server = TestServer.sshKeys!
        let knownHosts = makeIsolatedKnownHosts()
        let greeting = try await greetingOnSystemSSH(
            server, key: .plain("OpenSSHKeys/rsa/unencrypted"), service: "ssh-keys", knownHosts: knownHosts)
        #expect(greeting.hasPrefix("SSH-2.0-OpenSSH_"))
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.ed25519HostFingerprint)
    }

    @Test func aPinTheInProcessEngineRecordedIsHonoured() async throws {
        let server = TestServer.sshKeys!
        let knownHosts = makeIsolatedKnownHosts()
        _ = try await greetingThroughTunnel(
            SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted")),
            service: "ssh-keys", knownHosts: knownHosts)
        let pinned = try #require(knownHosts.storedKey(host: server.host, port: server.port))
        #expect(SystemSSHConfig.HostKeyCheck.from(knownHosts, host: server.host, port: server.port)
            == .pinnedKey(pinned))

        let greeting = try await greetingOnSystemSSH(
            server, key: .encrypted("OpenSSHKeys/rsa/aes256-ctr-a32"), service: "ssh-keys", knownHosts: knownHosts)
        #expect(greeting.hasPrefix("SSH-2.0-OpenSSH_"))
        #expect(knownHosts.storedKey(host: server.host, port: server.port) == pinned)
    }
}
