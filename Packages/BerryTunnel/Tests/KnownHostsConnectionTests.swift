import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// Host-key pinning against the Docker bastion (`sshd` in
/// `Tests/docker/compose.yml`). The bastion keeps its host keys on a tmpfs, so
/// every container start has new ones; each test learns the current key
/// through a first connect instead of hard-coding it.
@Suite("KnownHosts over a real SSH connection", .enabled(if: TestServer.ssh != nil))
struct KnownHostsConnectionTests {
    private var server: TestServer { TestServer.ssh! }

    private var config: SSHConfig {
        SSHConfig(host: server.host, port: server.port, username: server.username, password: server.password)
    }

    /// Opening the tunnel runs the handshake and authentication; no forwarded
    /// connection is made, so the target is never contacted.
    private func connect(_ store: KnownHostsStore) async throws {
        let tunnel = try await SSHTunnel.open(config, targetHost: "127.0.0.1", targetPort: 9, knownHosts: store)
        await tunnel.close()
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

    /// Runs `/usr/bin/ssh` against the bastion with only `knownHosts` trusted
    /// and returns its standard error. The user's configuration, keys and
    /// agent are kept out so the result depends on the host key alone.
    private func runSSH(knownHosts: [String]) throws -> String {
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
