@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
import Testing

@testable import BerryTunnel

/// Reads classic PEM keys in-process. Fixtures are generated at test time with
/// `ssh-keygen` and the system `openssl`; the tool is only used to create keys
/// and to print the matching public key, never by the code under test.
@Suite("PEM private keys")
struct PEMPrivateKeyTests {
    private static let message = Data("berrydb pem test message".utf8)
    private static let passphrase = "s3cret-pass"

    // MARK: Fixture helpers

    private func makeDir() throws -> String {
        let dir = NSTemporaryDirectory() + "berry_pem_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: [String]) throws -> String {
        String(decoding: try run(tool, arguments, binary: true), as: UTF8.self)
    }

    private func run(_ tool: String, _ arguments: [String], binary: Bool) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.toolFailed(tool, arguments) }
        return data
    }

    private enum Failure: Error { case toolFailed(String, [String]) }

    private func sshKeygen(_ arguments: [String]) throws -> String {
        try run("/usr/bin/ssh-keygen", arguments)
    }

    /// Generates a key with ssh-keygen and returns its path.
    private func generate(
        _ dir: String, name: String, type: String, bits: String? = nil, format: String, passphrase: String = ""
    ) throws -> String {
        let path = dir + "/" + name
        var arguments = ["-q", "-t", type, "-m", format, "-N", passphrase, "-f", path]
        if let bits { arguments += ["-b", bits] }
        try sshKeygen(arguments)
        return path
    }

    /// Public key wire blob as printed by `ssh-keygen -y`.
    private func publicBlob(of path: String, passphrase: String = "") throws -> Data {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let line = try sshKeygen(["-y", "-P", passphrase, "-f", path])
        let fields = line.split(whereSeparator: \.isWhitespace)
        return try #require(Data(base64Encoded: String(fields[1])))
    }

    private func sshString(_ bytes: Data) -> Data {
        var length = UInt32(bytes.count).bigEndian
        return Data(bytes: &length, count: 4) + bytes
    }

    // MARK: Verification

    private func expectRSA(_ parsed: PEMPrivateKey.ParsedKey, blob: Data) throws {
        guard case .rsa(let key) = parsed else { Issue.record("expected an RSA key"); return }
        let publicKey = try #require(key.publicKey as? Insecure.RSA.PublicKey)
        // ssh-rsa blob: string "ssh-rsa", mpint e, mpint n. rawRepresentation is mpint e, mpint n.
        #expect(blob == sshString(Data("ssh-rsa".utf8)) + publicKey.rawRepresentation)
        // A signature proves the private exponent is usable, not only the public half.
        // Signing uses the private exponent, so a signature that verifies against
        // the public key from ssh-keygen proves the parsed `d` is correct, not only `n` and `e`.
        let signature: Insecure.RSA.Signature = try key.signature(for: Self.message)
        var buffer = ByteBuffer(data: blob)
        buffer.moveReaderIndex(forwardBy: 4 + "ssh-rsa".utf8.count)  // Skip the key type string.
        let reference = try Insecure.RSA.PublicKey.read(from: &buffer)
        #expect(reference.isValidSignature(signature, for: Self.message))
        #expect(!reference.isValidSignature(signature, for: Data("another message".utf8)))
    }

    private func expectEd25519(_ parsed: PEMPrivateKey.ParsedKey, blob: Data) throws {
        guard case .ed25519(let key) = parsed else { Issue.record("expected an Ed25519 key"); return }
        #expect(blob == sshString(Data("ssh-ed25519".utf8)) + sshString(key.publicKey.rawRepresentation))
        let signature = try key.signature(for: Self.message)
        #expect(key.publicKey.isValidSignature(signature, for: Self.message))
    }

    /// `blob` holds string type, string curve, string Q (uncompressed point).
    private func expectECDSA(_ parsed: PEMPrivateKey.ParsedKey, blob: Data) throws {
        guard case .ecdsa(let key) = parsed else { Issue.record("expected an ECDSA key"); return }
        let point = Data(blob.suffix(from: blob.endIndex - pointLength(for: key)))
        switch key {
        case .p256(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p384(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        case .p521(let key):
            #expect(point == key.publicKey.x963Representation)
            #expect(key.publicKey.isValidSignature(try key.signature(for: Self.message), for: Self.message))
        }
    }

    private func pointLength(for key: OpenSSHECDSAKey.Key) -> Int {
        switch key {
        case .p256: return 65
        case .p384: return 97
        case .p521: return 133
        }
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    // MARK: RSA

    @Test func readsPKCS1RSA() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "rsa", format: "PEM")
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN RSA PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    @Test func readsAESEncryptedPKCS1RSA() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "rsa", format: "PEM", passphrase: Self.passphrase)
        let pem = try read(path)
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        try expectRSA(
            PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase),
            blob: publicBlob(of: path, passphrase: Self.passphrase))
    }

    @Test(arguments: ["-aes128", "-aes192", "-aes256", "-des3"])
    func readsEveryLegacyCipher(cipher: String) throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "rsa", format: "PEM")
        let encrypted = dir + "/enc"
        try run("/usr/bin/openssl", ["rsa", "-in", plain, cipher, "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        let pem = try read(encrypted)
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob(of: plain))
    }

    @Test func readsDES3EncryptedLegacyPEM() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "rsa", format: "PEM")
        let encrypted = dir + "/enc"
        try run("/usr/bin/openssl", ["rsa", "-in", plain, "-des3", "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        let pem = try read(encrypted)
        #expect(pem.contains("DES-EDE3-CBC"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob(of: plain))
    }

    @Test func readsPKCS8RSA() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "rsa", format: "PKCS8")
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    @Test func readsEncryptedPKCS8RSA() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "rsa", format: "PKCS8", passphrase: Self.passphrase)
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectRSA(
            PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase),
            blob: publicBlob(of: path, passphrase: Self.passphrase))
    }

    /// The system LibreSSL writes PBES2 with the default HMAC-SHA1 function.
    @Test(arguments: ["aes128", "aes192", "aes256", "des3"])
    func readsPBES2EncryptedPKCS8RSA(cipher: String) throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "rsa", format: "PKCS8")
        let encrypted = dir + "/enc"
        try run("/usr/bin/openssl", [
            "pkcs8", "-topk8", "-in", plain, "-v2", cipher,
            "-passout", "pass:" + Self.passphrase, "-out", encrypted,
        ])
        let pem = try read(encrypted)
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectRSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob(of: plain))
    }

    /// OpenSSL 3 and later write HMAC-SHA256 by default. Needs a Homebrew
    /// OpenSSL, which the system LibreSSL does not provide as such.
    @Test(.enabled(if: Self.modernOpenSSL != nil, "needs OpenSSL 3 or newer for the HMAC-SHA256 default"))
    func readsPBES2WithHMACSHA256() throws {
        // The system LibreSSL has no `-v2prf` option, so HMAC-SHA256 (the
        // OpenSSL 3 default) can only be produced with a Homebrew OpenSSL.
        let tool = try #require(Self.modernOpenSSL)
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "rsa", format: "PKCS8")
        let encrypted = dir + "/enc"
        try run(tool, ["pkcs8", "-topk8", "-in", plain, "-v2", "aes-256-cbc", "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        let der = try #require(Data(base64Encoded: try read(encrypted)
            .split(separator: "\n").dropFirst().dropLast().joined()))
        // Evidence that the fixture really uses the SHA-256 function: its OID, RFC 8018 B.1.2.
        #expect(der.range(of: Data(OID.hmacWithSHA256)) != nil)
        try expectRSA(
            PEMPrivateKey.parse(pem: try read(encrypted), passphrase: Self.passphrase),
            blob: publicBlob(of: plain))
    }

    @Test(.enabled(if: Self.modernOpenSSL != nil, "needs OpenSSL 3 or newer to write encrypted Ed25519 PKCS#8"))
    func readsEncryptedPKCS8Ed25519() throws {
        let tool = try #require(Self.modernOpenSSL)
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = dir + "/plain"
        let encrypted = dir + "/enc"
        try run(tool, ["genpkey", "-algorithm", "ed25519", "-out", plain])
        try run(tool, ["pkcs8", "-topk8", "-in", plain, "-v2", "aes-256-cbc", "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        // SubjectPublicKeyInfo for Ed25519 ends with the 32-byte public key.
        let spki = try run(tool, ["pkey", "-in", plain, "-pubout", "-outform", "DER"], binary: true)
        let blob = sshString(Data("ssh-ed25519".utf8)) + sshString(spki.suffix(32))
        let pem = try read(encrypted)
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectEd25519(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: blob)
    }

    private static let modernOpenSSL: String? = {
        ["/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"].first { path in
            guard FileManager.default.isExecutableFile(atPath: path) else { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["version"]
            let out = Pipe()
            process.standardOutput = out
            guard (try? process.run()) != nil else { return false }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            // "OpenSSL 3.5.0 8 Apr 2025": the system LibreSSL says "LibreSSL 3.3.6" and lacks the needed options.
            let words = text.split(separator: " ")
            guard words.count >= 2, words[0] == "OpenSSL",
                  let major = Int(words[1].prefix { $0 != "." }) else { return false }
            return major >= 3
        }
    }()

    // MARK: Elliptic curve and Ed25519

    @Test func readsSEC1P256() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "ecdsa", bits: "256", format: "PEM")
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN EC PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    @Test func readsEncryptedSEC1P384() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "ecdsa", bits: "384", format: "PEM")
        let encrypted = dir + "/enc"
        try run("/usr/bin/openssl", ["ec", "-in", plain, "-aes256", "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        let pem = try read(encrypted)
        #expect(pem.contains("Proc-Type: 4,ENCRYPTED"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob(of: plain))
    }

    /// ssh-keygen writes explicit curve parameters; `openssl ecparam` names the curve.
    @Test(arguments: ["prime256v1", "secp384r1", "secp521r1"], [false, true])
    func readsNamedCurveKeys(curve: String, pkcs8: Bool) throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var path = dir + "/k"
        try run("/usr/bin/openssl", ["ecparam", "-name", curve, "-genkey", "-noout", "-out", path])
        if pkcs8 {
            let converted = dir + "/k8"
            try run("/usr/bin/openssl", ["pkcs8", "-topk8", "-nocrypt", "-in", path, "-out", converted])
            path = converted
        }
        let pem = try read(path)
        #expect(pem.hasPrefix(pkcs8 ? "-----BEGIN PRIVATE KEY-----" : "-----BEGIN EC PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    @Test func readsPKCS8P256() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "ecdsa", bits: "256", format: "PKCS8")
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    @Test func readsPKCS8P521() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try generate(dir, name: "k", type: "ecdsa", bits: "521", format: "PKCS8")
        try expectECDSA(PEMPrivateKey.parse(pem: try read(path), passphrase: nil), blob: publicBlob(of: path))
    }

    /// Neither `ssh-keygen` nor the system LibreSSL can write Ed25519 PKCS#8, so
    /// the file is assembled from the fixed RFC 8410 prefix and a CryptoKit key.
    @Test func readsPKCS8Ed25519() throws {
        let seed = Curve25519.Signing.PrivateKey()
        let prefix: [UInt8] = [0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]
        let der = Data(prefix) + seed.rawRepresentation
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        let blob = sshString(Data("ssh-ed25519".utf8)) + sshString(seed.publicKey.rawRepresentation)
        try expectEd25519(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: blob)
    }

    @Test func readsEncryptedPKCS8P256() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = dir + "/plain"
        let encrypted = dir + "/enc"
        try run("/usr/bin/openssl", ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", plain])
        try run("/usr/bin/openssl", ["pkcs8", "-topk8", "-in", plain, "-v2", "aes256", "-passout", "pass:" + Self.passphrase, "-out", encrypted])
        let pem = try read(encrypted)
        #expect(pem.hasPrefix("-----BEGIN ENCRYPTED PRIVATE KEY-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: Self.passphrase), blob: publicBlob(of: plain))
    }

    /// `openssl ecparam -genkey` writes an EC PARAMETERS block ahead of the key.
    @Test func skipsECParametersBlockBeforeTheKey() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/k"
        try run("/usr/bin/openssl", ["ecparam", "-name", "prime256v1", "-genkey", "-out", path])
        let pem = try read(path)
        #expect(pem.hasPrefix("-----BEGIN EC PARAMETERS-----"))
        try expectECDSA(PEMPrivateKey.parse(pem: pem, passphrase: nil), blob: publicBlob(of: path))
    }

    // MARK: Failures

    /// RFC 5958 allows only `[0]` attributes and the `[1]` public key after the
    /// private key; any other trailing field means the file is not what it claims.
    @Test func pkcs8WithUnexpectedTrailingFieldIsMalformed() {
        let prefix: [UInt8] = [0x30, 0x30, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]
        let der = Data(prefix) + Data(repeating: 7, count: 32) + Data([0x05, 0x00])
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        #expect(throws: PEMPrivateKey.Error.malformed) {
            _ = try PEMPrivateKey.parse(pem: pem, passphrase: nil)
        }
    }

    @Test func wrongPassphraseIsReportedAsWrongPassphrase() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let legacy = try read(try generate(dir, name: "a", type: "rsa", format: "PEM", passphrase: Self.passphrase))
        let pkcs8 = try read(try generate(dir, name: "b", type: "rsa", format: "PKCS8", passphrase: Self.passphrase))
        for pem in [legacy, pkcs8] {
            for wrong in ["wrong-pass", nil, ""] as [String?] {
                #expect(throws: PEMPrivateKey.Error.wrongPassphrase) {
                    _ = try PEMPrivateKey.parse(pem: pem, passphrase: wrong)
                }
            }
        }
    }

    @Test func truncatedDERIsMalformed() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for format in ["PEM", "PKCS8"] {
            let pem = try read(try generate(dir, name: "k" + format, type: "rsa", format: format))
            let lines = pem.split(separator: "\n").map(String.init)
            // Cut the base64 body in half but keep valid armor.
            let body = Array(lines[1..<(lines.count - 1)])
            let cut = body[0..<(body.count / 2)]
            let truncated = ([lines[0]] + cut + [lines[lines.count - 1]]).joined(separator: "\n")
            #expect(throws: PEMPrivateKey.Error.malformed) {
                _ = try PEMPrivateKey.parse(pem: truncated, passphrase: nil)
            }
        }
    }

    @Test func notAPEMBlockIsMalformed() {
        #expect(throws: PEMPrivateKey.Error.malformed) {
            _ = try PEMPrivateKey.parse(pem: "-----BEGIN PRIVATE KEY-----\n!!!\n-----END PRIVATE KEY-----\n", passphrase: nil)
        }
    }

    @Test func unsupportedSchemeIsReportedClearly() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let plain = try generate(dir, name: "plain", type: "rsa", format: "PKCS8")
        let encrypted = dir + "/enc"
        // PKCS#12 password-based encryption (PBES1), the pre-PBES2 scheme.
        try run("/usr/bin/openssl", [
            "pkcs8", "-topk8", "-in", plain, "-v1", "PBE-SHA1-RC4-128",
            "-passout", "pass:" + Self.passphrase, "-out", encrypted,
        ])
        do {
            _ = try PEMPrivateKey.parse(pem: try read(encrypted), passphrase: Self.passphrase)
            Issue.record("expected an unsupported-scheme error")
        } catch PEMPrivateKey.Error.unsupported(let message) {
            #expect(message.contains("ssh-keygen -p -o"))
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
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pem = try read(try generate(dir, name: "k", type: "rsa", format: "PKCS8"))
        let lines = pem.split(separator: "\n").map(String.init)
        let der = try #require(Data(base64Encoded: lines[1..<(lines.count - 1)].joined()))
        let padded = (der + Data([0x00])).base64EncodedString()
        let tampered = "-----BEGIN PRIVATE KEY-----\n\(padded)\n-----END PRIVATE KEY-----\n"
        #expect(throws: PEMPrivateKey.Error.malformed) {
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
