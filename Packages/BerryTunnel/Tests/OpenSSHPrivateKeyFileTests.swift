import Foundation
import Testing

@testable import BerryTunnel

/// Reads `openssh-key-v1` files: every key type and every cipher
/// `ssh-keygen` writes, from committed fixtures, plus files damaged in each
/// way the format can be damaged.
@Suite("OpenSSH private key files")
struct OpenSSHPrivateKeyFileTests {
    private typealias Fixtures = OpenSSHKeyFixtures

    private func decode(_ contents: Data, passphrase: String? = nil) throws -> SSHPrivateKey {
        try OpenSSHPrivateKeyFile.decode(contents, passphrase: passphrase)
    }

    // MARK: Fixtures written by ssh-keygen

    @Test(arguments: OpenSSHKeyFixtures.types)
    func decodesUnencryptedKeys(type: String) throws {
        let key = try decode(try Fixtures.unencrypted(type))
        #expect(key.publicKeyBlob == (try Fixtures.publicKeyBlob(type)))
        #expect(key.comment == Fixtures.comment(type))
        switch (type, key.material) {
        case ("ed25519", .ed25519(let seed, let publicKey)):
            #expect(seed.count == 32)
            #expect(publicKey.count == 32)
        case ("rsa", .rsa(let rsa)):
            #expect(rsa.modulus.count == 384)  // ssh-keygen -b 3072
            #expect(rsa.publicExponent == [0x01, 0x00, 0x01])
        case ("ecdsa-p256", .ecdsa(.p256, let scalar, let point)):
            #expect(scalar.count == 32 && point.count == 65)
        case ("ecdsa-p384", .ecdsa(.p384, let scalar, let point)):
            #expect(scalar.count == 48 && point.count == 97)
        case ("ecdsa-p521", .ecdsa(.p521, let scalar, let point)):
            #expect(scalar.count == 66 && point.count == 133)
        default:
            Issue.record("\(type) decoded as \(key.keyType)")
        }
    }

    /// Each encrypted fixture is the unencrypted key of its directory
    /// re-encrypted by `ssh-keygen -p -Z <cipher> -a <rounds>`, so it must
    /// decode to exactly the same key.
    @Test(arguments: OpenSSHKeyFixtures.encryptedVariants)
    func decodesEveryCipherAndRoundCount(variant: OpenSSHKeyFixtures.Variant) throws {
        let envelope = try OpenSSHPrivateKeyFile.parseEnvelope(try Fixtures.encrypted(variant))
        #expect(envelope.cipher.name == variant.cipher)
        guard case .bcrypt(let salt, let rounds) = envelope.kdf else {
            Issue.record("expected the bcrypt KDF")
            return
        }
        #expect(salt.count == 16)  // SALT_LEN in sshkey.c
        #expect(rounds == UInt32(variant.rounds))

        let key = try decode(try Fixtures.encrypted(variant), passphrase: Fixtures.passphrase)
        #expect(key == (try decode(try Fixtures.unencrypted(variant.type))))
        #expect(key.publicKeyBlob == (try Fixtures.publicKeyBlob(variant.type)))
    }

    @Test func decodesTheSmallestRoundCount() throws {
        let key = try decode(try Fixtures.file("ed25519", "aes256-ctr-a1"), passphrase: Fixtures.passphrase)
        #expect(key == (try decode(try Fixtures.unencrypted("ed25519"))))
    }

    @Test func acceptsBlankLinesAndCarriageReturnsAroundTheArmor() throws {
        let text = String(decoding: try Fixtures.unencrypted("ed25519"), as: UTF8.self)
        let reformatted = "\n  \n" + text.replacingOccurrences(of: "\n", with: "\r\n") + "\n\n"
        #expect(try decode(Data(reformatted.utf8)) == (try decode(try Fixtures.unencrypted("ed25519"))))
    }

    @Test func ignoresAPassphraseForAnUnencryptedKey() throws {
        #expect(throws: Never.self) { _ = try decode(try Fixtures.unencrypted("rsa"), passphrase: "anything") }
    }

    // MARK: Passphrases

    /// Ciphers without authentication fail through the check integers, the
    /// AEAD ciphers through their tag; both mean a wrong passphrase.
    @Test(arguments: OpenSSHKeyFixtures.ciphers)
    func wrongPassphraseIsReportedAsSuch(cipher: String) throws {
        let file = try Fixtures.encrypted(.init(type: "ed25519", cipher: cipher, rounds: 16))
        #expect(throws: SSHKeyError.wrongPassphrase) { _ = try decode(file, passphrase: "not-the-passphrase") }
    }

