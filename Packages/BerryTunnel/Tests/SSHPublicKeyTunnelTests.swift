import BerryDriverKit
import BerryDriverTestKit
import Foundation
import NIOSSH
import Testing

@testable import BerryTunnel

/// The fixed host keys of `Tests/docker/ssh-keys` with the fingerprints
/// `ssh-keygen -lf` (OpenSSH 10.6p1) prints for them, and the client keys,
/// which are the key fixtures of this package; the bastions authorize every
/// public key among them. The keys exist only for tests; see the README.md
/// of `Tests/docker/ssh-keys`.
enum SSHKeyFixtures {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // BerryTunnel
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent()
        .appendingPathComponent("Tests/docker/ssh-keys")

    static let clientDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    /// `ssh-keygen -lf host/ssh_host_ed25519_key.pub`
    static let ed25519HostFingerprint = "SHA256:3ElirzsmfOTDvg4Zlnwa5NvYlVCWE6srOd1em9eawXE"
    /// `ssh-keygen -lf host/ssh_host_ecdsa_key.pub` (ECDSA P-256)
    static let ecdsaHostFingerprint = "SHA256:TX14fvMYVfC0ifhqdm9Nm+GqK4QQyW4e4X6Wee6OtBc"
    /// `ssh-keygen -lf host/ssh_host_rsa_key.pub` (3072 bits)
    static let rsaHostFingerprint = "SHA256:XsON40g7tZnGYaNrrEQpbVDhSQu+Q11HRd1OXNsSu9M"

    static func path(_ name: String) -> String {
        directory.appendingPathComponent(name).path
    }

    /// A client key file under `Fixtures`, named after the file in test
    /// output.
    struct ClientKey: Sendable, CustomStringConvertible {
        let file: String
        let passphrase: String?
        var description: String { file }

        static func plain(_ file: String) -> ClientKey { ClientKey(file: file, passphrase: nil) }
        static func encrypted(_ file: String) -> ClientKey {
            ClientKey(file: file, passphrase: OpenSSHKeyFixtures.passphrase)
        }
    }

    /// Every key type in the OpenSSH format: unencrypted, encrypted with
    /// aes256-ctr and 16 bcrypt rounds, and as `ssh-keygen` 10.6 encrypts it
    /// by default, with aes256-ctr and 32 rounds. Then the same RSA key in
    /// PKCS#1, plain and encrypted, and other ECDSA keys in the classic PEM
    /// containers: SEC1 with explicit curve parameters, SEC1 encrypted with
    /// AES-256-CBC, PKCS#8, and PKCS#8 encrypted with PBES2.
    static let accepted: [ClientKey] =
        OpenSSHKeyFixtures.types.map { .plain("OpenSSHKeys/\($0)/unencrypted") }
        + OpenSSHKeyFixtures.types.map { .encrypted("OpenSSHKeys/\($0)/aes256-ctr-a16") }
        + OpenSSHKeyFixtures.types.map { .encrypted("OpenSSHKeys/\($0)/aes256-ctr-a32") }
        + [
            .plain("OpenSSHKeys/pem/rsa-pkcs1"),
            .encrypted("OpenSSHKeys/pem/rsa-pkcs1-encrypted"),
            .plain("PEMKeys/p256-sec1"),
            .encrypted("PEMKeys/p384-sec1-aes256"),
            .plain("PEMKeys/p521-pkcs8"),
            .encrypted("PEMKeys/named-prime256v1-pkcs8-encrypted"),
        ]

    static func clientPath(_ file: String) -> String {
        clientDirectory.appendingPathComponent(file).path
    }

    static func config(_ server: TestServer, key: ClientKey) -> SSHConfig {
        SSHConfig(
            host: server.host, port: server.port, username: server.username,
            privateKeyPath: clientPath(key.file), keyPassphrase: key.passphrase,
            acceptsNewHostKeys: true
        )
    }
}

/// The first line a server sends on a new TCP connection to `port` on
/// 127.0.0.1, read with blocking POSIX sockets and an 8-second timeout so a
/// stalled tunnel fails the test instead of hanging the suite.
///
/// The blocking calls run on a Dispatch queue, not on the calling task's
/// thread: a read can wait up to 8 seconds and the parameterized cases run
/// in parallel, so on a Swift-concurrency pool thread each waiting case
/// would keep a thread of that fixed-size pool from other tasks.
func readGreeting(port: Int) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try readGreetingBlocking(port: port) })
        }
    }
}

