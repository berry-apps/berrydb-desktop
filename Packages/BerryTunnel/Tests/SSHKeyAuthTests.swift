@preconcurrency import Citadel
import BerryDriverKit
import Crypto
import Foundation
import NIOCore
import Testing

@testable import BerryTunnel

/// Public-key auth from private key files, end to end up to the method
/// handed to the SSH client: file, passphrase, decoder, and the conversion
/// into the client's key types. No server is needed; fixtures are committed
/// files, so the result does not depend on the local OpenSSH.
@Suite("SSH key auth")
struct SSHKeyAuthTests {
    private typealias Fixtures = OpenSSHKeyFixtures
    private static let message = Data("berrydb key auth test message".utf8)

    private func path(_ type: String, _ name: String) throws -> String {
        try Fixtures.directory.appendingPathComponent(type).appendingPathComponent(name).path
    }

    private func config(keyPath: String, passphrase: String? = nil) -> SSHConfig {
        SSHConfig(host: "bastion.example", port: 22, username: "deploy",
                  privateKeyPath: keyPath, keyPassphrase: passphrase)
    }

    private func message(of error: any Error) -> String {
        (error as? DriverError)?.errorDescription ?? "\(error)"
    }

    private func failure(_ keyPath: String, passphrase: String? = nil) async -> String {
        do {
            _ = try await SSHTunnel.authMethod(for: config(keyPath: keyPath, passphrase: passphrase))
            return "no error"
        } catch {
            return message(of: error)
        }
    }

    // MARK: Keys that load

    @Test(arguments: OpenSSHKeyFixtures.types)
    func loadsUnencryptedKeys(type: String) async throws {
        _ = try await SSHTunnel.authMethod(for: config(keyPath: try path(type, "unencrypted")))
    }

