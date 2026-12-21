import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// Host-key pinning against the Docker bastion (`sshd` in
/// `Tests/docker/compose.yml`). The bastion keeps its host keys on a tmpfs, so
/// every container start has new ones; each test learns the current key
/// through a first connect instead of hard-coding it.
@Suite("KnownHosts over a real SSH connection", .enabled(if: TestServer.ssh != nil), .timeLimit(.minutes(1)))
struct KnownHostsConnectionTests {
    private var server: TestServer { TestServer.ssh! }

    private var config: SSHConfig {
        SSHConfig(host: server.host, port: server.port, username: server.username, password: server.password)
    }

    /// Opening the tunnel runs the handshake and authentication; no forwarded
    /// connection is made, so the target is never contacted. The transport
    /// reports the connection up until the tunnel closes it, and then
    /// signals the disconnect.
    private func connect(_ store: KnownHostsStore) async throws {
        let tunnel = try await SSHTunnel.open(config, targetHost: "127.0.0.1", targetPort: 9, knownHosts: store)
        #expect(tunnel.transport.isConnected)
        await tunnel.close()
        #expect(!tunnel.transport.isConnected)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            tunnel.transport.onDisconnect { continuation.resume() }
        }
    }

    private func temporaryURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "berry-kh-\(UUID().uuidString)")
    }

    @Test func firstConnectStoresTheFullKeyAndALegacyPinIsUpgraded() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)

        try await connect(store)
        let fingerprint = try #require(store.storedFingerprint(host: server.host, port: server.port))
        let exported = store.openSSHKnownHostsLines()
        #expect(exported.count == 1)
        let line = try #require(exported.first)
        let fields = line.split(separator: " ")
        #expect(fields.count == 3)
        let blob = try #require(Data(base64Encoded: String(fields[2])))
        #expect(SSHHostPublicKey(wireBlob: blob)?.fingerprint == fingerprint)

        // The file as a build without full keys left it.
        try "\(server.host)\t\(server.port)\t\(fingerprint)\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(store.openSSHKnownHostsLines().isEmpty)
        try await connect(store)
        #expect(store.openSSHKnownHostsLines() == exported)
    }

    @Test func aDifferentPinRefusesTheConnectionAndKeepsTheFile() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        try await connect(store)
        let presented = try #require(store.storedFingerprint(host: server.host, port: server.port))

        let pinned = "\(server.host)\t\(server.port)\t\(TestHostKeys.ed25519Fingerprint)\n"
            + "\(server.host)\tkey\t\(server.port)\t\(TestHostKeys.ed25519.replacingOccurrences(of: " ", with: "\t"))\n"
        try pinned.write(to: url, atomically: true, encoding: .utf8)

        do {
            try await connect(store)
            Issue.record("connected despite a pin for a different key")
        } catch let DriverError.sshHostKeyChanged(host, port, stored, presentedNow) {
            #expect(host == server.host)
            #expect(port == server.port)
            #expect(stored == TestHostKeys.ed25519Fingerprint)
            #expect(presentedNow == presented)
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == pinned)
    }

    /// The exported lines pin the bastion for the system OpenSSH client the
    /// same way: its host-key check passes and authentication is what fails,
    /// since every authentication method is turned off. With another key in
    /// the file the client stops at the host-key check instead.
    @Test func systemSSHAcceptsTheExportedKeyAndRejectsAnother() async throws {
        let store = KnownHostsStore(fileURL: temporaryURL())
        try await connect(store)
        let exported = store.openSSHKnownHostsLines()
        try #require(exported.count == 1)

        let accepted = try runSSH(knownHosts: exported)
        #expect(accepted.contains("Permission denied"), "\(accepted)")
        #expect(!accepted.contains("Host key verification failed"), "\(accepted)")

        let pattern = String(try #require(exported.first?.split(separator: " ").first))
        let rejected = try runSSH(knownHosts: ["\(pattern) \(TestHostKeys.ed25519)", "\(pattern) \(TestHostKeys.ecdsaP256)"])
        #expect(rejected.contains("Host key verification failed"), "\(rejected)")
    }

    /// The bastion's current host key, learned through a first connect.
    private func bastionKey() async throws -> SSHHostPublicKey {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        try await connect(store)
        let line = try #require(store.openSSHKnownHostsLines().first)
        let fields = line.split(separator: " ")
        try #require(fields.count == 3)
        let key = try #require(Data(base64Encoded: String(fields[2])).flatMap(SSHHostPublicKey.init(wireBlob:)))
        try #require(key.algorithm == fields[1])
        return key
    }

    private func expectHostKeyChanged(_ store: KnownHostsStore) async {
        do {
            try await connect(store)
            Issue.record("connected despite a pin for a different key")
        } catch DriverError.sshHostKeyChanged {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    /// `ssh` checks a port with no `[host]:port` line against the bare host
    /// line, the one for port 22. A port pinned by fingerprint alone has no
    /// line of its own, so the export must leave the port-22 key out when it
    /// differs from that pin; otherwise `ssh` accepts on that port a key the
    /// built-in client refuses.
    @Test func portPinnedByAnotherFingerprintIsNotOpenedByThePortTwentyTwoKey() async throws {
        try #require(server.port != 22)
        let key = try await bastionKey()

        // The fallback itself: only a bare line, and the port is not 22.
        let fallback = try runSSH(knownHosts: ["\(server.host) \(key.openSSHString)"])
        #expect(fallback.contains("Permission denied"), "\(fallback)")

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: server.host, port: 22, key: key) == .recordedFirstUse)
        #expect(store.evaluate(host: server.host, port: server.port, fingerprint: TestHostKeys.ed25519Fingerprint)
            == .recordedFirstUse)

        let exported = store.openSSHKnownHostsLines()
        #expect(exported.isEmpty, "\(exported)")
        let refused = try runSSH(knownHosts: exported)
        #expect(refused.contains("Host key verification failed"), "\(refused)")
        await expectHostKeyChanged(store)
    }

    /// The same layout with the port pinned to the key the bastion presents:
    /// both clients accept it, so the port-22 line stays.
    @Test func portPinnedByTheSameFingerprintKeepsThePortTwentyTwoKey() async throws {
        try #require(server.port != 22)
        let key = try await bastionKey()

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: server.host, port: 22, key: key) == .recordedFirstUse)
        #expect(store.evaluate(host: server.host, port: server.port, fingerprint: key.fingerprint) == .recordedFirstUse)

        let exported = store.openSSHKnownHostsLines()
        #expect(exported == ["\(server.host) \(key.openSSHString)"])
        let accepted = try runSSH(knownHosts: exported)
        #expect(accepted.contains("Permission denied"), "\(accepted)")
        try await connect(store)
    }

    /// A `[host]:port` line stops the fallback even when its key is of
    /// another type than the one the server presents: `ssh` reports a
    /// changed key instead of checking the bare line, so the export keeps
    /// the port-22 line. `HostKeyAlgorithms` restricts the client to the
    /// port-22 key's type, as a server offering only that key would.
    @Test func portPinnedToAKeyOfAnotherTypeIsNotOpenedByThePortTwentyTwoKey() async throws {
        try #require(server.port != 22)
        let key = try await bastionKey()
        let other = key.algorithm == "ssh-ed25519" ? TestHostKeys.ecdsaKey : TestHostKeys.ed25519Key
        let algorithms = key.algorithm == "ssh-rsa" ? "rsa-sha2-512,rsa-sha2-256" : key.algorithm

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: server.host, port: 22, key: key) == .recordedFirstUse)
        #expect(store.evaluate(host: server.host, port: server.port, key: other) == .recordedFirstUse)

        let exported = store.openSSHKnownHostsLines()
        #expect(exported == [
            "\(server.host) \(key.openSSHString)",
            "[\(server.host)]:\(server.port) \(other.openSSHString)",
        ])
        let refused = try runSSH(knownHosts: exported, options: ["HostKeyAlgorithms=\(algorithms)"])
        #expect(refused.contains("Host key verification failed"), "\(refused)")
        await expectHostKeyChanged(store)
    }

    /// A `[host]:port` line `ssh` cannot load does not stop the fallback:
    /// `ssh` skips it as a parse error and accepts the bare port-22 line.
    /// The export leaves such a line out and, since the port then has no
    /// line, the differing port-22 line as well.
    @Test(arguments: [OpenSSHKeyBlobs.unknownAlgorithm, OpenSSHKeyBlobs.rsa(bits: 768)])
    func portPinnedToAKeySSHCannotLoadIsNotOpenedByThePortTwentyTwoKey(blob: Data) async throws {
        try #require(server.port != 22)
        let key = try await bastionKey()
        let unloadable = try #require(SSHHostPublicKey(wireBlob: blob))

        // The fallback itself: the unloadable line is skipped.
        let fallback = try runSSH(knownHosts: [
            "\(server.host) \(key.openSSHString)",
            "[\(server.host)]:\(server.port) \(unloadable.openSSHString)",
        ])
        #expect(fallback.contains("Permission denied"), "\(fallback)")

        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: server.host, port: 22, key: key) == .recordedFirstUse)
        #expect(store.evaluate(host: server.host, port: server.port, key: unloadable) == .recordedFirstUse)

        let exported = store.openSSHKnownHostsLines()
        #expect(exported.isEmpty, "\(exported)")
        let refused = try runSSH(knownHosts: exported)
        #expect(refused.contains("Host key verification failed"), "\(refused)")
        await expectHostKeyChanged(store)
    }

    /// Runs `/usr/bin/ssh` against the bastion with only `knownHosts` trusted
    /// and returns its standard error. The user's configuration, keys and
    /// agent are kept out so the result depends on the host key alone.
    /// `options` are extra `-o` settings, all fixed by the tests.
    private func runSSH(knownHosts: [String], options: [String] = []) throws -> String {
        let file = temporaryURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try (knownHosts.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-F", "/dev/null",
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(file.path)",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "IdentityAgent=none",
            "-o", "PubkeyAuthentication=no",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "ConnectTimeout=10",
        ] + options.flatMap { ["-o", $0] } + [
            "-p", String(server.port),
            "-l", server.username,
            server.host,
            "true",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