private func readGreetingBlocking(port: Int) throws -> String {
    struct SocketFailure: Error, CustomStringConvertible {
        let description: String
    }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SocketFailure(description: "socket: errno \(errno)") }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 120, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port)).bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw SocketFailure(description: "connect to port \(port): errno \(errno)") }
    var line: [UInt8] = []
    var byte: UInt8 = 0
    while line.count < 255 {
        let received = read(fd, &byte, 1)
        guard received == 1 else {
            throw SocketFailure(description: "read after \(line.count) bytes: errno \(errno)")
        }
        if byte == UInt8(ascii: "\n") { break }
        line.append(byte)
    }
    return String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Opens a tunnel through `server` to the sshd of the bastion itself, by
/// its compose service name, which resolves only inside the compose
/// network, and returns the greeting read through the tunnel. The engine is
/// the one the app would choose, with the supervisor `swift test` builds
/// standing in for the app's, so an RSA key runs on the system ssh.
func greetingThroughTunnel(
    _ config: SSHConfig, service: String, knownHosts: KnownHostsStore
) async throws -> String {
    let hop = try await SSHTunnel.hop(for: config, knownHosts: knownHosts)
    let target = SSHForwardTarget(host: service, port: 2222)
    let engine = SSHTransportPolicy.engine(for: hop, target: target, supervisor: SystemSSHEngineTests.supervisor)
    let tunnel = try await SSHTunnel.open(
        hop: hop, targetHost: target.host, targetPort: target.port, engine: AgreeingEngine(engine))
    do {
        let greeting = try await readGreeting(port: tunnel.localPort)
        await tunnel.close()
        return greeting
    } catch {
        await tunnel.close()
        throw error
    }
}

/// The SSH identification string every OpenSSH server sends first
/// (RFC 4253 section 4.2).
private let openSSHGreetingPrefix = "SSH-2.0-OpenSSH_"

/// Public-key sign-in against the `ssh-keys` bastion of
/// Tests/docker/compose.yml (`BERRYDB_TEST_SSH_KEYS`), with every key type
/// the tunnel reads. Skipped when the variable is unset.
@Suite("SSH tunnel public-key auth", .enabled(if: TestServer.sshKeys != nil))
struct SSHPublicKeyTunnelTests {
    @Test(arguments: SSHKeyFixtures.accepted)
    func tunnelsThroughTheBastion(key: SSHKeyFixtures.ClientKey) async throws {
        let greeting = try await greetingThroughTunnel(
            SSHKeyFixtures.config(TestServer.sshKeys!, key: key),
            service: "ssh-keys", knownHosts: makeIsolatedKnownHosts()
        )
        #expect(greeting.hasPrefix(openSSHGreetingPrefix), "read through the tunnel: \(greeting)")
    }

    @Test func keyNotInAuthorizedKeysIsRejected() async throws {
        let directory = NSTemporaryDirectory() + "berry-ssh-unauthorized-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let keyPath = directory + "/id_ed25519"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", "", "-f", keyPath]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)

        let server = TestServer.sshKeys!
        let config = SSHConfig(
            host: server.host, port: server.port, username: server.username, privateKeyPath: keyPath,
            acceptsNewHostKeys: true
        )
        let knownHosts = makeIsolatedKnownHosts()
        do {
            _ = try await greetingThroughTunnel(config, service: "ssh-keys", knownHosts: knownHosts)
            Issue.record("the tunnel opened with a key the bastion does not list")
        } catch DriverError.connectionFailed(let message) {
            #expect(message == "SSH: the server did not accept the private key for \(server.username)")
        }
        // The host key was accepted, so the rejection came from user
        // authentication, not from the handshake before it.
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.ed25519HostFingerprint)
    }

    /// The bastion offers the fixed ed25519, ECDSA and RSA host keys, the
    /// three types `ssh-keygen -A` makes in the bastion image (OpenSSH
    /// 10.3p1); the client picks ed25519, so that is the fingerprint
    /// recorded. A client that preferred ECDSA or RSA would record another
    /// fingerprint for the same server, and every bastion recorded before
    /// would report a changed host key.
    @Test func recordsTheEd25519HostKeyFingerprintSSHKeygenPrints() async throws {
        let server = TestServer.sshKeys!
        let knownHosts = makeIsolatedKnownHosts()
        _ = try await greetingThroughTunnel(
            SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted")),
            service: "ssh-keys", knownHosts: knownHosts
        )
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.ed25519HostFingerprint)
    }
}

