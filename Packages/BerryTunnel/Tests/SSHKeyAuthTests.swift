import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// Public-key auth from OpenSSH private keys. Uses ssh-keygen to make
/// real keys of each type — no server needed, just key parsing.
@Suite("SSH key auth")
struct SSHKeyAuthTests {
    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "berry_ssh_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func generateKey(type: String, passphrase: String = "", into dir: String) throws -> String {
        let path = dir + "/" + type
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-t", type, "-N", passphrase, "-f", path, "-q"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return path
    }

    private func config(keyPath: String, passphrase: String? = nil) -> SSHConfig {
        SSHConfig(host: "bastion.example", port: 22, username: "deploy",
                  privateKeyPath: keyPath, keyPassphrase: passphrase)
    }

    @Test func acceptsEd25519RSAAndECDSAKeys() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

 // ECDSA parsing is our own — all three curves must load.
        for type in ["ed25519", "rsa", "ecdsa"] {
            let path = try generateKey(type: type, into: dir)
            #expect(throws: Never.self) {
                _ = try SSHTunnel.authMethod(for: config(keyPath: path))
            }
        }
    }

    @Test func openSSHKeyWithLeadingBlankLineStillLoads() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generateKey(type: "ed25519", into: dir)
        let original = try String(contentsOfFile: path, encoding: .utf8)
        try ("\n  \n" + original).write(toFile: path, atomically: true, encoding: .utf8)

        #expect(throws: Never.self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path))
        }
    }

    @Test func ecdsaCurves384And521Parse() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for bits in ["384", "521"] {
            let path = dir + "/ecdsa\(bits)"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            process.arguments = ["-t", "ecdsa", "-b", bits, "-N", "", "-f", path, "-q"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(throws: Never.self) {
                _ = try SSHTunnel.authMethod(for: config(keyPath: path))
            }
        }
    }

    @Test func encryptedECDSAFailsWithAClearMessage() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generateKey(type: "ecdsa", passphrase: "s3cret", into: dir)

        var thrown: Error?
        do { _ = try SSHTunnel.authMethod(for: config(keyPath: path, passphrase: "s3cret")) }
        catch { thrown = error }

        let message = (thrown as? DriverError)?.errorDescription ?? ""
        #expect(message.contains("ECDSA"))
    }

    @Test func decryptsEncryptedKeyOnlyWithTheRightPassphrase() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generateKey(type: "ed25519", passphrase: "s3cret", into: dir)

        #expect(throws: Never.self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path, passphrase: "s3cret"))
        }
        #expect(throws: (any Error).self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path, passphrase: "wrong"))
        }
    }

    /// A classic PKCS1/PKCS8 PEM key (e.g. Oracle Cloud's downloadable .key
    /// file) — `-m PEM` forces ssh-keygen's old output format instead of the
    /// OpenSSH-format default, which is the format Citadel cannot read itself.
    private func generatePEMKey(type: String, passphrase: String = "", into dir: String) throws -> String {
        let path = dir + "/" + type + "-pem"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-t", type, "-m", "PEM", "-N", passphrase, "-f", path, "-q"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return path
    }

    @Test func readsAClassicPEMRSAKey() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generatePEMKey(type: "rsa", into: dir)

        let original = try String(contentsOfFile: path, encoding: .utf8)
        #expect(original.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"), "test setup must actually produce the old PEM format")

        #expect(throws: Never.self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path))
        }

        // Reading must never modify the user's key file.
        let after = try String(contentsOfFile: path, encoding: .utf8)
        #expect(after == original, "the key file on disk must not be modified")
    }

    @Test func readsAPassphraseProtectedPEMKeyOnlyWithTheRightPassphrase() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generatePEMKey(type: "rsa", passphrase: "s3cret", into: dir)

        #expect(throws: Never.self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path, passphrase: "s3cret"))
        }
        #expect(throws: (any Error).self) {
            _ = try SSHTunnel.authMethod(for: config(keyPath: path, passphrase: "wrong"))
        }
    }
}