    @Test func missingPassphraseIsReportedAsRequired() throws {
        let file = try Fixtures.encrypted(.init(type: "ecdsa-p256", cipher: "aes256-ctr", rounds: 32))
        for passphrase in [nil, ""] as [String?] {
            #expect(throws: SSHKeyError.passphraseRequired) { _ = try decode(file, passphrase: passphrase) }
        }
    }

    // MARK: KDF rounds

    /// OpenSSH refuses more than 2^20 rounds (`MAX_KDF_ROUNDS` in sshkey.c),
    /// and the check runs before any key derivation.
    @Test(arguments: [UInt32(1 << 20) + 1, UInt32.max])
    func roundsAboveTheOpenSSHLimitAreRejected(rounds: UInt32) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = rounds
        #expect(throws: SSHKeyError.kdfRoundsAboveLimit(rounds)) {
            _ = try decode(parts.armored(), passphrase: Fixtures.passphrase)
        }
    }

    @Test func roundsAtTheOpenSSHLimitAreAccepted() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = 1 << 20
        let envelope = try OpenSSHPrivateKeyFile.parseEnvelope(parts.armored())
        guard case .bcrypt(_, let rounds) = envelope.kdf else {
            Issue.record("expected the bcrypt KDF")
            return
        }
        #expect(rounds == 1 << 20)
        #expect(BcryptPBKDF.maximumRounds == 1 << 20)
    }

    @Test func zeroRoundsIsMalformed() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = 0
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test func emptySaltIsMalformed() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.kdfOptions = OpenSSHKeyFileParts.string([]) + UInt32(16).bigEndianBytes
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    // MARK: Unknown algorithms

    @Test func unknownCipherIsReportedByName() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.cipher = "aes256-ofb"
        #expect(throws: SSHKeyError.unsupportedCipher("aes256-ofb")) {
            _ = try decode(parts.armored(), passphrase: Fixtures.passphrase)
        }
    }

    @Test func unknownKDFIsReportedByName() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.kdf = "scrypt"
        #expect(throws: SSHKeyError.unsupportedKDF("scrypt")) {
            _ = try decode(parts.armored(), passphrase: Fixtures.passphrase)
        }
    }

    /// sshkey.c refuses a cipher without a KDF and a KDF without a cipher.
    @Test func cipherAndKDFMustBothBeNoneOrBothBeSet() throws {
        var cipherOnly = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        cipherOnly.cipher = "aes256-ctr"
        #expect(throws: SSHKeyError.malformed) { _ = try decode(cipherOnly.armored(), passphrase: Fixtures.passphrase) }

        var kdfOnly = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        kdfOnly.cipher = "none"
        #expect(throws: SSHKeyError.malformed) { _ = try decode(kdfOnly.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test(arguments: [
        "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com",
        "ssh-ed25519-cert-v01@openssh.com", "ssh-dss", "ssh-ed448",
    ])
    func unsupportedKeyTypesAreReportedByName(type: String) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.publicKey = OpenSSHKeyFileParts.string(Array(type.utf8)) + OpenSSHKeyFileParts.string([UInt8](repeating: 1, count: 32))
        #expect(throws: SSHKeyError.unsupportedKeyType(type)) { _ = try decode(parts.armored()) }
    }

    // MARK: Structure

    @Test(arguments: [UInt32(0), 2])
    func exactlyOneKeyIsRequired(count: UInt32) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.keyCount = count
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored()) }
    }

    @Test func encryptedLengthMustBeAWholeNumberOfBlocks() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.encryptedLength -= 8
        parts.payload.removeLast(8)
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test(arguments: [UInt32.max, UInt32(1 << 31), 0])
    func encryptedLengthMustMatchTheBytesPresent(length: UInt32) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "chacha20-poly1305@openssh.com", rounds: 16)))
        parts.encryptedLength = length
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test func trailingBytesAfterTheTagAreRejected() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-gcm@openssh.com", rounds: 16)))
        parts.payload.append(0)
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test func oversizedLengthFieldsAreRejectedWithoutAllocating() {
        // Magic, then a cipher name that claims 4 GiB.
        let binary = Array("openssh-key-v1\0".utf8) + [0xFF, 0xFF, 0xFF, 0xFF] + Array("none".utf8)
        #expect(throws: SSHKeyError.malformed) { _ = try decode(OpenSSHKeyFileParts.armor(binary)) }
    }

    @Test func checkIntegerMismatchInAnUnencryptedKeyIsMalformed() throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.payload[0] ^= 0x01
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored()) }
    }

    /// Padding is 1, 2, 3, ... to the end of the private section (PROTOCOL.key
    /// section 3); OpenSSH accepts any length that keeps that sequence.
    @Test func paddingMustCountUpFromOne() throws {
        let original = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        let last = try #require(original.payload.last)
        try #require(last >= 1 && last < 8, "the fixture ends in padding")

        var longer = original
        longer.payload += (1...8).map { last + $0 }
        longer.encryptedLength += 8
        #expect(try decode(longer.armored()) == (try decode(original.armored())))

        var wrongValue = original
        wrongValue.payload[wrongValue.payload.count - 1] = last + 1
        #expect(throws: SSHKeyError.malformed) { _ = try decode(wrongValue.armored()) }

        var brokenSequence = original
        brokenSequence.payload += (1...7).map { last + $0 } + [0]
        brokenSequence.encryptedLength += 8
        #expect(throws: SSHKeyError.malformed) { _ = try decode(brokenSequence.armored()) }
    }

    /// The private section of an encrypted key is checked the same way once decrypted.
    @Test func paddingIsCheckedAfterDecryption() throws {
        let variant = OpenSSHKeyFixtures.Variant(type: "ed25519", cipher: "aes128-ctr", rounds: 16)
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(variant))
        // CTR mode: flipping a ciphertext bit flips the same plaintext bit,
        // and the last byte of the section is padding.
        parts.payload[parts.payload.count - 1] ^= 0x40
        #expect(throws: SSHKeyError.malformed) { _ = try decode(parts.armored(), passphrase: Fixtures.passphrase) }
    }

    @Test func envelopePublicKeyMustMatchThePrivateKey() throws {
        var flipped = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        flipped.publicKey[flipped.publicKey.count - 1] ^= 0x01
        #expect(throws: SSHKeyError.malformed) { _ = try decode(flipped.armored()) }

        var otherType = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ecdsa-p256"))
        otherType.publicKey = try Fixtures.publicKeyBlob("ed25519")
        #expect(throws: SSHKeyError.malformed) { _ = try decode(otherType.armored()) }
    }

    /// OpenSSH's `private2_uudecode` requires the BEGIN line at the very
    /// start; text before it is skipped here, as the PEM reader skips it.
    @Test func skipsTextBeforeTheBeginLine() throws {
        let key = try Fixtures.unencrypted("ed25519")
        let original = try decode(key)
        for prefix in ["comment\n", "a\r\nb\r\n\r\n", "  \t\n# key\n  ", "old line ends\r", "\r\n\t"] {
            #expect(try decode(Data(prefix.utf8) + key).publicKeyBlob == original.publicKeyBlob, "\(prefix)")
            #expect(OpenSSHPrivateKeyFile.isOpenSSHKey(Data(prefix.utf8) + key), "\(prefix)")
        }
        // The marker must begin its line.
        #expect(!OpenSSHPrivateKeyFile.isOpenSSHKey(Data("x".utf8) + key))
        #expect(throws: SSHKeyError.malformed) { _ = try decode(Data("x".utf8) + key) }
    }

    /// The RSA key handed to Citadel is re-encoded as an unencrypted
    /// OpenSSH file; decoding that file gives back the same key.
    @Test func rsaReencodingRoundTrips() throws {
        let pem = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PEMKeys/rsa-pkcs1")
        for contents in [try Fixtures.unencrypted("rsa"), try Data(contentsOf: pem)] {
            guard case .decoded(let key) = try SSHPrivateKey.prepare(fileContents: contents, passphrase: nil),
                  case .rsa(let components) = key.material
            else {
                Issue.record("not an RSA key")
                continue
            }
            let file = OpenSSHKeyEncoding.rsaPrivateKeyFile(components)
            #expect(try decode(Data(file.utf8)).material == key.material)
        }
    }

    /// The file the system SSH engine passes to `ssh-add -` is read by
    /// OpenSSH itself: loaded from a pipe into a throwaway ssh-agent, it is
    /// listed with the fixture's public key.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func keyFileIsReadByOpenSSH(type: String) throws {
        guard case .decoded(let key) = try SSHPrivateKey.prepare(
            fileContents: try Fixtures.unencrypted(type), passphrase: nil)
        else {
            Issue.record("the fixture needs a key derivation")
            return
        }
        let file = OpenSSHKeyEncoding.privateKeyPEM(key)
        let bytes = file.withUnsafeBytes { Data($0) }
        #expect(bytes.starts(with: Data((OpenSSHPrivateKeyFile.beginMarker + "\n").utf8)))
        #expect(bytes.suffix(OpenSSHPrivateKeyFile.endMarker.utf8.count + 1)
            == Data((OpenSSHPrivateKeyFile.endMarker + "\n").utf8))
        #expect(String(decoding: bytes, as: UTF8.self).split(separator: "\n").allSatisfy { $0.count <= 70 })
        #expect(try decode(bytes).material == key.material)

        let socket = "/tmp/bt-agent-\(UUID().uuidString.prefix(8))"
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", socket]
        agent.standardOutput = FileHandle.nullDevice
        try agent.run()
        defer {
            agent.terminate()
            agent.waitUntilExit()
            unlink(socket)
        }
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: socket) { usleep(20_000) }

        func sshAdd(_ arguments: [String], input: Data?) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
            process.arguments = arguments
            process.environment = ["SSH_AUTH_SOCK": socket]
            let inputPipe = Pipe()
            let output = Pipe()
            process.standardInput = inputPipe
            process.standardOutput = output
            try process.run()
            if let input { inputPipe.fileHandleForWriting.write(input) }
            try inputPipe.fileHandleForWriting.close()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return text
        }
        _ = try sshAdd(["-q", "-"], input: bytes)
        let fields = try sshAdd(["-L"], input: nil).split(whereSeparator: \.isWhitespace)
        try #require(fields.count >= 2)
        #expect([UInt8](Data(base64Encoded: String(fields[1])) ?? Data()) == (try Fixtures.publicKeyBlob(type)))
    }

    @Test func notAnOpenSSHKeyIsMalformed() {
        for text in [
            "", "not a key",
            "-----BEGIN OPENSSH PRIVATE KEY-----\n-----END OPENSSH PRIVATE KEY-----\n",
            "-----BEGIN OPENSSH PRIVATE KEY-----\n!!!!\n-----END OPENSSH PRIVATE KEY-----\n",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEA\n",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjIA\n-----END OPENSSH PRIVATE KEY-----\n",
        ] {
            #expect(throws: SSHKeyError.malformed, "\(text)") { _ = try decode(Data(text.utf8)) }
        }
    }

    @Test func filesFarLargerThanAnyKeyAreRefused() throws {
        let key = try Fixtures.unencrypted("ed25519")
        let padded = key + Data(repeating: 0x0A, count: SSHPrivateKey.maximumFileSize)
        #expect(throws: SSHKeyError.malformed) { _ = try decode(padded) }
        #expect(throws: SSHKeyError.malformed) { _ = try SSHPrivateKey.prepare(fileContents: padded, passphrase: nil) }
    }

    // MARK: Damaged files never crash

    /// Every prefix of every unencrypted fixture, and of encrypted ones whose
    /// length checks fail before any key derivation runs.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func everyTruncationIsRejected(type: String) throws {
        var files = [try Fixtures.unencrypted(type)]
        for cipher in ["aes256-gcm@openssh.com", "chacha20-poly1305@openssh.com", "aes256-cbc"] {
            files.append(try Fixtures.encrypted(.init(type: type, cipher: cipher, rounds: 16)))
        }
        for file in files {
            let binary = try OpenSSHKeyFileParts(armored: file).binary()
            for length in 0..<binary.count {
                #expect(throws: SSHKeyError.self) {
                    _ = try decode(OpenSSHKeyFileParts.armor(Array(binary.prefix(length))), passphrase: Fixtures.passphrase)
                }
            }
        }
    }

    /// A flipped bit anywhere in an unencrypted key: decoding may succeed
    /// (the comment, for instance, carries no check) but must never crash,
    /// and a key that does decode is still internally consistent.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func everyBitFlipIsHandled(type: String) throws {
        let binary = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted(type)).binary()
        let original = try decode(try Fixtures.unencrypted(type))
        for index in binary.indices {
            for bit in [0, 7] {
                var damaged = binary
                damaged[index] ^= UInt8(1 << bit)
                do {
                    let key = try decode(OpenSSHKeyFileParts.armor(damaged))
                    #expect(key.publicKeyBlob == original.publicKeyBlob)
                } catch is SSHKeyError {
                } catch {
                    Issue.record("unexpected error \(error) at byte \(index)")
                }
            }
        }
    }
}