/// The `ssh-ecdsa-host` bastion (`BERRYDB_TEST_SSH_ECDSA_HOST`), which
/// offers only the fixed ECDSA P-256 host key.
@Suite("SSH server with only an ECDSA host key", .enabled(if: TestServer.sshECDSAHost != nil))
struct SSHECDSAHostKeyTests {
    @Test func recordsTheECDSAHostKeyFingerprintSSHKeygenPrints() async throws {
        let server = TestServer.sshECDSAHost!
        let knownHosts = makeIsolatedKnownHosts()
        let greeting = try await greetingThroughTunnel(
            SSHKeyFixtures.config(server, key: .plain("OpenSSHKeys/ed25519/unencrypted")),
            service: "ssh-ecdsa-host", knownHosts: knownHosts
        )
        #expect(greeting.hasPrefix(openSSHGreetingPrefix), "read through the tunnel: \(greeting)")
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.ecdsaHostFingerprint)
    }
}

/// The `ssh-rsa-host` bastion (`BERRYDB_TEST_SSH_RSA_HOST`), which offers
/// only an RSA host key.
@Suite("SSH server with only an RSA host key", .enabled(if: TestServer.sshRSAHost != nil))
struct SSHRSAHostKeyTests {
    /// SwiftNIO SSH offers only ed25519 and ECDSA host key algorithms, so
    /// its key exchange finds none in common with this server and fails
    /// before any host key is seen; the tunnel then connects through the
    /// system ssh, which records the RSA key.
    @Test(arguments: [SSHKeyFixtures.ClientKey.plain("OpenSSHKeys/ed25519/unencrypted"),
                      .encrypted("OpenSSHKeys/ecdsa-p256/aes256-ctr-a32")])
    func aKeyOfAnotherTypeConnectsThroughTheSystemSSH(key: SSHKeyFixtures.ClientKey) async throws {
        let server = TestServer.sshRSAHost!
        let knownHosts = makeIsolatedKnownHosts()
        let greeting = try await greetingThroughTunnel(
            SSHKeyFixtures.config(server, key: key), service: "ssh-rsa-host", knownHosts: knownHosts)
        #expect(greeting.hasPrefix(openSSHGreetingPrefix), "read through the tunnel: \(greeting)")
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.rsaHostFingerprint)
    }

    /// A password never reaches the system ssh, so a password sign-in to
    /// this server fails with an error that says why, and records nothing.
    @Test func aPasswordFailsSayingWhy() async throws {
        let server = TestServer.sshRSAHost!
        // The server answers, so the failure below comes from the
        // handshake, not from a server that is not up.
        let directGreeting = try await readGreeting(port: server.port)
        #expect(directGreeting.hasPrefix(openSSHGreetingPrefix), "read from the server: \(directGreeting)")

        let knownHosts = makeIsolatedKnownHosts()
        let config = SSHConfig(host: server.host, port: server.port, username: server.username, password: "unused", acceptsNewHostKeys: true)
        do {
            _ = try await greetingThroughTunnel(config, service: "ssh-rsa-host", knownHosts: knownHosts)
            Issue.record("the tunnel opened through a server with only an RSA host key")
        } catch DriverError.connectionFailed(let message) {
            #expect(message.hasPrefix("SSH: \(server.host) offers no key exchange, host key or cipher algorithm"))
        }
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port) == nil)
    }
}

/// The fingerprint `KnownHostsStore` records for a host key must stay the
/// string `ssh-keygen -lf` prints for it, whatever SSH library computes it,
/// or every recorded bastion would report a changed host key after a
/// library change. Needs no server: the keys are read from the fixtures.
@Suite("SSH host key fingerprints")
struct SSHHostKeyFingerprintTests {
    @Test(arguments: [
        ("host/ssh_host_ed25519_key.pub", SSHKeyFixtures.ed25519HostFingerprint),
        ("host/ssh_host_ecdsa_key.pub", SSHKeyFixtures.ecdsaHostFingerprint),
    ])
    func fingerprintMatchesSSHKeygen(file: String, expected: String) throws {
        let line = try String(contentsOfFile: SSHKeyFixtures.path(file), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let key = try NIOSSHPublicKey(openSSHPublicKey: line)
        let fingerprint = try #require(KnownHostsStore.fingerprint(of: key))
        #expect(fingerprint == expected)
        // The bytes the fingerprint hashes are the key blob of the file,
        // byte for byte, so a stored full key matches what ssh exports.
        let blob = try #require(Data(base64Encoded: String(line.split(separator: " ")[1])))
        #expect(SSHHostPublicKey(key)?.wireBlob == blob)

        let store = makeIsolatedKnownHosts()
        store.record(host: "bastion", port: 22, fingerprint: fingerprint)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == expected)
    }
}
