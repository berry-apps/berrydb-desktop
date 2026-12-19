@preconcurrency import Citadel
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryTunnel

/// Public-key login against the sshd bastion of Tests/docker/compose.yml
/// (`BERRYDB_TEST_SSH`, host:port:user:pass), which authorizes the public
/// keys of the OpenSSH key fixtures. `SSHTunnel.open` authenticates while it
/// connects; no local connection is made, so no target server is needed.
/// Skipped when the variable is unset.
@Suite("SSH key login", .enabled(if: TestServer.ssh != nil))
struct SSHKeyLoginTests {
    private typealias Fixtures = OpenSSHKeyFixtures

    private func config(keyPath: String, passphrase: String?) -> SSHConfig {
        let server = TestServer.ssh!
        return SSHConfig(host: server.host, port: server.port, username: server.username,
                         privateKeyPath: keyPath, keyPassphrase: passphrase)
    }

    private func path(_ directory: String, _ name: String) throws -> String {
        try Fixtures.directory.appendingPathComponent(directory).appendingPathComponent(name).path
    }

    private func logIn(keyPath: String, passphrase: String?) async throws {
        let tunnel = try await SSHTunnel.open(
            config(keyPath: keyPath, passphrase: passphrase),
            targetHost: "127.0.0.1", targetPort: 2222,
            knownHosts: makeIsolatedKnownHosts())
        await tunnel.close()
    }

    /// ssh-keygen 10.6 writes aes256-ctr with 32 bcrypt rounds by default.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func logsInWithAKeyEncryptedWithTheSSHKeygenDefaults(type: String) async throws {
        try await logIn(keyPath: try path(type, "aes256-ctr-a32"), passphrase: Fixtures.passphrase)
    }

    @Test(arguments: OpenSSHKeyFixtures.types)
    func logsInWithAnUnencryptedKey(type: String) async throws {
        try await logIn(keyPath: try path(type, "unencrypted"), passphrase: nil)
    }

    /// The same RSA key as `rsa/`, in the encrypted PKCS#1 PEM format.
    @Test func logsInWithAnEncryptedPEMKey() async throws {
        try await logIn(keyPath: try path("pem", "rsa-pkcs1-encrypted"), passphrase: Fixtures.passphrase)
    }

    /// The tunnel also offers legacy `ssh-rsa` (SHA-1) after the SHA-2
    /// algorithms, so a login through it would not show which one the
    /// server took. This login offers only rsa-sha2-512 and rsa-sha2-256
    /// (RFC 8332).
    @Test func rsaKeyLogsInWithSHA2SignaturesAlone() async throws {
        let key = try await SSHTunnel.loadPrivateKey(
            atPath: try path("rsa", "aes256-ctr-a32"), passphrase: Fixtures.passphrase)
        guard case .rsa(let rsa) = try CitadelPrivateKey(key) else {
            Issue.record("not an RSA key")
            return
        }
        let server = TestServer.ssh!
        let client = try await SSHClient.connect(
            host: server.host, port: server.port,
            authenticationMethod: .rsaSHA2(username: server.username, privateKey: rsa, includeSHA1Fallback: false),
            hostKeyValidator: .acceptAnything(),
            reconnect: .never)
        try await client.close()
    }

    /// A key the server does not list is refused, so the logins above were
    /// decided by the keys.
    @Test func keyNotAuthorizedOnTheServerIsRefused() async throws {
        let keyPath = try Fixtures.directory.deletingLastPathComponent()
            .appendingPathComponent("PEMKeys").appendingPathComponent("p256-sec1").path
        do {
            try await logIn(keyPath: keyPath, passphrase: nil)
            Issue.record("expected the login to be refused")
        } catch {
            let text = (error as? DriverError)?.errorDescription ?? "\(error)"
            #expect(text.contains("allAuthenticationOptionsFailed"), "\(text)")
        }
    }
}
