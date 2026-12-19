@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
import Testing

@testable import BerryTunnel

/// Reads classic PEM keys in-process. Fixtures are committed under
/// `Fixtures/PEMKeys`, written by `ssh-keygen`, the system LibreSSL and
/// OpenSSL (`generate.sh` there), so no tool runs at test time and the
/// OpenSSL 3 formats are always covered.
@Suite("PEM private keys")
struct PEMPrivateKeyTests {
    private static let message = Data("berrydb pem test message".utf8)
    private static let passphrase = "berrydb-test-only-passphrase"

    // MARK: Fixture helpers

    private static var directory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent("PEMKeys")
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: Self.directory.appendingPathComponent(name), encoding: .utf8)
    }

    /// The public key blob of `<key>.pub`, which `ssh-keygen -y` wrote.
    private func publicBlob(_ key: String) throws -> Data {
        let fields = try read(key + ".pub").split(whereSeparator: \.isWhitespace)
        return try #require(Data(base64Encoded: String(fields[1])))
    }

    private func sshString(_ bytes: Data) -> Data {
        var length = UInt32(bytes.count).bigEndian
        return Data(bytes: &length, count: 4) + bytes
    }

    // MARK: Verification

    private func expectRSA(_ parsed: SSHPrivateKey, blob: Data) throws {
        #expect([UInt8](blob) == parsed.publicKeyBlob)
        guard case .rsa(let key) = try CitadelPrivateKey(parsed) else { Issue.record("expected an RSA key"); return }
        let publicKey = try #require(key.publicKey as? Insecure.RSA.PublicKey)
        // ssh-rsa blob: string "ssh-rsa", mpint e, mpint n. rawRepresentation is mpint e, mpint n.
        #expect(blob == sshString(Data("ssh-rsa".utf8)) + publicKey.rawRepresentation)
        // Signing uses the private exponent, so a signature that verifies against
        // the public key from ssh-keygen proves the parsed `d` is correct, not only `n` and `e`.
        let signature: Insecure.RSA.Signature = try key.signature(for: Self.message)
        var buffer = ByteBuffer(data: blob)
        buffer.moveReaderIndex(forwardBy: 4 + "ssh-rsa".utf8.count)  // Skip the key type string.
        let reference = try Insecure.RSA.PublicKey.read(from: &buffer)
        #expect(reference.isValidSignature(signature, for: Self.message))
        #expect(!reference.isValidSignature(signature, for: Data("another message".utf8)))
    }

    private func expectEd25519(_ parsed: SSHPrivateKey, blob: Data) throws {
        #expect([UInt8](blob) == parsed.publicKeyBlob)
        guard case .ed25519(let key) = try CitadelPrivateKey(parsed) else { Issue.record("expected an Ed25519 key"); return }
        #expect(blob == sshString(Data("ssh-ed25519".utf8)) + sshString(key.publicKey.rawRepresentation))
        let signature = try key.signature(for: Self.message)
        #expect(key.publicKey.isValidSignature(signature, for: Self.message))
    }

    /// `blob` holds string type, string curve, string Q (uncompressed point).
    private func expectECDSA(_ parsed: SSHPrivateKey, blob: Data) throws {
        #expect([UInt8](blob) == parsed.publicKeyBlob)
        guard case .ecdsa(let curve, _, _) = parsed.material else { Issue.record("expected an ECDSA key"); return }
        let point = Data(blob.suffix(from: blob.endIndex - curve.pointLength))
        switch try CitadelPrivateKey(parsed) {
        case .p256(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p384(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p521(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        default:
            Issue.record("expected an ECDSA key")
        }
    }

    // MARK: RSA

    @Test func readsPKCS1RSA() throws {
        let pem = try read("rsa-pkcs1")
        #expect(pem.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("rsa"))
    }

    /// `ssh-keygen -m PEM` encrypts with AES-128-CBC.
    @Test func readsAESEncryptedPKCS1RSA() throws {
        let pem = try read("rsa-pkcs1-encrypted")
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("rsa"))
    }

    /// `openssl rsa -aes128 | -aes192 | -aes256 | -des3`.
    @Test(arguments: ["aes128", "aes192", "aes256", "des3"])
    func readsEveryLegacyCipher(cipher: String) throws {
        let pem = try read("rsa-pkcs1-" + cipher)
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        #expect(pem.contains(cipher == "des3" ? "DES-EDE3-CBC" : "AES-\(cipher.dropFirst(3))-CBC"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("rsa"))
    }

    @Test func readsPKCS8RSA() throws {
        let pem = try read("rsa-pkcs8")
        #expect(pem.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("rsa"))
    }

    @Test func readsEncryptedPKCS8RSA() throws {
        let pem = try read("rsa-pkcs8-encrypted")
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("rsa"))
    }

    /// The system LibreSSL writes PBES2 with the default HMAC-SHA1 function.
    @Test(arguments: ["aes128", "aes192", "aes256", "des3"])
    func readsPBES2EncryptedPKCS8RSA(cipher: String) throws {
        let pem = try read("rsa-pkcs8-pbes2-" + cipher)
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("rsa"))
    }

    /// OpenSSL 3 and later write HMAC-SHA256 by default.
    @Test func readsPBES2WithHMACSHA256() throws {
        let pem = try read("rsa-pkcs8-pbes2-sha256")
        let der = try #require(Data(base64Encoded: pem.split(separator: "\n").dropFirst().dropLast().joined()))
        // Evidence that the fixture really uses the SHA-256 function: its OID, RFC 8018 B.1.2.
        #expect(der.range(of: Data(OID.hmacWithSHA256)) != nil)
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("rsa"))
    }

    // MARK: Elliptic curve and Ed25519

    /// ssh-keygen writes explicit curve parameters.
    @Test func readsSEC1P256() throws {
        let pem = try read("p256-sec1")
        #expect(pem.hasPrefix("-----BEGIN EC PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("p256"))
    }

    @Test func readsEncryptedSEC1P384() throws {
        let pem = try read("p384-sec1-aes256")
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("p384"))
    }

    /// `openssl ecparam` names the curve.
    @Test(arguments: ["prime256v1", "secp384r1", "secp521r1"], [false, true])
    func readsNamedCurveKeys(curve: String, pkcs8: Bool) throws {
        let pem = try read("named-\(curve)-" + (pkcs8 ? "pkcs8" : "sec1"))
        #expect(pem.hasPrefix(pkcs8 ? "-----BEGIN PRIVATE KEY-----" : "-----BEGIN EC PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("named-" + curve))
    }

    @Test func readsPKCS8P256() throws {
        let pem = try read("p256-pkcs8")
        #expect(pem.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("p256"))
    }

    @Test func readsPKCS8P521() throws {
        try expectECDSA(PEMPrivateKey.parse(pem: try read("p521-pkcs8"), passphrase: nil), blob: publicBlob("p521"))
    }

    /// Assembled from the fixed RFC 8410 prefix and a CryptoKit key.
    @Test func readsPKCS8Ed25519() throws {
        let seed = Curve25519.Signing.PrivateKey()
        let prefix: [UInt8] = [0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]
        let der = Data(prefix) + seed.rawRepresentation
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        let blob = sshString(Data("ssh-ed25519".utf8)) + sshString(seed.publicKey.rawRepresentation)
        try expectEd25519(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: blob)
    }

    /// Written by OpenSSL; the public key is kept as SubjectPublicKeyInfo DER,
    /// which for Ed25519 ends with the 32-byte key.
    @Test func readsEncryptedPKCS8Ed25519() throws {
        let spki = try Data(contentsOf: Self.directory.appendingPathComponent("ed25519.spki.der"))
        let blob = sshString(Data("ssh-ed25519".utf8)) + sshString(spki.suffix(32))
        let pem = try read("ed25519-pkcs8-encrypted")
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectEd25519(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: blob)
    }

    @Test func readsEncryptedPKCS8P256() throws {
        let pem = try read("named-prime256v1-pkcs8-encrypted")
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob("named-prime256v1"))
    }

    /// `openssl ecparam -genkey` writes an EC PARAMETERS block ahead of the key.
    @Test func skipsECParametersBlockBeforeTheKey() throws {
        let pem = try read("ec-parameters-sec1")
        #expect(pem.hasPrefix("-----BEGIN EC PARAMETERS-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob("ec-parameters"))
    }

    // MARK: Failures

    /// RFC 5958 allows only `[0]` attributes and the `[1]` public key after the
    /// private key; any other trailing field means the file is not what it claims.
    @Test func pkcs8WithUnexpectedTrailingFieldIsMalformed() {
        let prefix: [UInt8] = [0x30, 0x30, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]
        let der = Data(prefix) + Data(repeating: 7, count: 32) + Data([0x05, 0x00])
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        #expect(throws: SSHKeyError.malformed) {
            _ = try PEMPrivateKey.parse(pem: pem, passphrase: nil)
        }
    }

    @Test func wrongOrMissingPassphraseIsReportedAsSuch() throws {
        for pem in [try read("rsa-pkcs1-encrypted"), try read("rsa-pkcs8-encrypted")] {
            #expect(throws: SSHKeyError.wrongPassphrase) {
                _ = try PEMPrivateKey.parse(pem: pem, passphrase: "wrong-pass")
            }
            for missing in [nil, ""] as [String?] {
                #expect(throws: SSHKeyError.passphraseRequired) {
                    _ = try PEMPrivateKey.parse(pem: pem, passphrase: missing)
                }
            }
        }
    }

    @Test func truncatedDERIsMalformed() throws {
        for name in ["rsa-pkcs1", "rsa-pkcs8"] {
            let lines = try read(name).split(separator: "\n").map(String.init)
            // Cut the base64 body in half but keep valid armor.
            let body = Array(lines[1..<(lines.count - 1)])
            let cut = body[0..<(body.count / 2)]
            let truncated = ([lines[0]] + cut + [lines[lines.count - 1]]).joined(separator: "\n")
            #expect(throws: SSHKeyError.malformed) {
                _ = try PEMPrivateKey.parse(pem: truncated, passphrase: nil)
            }
        }
    }

    @Test func notAPEMBlockIsMalformed() {
        #expect(throws: SSHKeyError.malformed) {
            _ = try PEMPrivateKey.parse(pem: "-----BEGIN PRIVATE KEY-----\n!!!\n-----END PRIVATE KEY-----\n", passphrase: nil)
        }
    }

    /// PKCS#12 password-based encryption (PBES1), the scheme before PBES2.
    @Test func unsupportedSchemeIsReportedClearly() throws {
        do {
            _ = try PEMPrivateKey.parse(pem: try read("rsa-pkcs8-pbes1"), passphrase: Self.passphrase)
            Issue.record("expected an unsupported-scheme error")
        } catch SSHKeyError.unsupported(let message) {
            #expect(message.contains("ssh-keygen -p -f"))
        }
    }

    // MARK: Structural guards

    @Test func derReaderRejectsOverlongAndIndefiniteLengths() {
        // Long form used for a length below 128.
        var overlong = DERReader([0x30, 0x81, 0x01, 0x00])
        #expect(throws: DERReader.Malformed.self) { _ = try overlong.read(tag: 0x30) }
        // Indefinite length.
        var indefinite = DERReader([0x30, 0x80, 0x00, 0x00])
        #expect(throws: DERReader.Malformed.self) { _ = try indefinite.read(tag: 0x30) }
        // Length larger than the data that follows.
        var tooLong = DERReader([0x04, 0x05, 0x01])
        #expect(throws: DERReader.Malformed.self) { _ = try tooLong.read(tag: 0x04) }
        // Integer with a redundant leading zero.
        var padded = DERReader([0x02, 0x02, 0x00, 0x01])
        #expect(throws: DERReader.Malformed.self) { _ = try padded.readUnsignedInteger() }
    }

    @Test func trailingBytesAfterTheKeyAreRejected() throws {
        let pem = try read("rsa-pkcs8")
        let lines = pem.split(separator: "\n").map(String.init)
        let der = try #require(Data(base64Encoded: lines[1..<(lines.count - 1)].joined()))
        let padded = (der + Data([0x00])).base64EncodedString()
        let tampered = "-----BEGIN PRIVATE KEY-----\n\(padded)\n-----END PRIVATE KEY-----\n"
        #expect(throws: SSHKeyError.malformed) {
            _ = try PEMPrivateKey.parse(pem: tampered, passphrase: nil)
        }
    }

    /// A launched process would be blocked by the App Sandbox, and would put a
    /// passphrase or key outside this process.
    @Test func sshTunnelNoLongerLaunchesAProcess() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("Process("), "\(file.lastPathComponent) launches a process")
        }
    }
}