    /// ssh-keygen 10.6 writes aes256-ctr with 32 bcrypt rounds by default.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func loadsKeysEncryptedWithTheCurrentSSHKeygenDefaults(type: String) async throws {
        _ = try await SSHTunnel.authMethod(
            for: config(keyPath: try path(type, "aes256-ctr-a32"), passphrase: Fixtures.passphrase))
    }

    @Test func readsAClassicPEMRSAKey() async throws {
        _ = try await SSHTunnel.authMethod(for: config(keyPath: try path("pem", "rsa-pkcs1")))
        _ = try await SSHTunnel.authMethod(
            for: config(keyPath: try path("pem", "rsa-pkcs1-encrypted"), passphrase: Fixtures.passphrase))
    }

    /// Every decoded key signs, and the signature verifies against the
    /// public key ssh-keygen wrote, so the private half reached the SSH
    /// client intact.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func convertedKeySignsForItsPublicKey(type: String) throws {
        let decoded = try OpenSSHPrivateKeyFile.decode(try Fixtures.unencrypted(type), passphrase: nil)
        let blob = try Fixtures.publicKeyBlob(type)
        var buffer = ByteBuffer(bytes: blob)
        let keyType = buffer.readLengthPrefixedString()
        #expect(keyType == decoded.keyType)

        switch try CitadelPrivateKey(decoded) {
        case .ed25519(let key):
            let raw = buffer.readLengthPrefixed() ?? []
            let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
            #expect(publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .rsa(let key):
            let publicKey = try Insecure.RSA.PublicKey.read(from: &buffer)
            let signature: Insecure.RSA.Signature = try key.signature(for: Self.message)
            #expect(publicKey.isValidSignature(signature, for: Self.message))
            #expect(!publicKey.isValidSignature(signature, for: Data("another message".utf8)))
        case .p256(let key):
            _ = buffer.readLengthPrefixedString()
            let point = buffer.readLengthPrefixed() ?? []
            let publicKey = try P256.Signing.PublicKey(x963Representation: point)
            #expect(publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p384(let key):
            _ = buffer.readLengthPrefixedString()
            let point = buffer.readLengthPrefixed() ?? []
            let publicKey = try P384.Signing.PublicKey(x963Representation: point)
            #expect(publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p521(let key):
            _ = buffer.readLengthPrefixedString()
            let point = buffer.readLengthPrefixed() ?? []
            let publicKey = try P521.Signing.PublicKey(x963Representation: point)
            #expect(publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        }
    }

    @Test func toleratesBlankLinesBeforeTheKey() async throws {
        let contents = Data("\n  \n".utf8) + (try Fixtures.unencrypted("ed25519"))
        _ = try await SSHTunnel.loadPrivateKey(contents, passphrase: nil)
    }

    // MARK: Messages

    @Test func wrongPassphraseSaysSo() async throws {
        for file in [try path("ed25519", "aes256-ctr-a16"), try path("ecdsa-p384", "aes256-gcm@openssh.com-a16"),
                     try path("pem", "rsa-pkcs1-encrypted")] {
            let text = await failure(file, passphrase: "not-the-passphrase")
            #expect(text.contains("passphrase is wrong"), "\(text)")
        }
    }

    @Test func missingPassphraseAsksForIt() async throws {
        for file in [try path("rsa", "aes256-ctr-a16"), try path("pem", "rsa-pkcs1-encrypted")] {
            let text = await failure(file)
            #expect(text.contains("protected by a passphrase"), "\(text)")
        }
    }

    /// A key that cannot be parsed is reported as unreadable, never as a
    /// passphrase problem.
    @Test func damagedKeyIsNotBlamedOnThePassphrase() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.payload[parts.payload.count - 1] ^= 0x7F
        do {
            _ = try await SSHTunnel.loadPrivateKey(parts.armored(), passphrase: Fixtures.passphrase)
            Issue.record("expected an error")
        } catch {
            let text = message(of: error)
            #expect(text.contains("damaged"), "\(text)")
            #expect(!text.contains("passphrase"), "\(text)")
        }
    }

    @Test func unsupportedCipherNamesItAndHowToConvert() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.cipher = "blowfish-cbc"
        do {
            _ = try await SSHTunnel.loadPrivateKey(parts.armored(), passphrase: Fixtures.passphrase)
            Issue.record("expected an error")
        } catch {
            let text = message(of: error)
            #expect(text.contains("blowfish-cbc"), "\(text)")
            #expect(text.contains("ssh-keygen -p -f"), "\(text)")
        }
    }

    @Test func roundsAboveTheLimitAreExplained() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = 2_000_000
        do {
            _ = try await SSHTunnel.loadPrivateKey(parts.armored(), passphrase: Fixtures.passphrase)
            Issue.record("expected an error")
        } catch {
            let text = message(of: error)
            #expect(text.contains("2000000") && text.contains("1048576"), "\(text)")
        }
    }

    @Test func securityKeysAreNamedAsUnsupported() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.publicKey = OpenSSHKeyFileParts.string(Array("sk-ssh-ed25519@openssh.com".utf8))
        do {
            _ = try await SSHTunnel.loadPrivateKey(parts.armored(), passphrase: nil)
            Issue.record("expected an error")
        } catch {
            #expect(message(of: error).contains("security key"), "\(message(of: error))")
        }
    }

    @Test func unreadableFileIsReported() async {
        let text = await failure("/nonexistent/berrydb-test-key")
        #expect(text.contains("cannot read private key"), "\(text)")
    }

    @Test func oversizedFileIsRefusedUnread() async throws {
        let path = NSTemporaryDirectory() + "berry_key_\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data(count: SSHPrivateKey.maximumFileSize + 1).write(to: URL(fileURLWithPath: path))
        let text = await failure(path)
        #expect(text.contains("damaged or is not a private key"), "\(text)")
    }

    // MARK: Password auth

    @Test func passwordIsUsedWhenNoKeyIsConfigured() async throws {
        for keyPath in [nil, ""] as [String?] {
            let ssh = SSHConfig(host: "bastion.example", port: 22, username: "deploy",
                                password: "test-only-password", privateKeyPath: keyPath)
            _ = try await SSHTunnel.authMethod(for: ssh)
        }
    }

    @Test func neitherPasswordNorKeyIsReported() async {
        do {
            _ = try await SSHTunnel.authMethod(for: SSHConfig(host: "bastion.example", port: 22, username: "deploy"))
            Issue.record("expected an error")
        } catch {
            #expect(message(of: error).contains("missing password or private key"))
        }
    }
}

private extension ByteBuffer {
    mutating func readLengthPrefixed() -> [UInt8]? {
        guard let length = readInteger(as: UInt32.self) else { return nil }
        return readBytes(length: Int(length))
    }

    mutating func readLengthPrefixedString() -> String? {
        readLengthPrefixed().map { String(decoding: $0, as: UTF8.self) }
    }
}
