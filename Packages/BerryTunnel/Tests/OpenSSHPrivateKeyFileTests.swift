import Foundation
import Testing

@testable import BerryTunnel

/// Reads `openssh-key-v1` files: every key type and every cipher
/// `ssh-keygen` writes, from committed fixtures, plus files damaged in each
/// way the format can be damaged.
///
/// The bcrypt KDF and the bit-flip sweep take about 50 CPU-seconds in a
/// debug build. Run as parallel test cases on the cooperative pool they
/// held every pool thread while they ran, so other tests in the same
/// process could not resume: in a local run, trivial tests next to this
/// suite reported 6 s each. So the suite runs one test case at a time, and
/// the heavy work runs on a thread of its own through `KeyDecodingPool`,
/// as `SSHTunnel.loadPrivateKey` runs the KDF: at most one core is busy and
/// no pool thread waits for it.
@Suite("OpenSSH private key files", .serialized)
struct OpenSSHPrivateKeyFileTests {
    private typealias Fixtures = OpenSSHKeyFixtures

    private func decode(_ contents: Data, passphrase: String? = nil) throws -> SSHPrivateKey {
        try OpenSSHPrivateKeyFile.decode(contents, passphrase: passphrase)
    }

    private func decodeOffThePool(_ contents: Data, passphrase: String?) async throws -> SSHPrivateKey {
        try await offThePool { try OpenSSHPrivateKeyFile.decode(contents, passphrase: passphrase) }
    }

    private func offThePool<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await KeyDecodingPool(maximumAbandoned: 1).runKeyDerivation(work)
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
    func decodesEveryCipherAndRoundCount(variant: OpenSSHKeyFixtures.Variant) async throws {
        let envelope = try OpenSSHPrivateKeyFile.parseEnvelope(try Fixtures.encrypted(variant))
        #expect(envelope.cipher.name == variant.cipher)
        guard case .bcrypt(let salt, let rounds) = envelope.kdf else {
            Issue.record("expected the bcrypt KDF")
            return
        }
        #expect(salt.count == 16)  // SALT_LEN in sshkey.c
        #expect(rounds == UInt32(variant.rounds))

        let key = try await decodeOffThePool(try Fixtures.encrypted(variant), passphrase: Fixtures.passphrase)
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
    func wrongPassphraseIsReportedAsSuch(cipher: String) async throws {
        let file = try Fixtures.encrypted(.init(type: "ed25519", cipher: cipher, rounds: 16))
        await #expect(throws: SSHKeyError.wrongPassphrase) {
            _ = try await decodeOffThePool(file, passphrase: "not-the-passphrase")
        }
    }

    @Test func missingPassphraseIsReportedAsRequired() throws {
        let file = try Fixtures.encrypted(.init(type: "ecdsa-p256", cipher: "aes256-ctr", rounds: 32))
        for passphrase in [nil, ""] as [String?] {
            #expect(throws: SSHKeyError.passphraseRequired) { _ = try decode(file, passphrase: passphrase) }
        }
    }

    // MARK: KDF rounds

    /// The file is refused as it is read, before any key derivation: without
    /// a passphrase none could begin.
    @Test(arguments: [UInt32(1 << 12) + 1, 1 << 20, UInt32.max])
    func roundsAboveTheLimitAreRejected(rounds: UInt32) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = rounds
        #expect(throws: SSHKeyError.kdfRoundsAboveLimit(rounds)) {
            _ = try decode(parts.armored(), passphrase: Fixtures.passphrase)
        }
        #expect(throws: SSHKeyError.kdfRoundsAboveLimit(rounds)) {
            _ = try OpenSSHPrivateKeyFile.parseEnvelope(parts.armored())
        }
    }

    /// The default of `ssh-keygen` 10.6 is 32.
    @Test(arguments: [UInt32(32), 320, 1 << 12])
    func roundsUpToTheLimitAreAccepted(accepted: UInt32) throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = accepted
        let envelope = try OpenSSHPrivateKeyFile.parseEnvelope(parts.armored())
        guard case .bcrypt(_, let rounds) = envelope.kdf else {
            Issue.record("expected the bcrypt KDF")
            return
        }
        #expect(rounds == accepted)
        #expect(BcryptPBKDF.maximumRounds == 1 << 12)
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
    func everyBitFlipIsHandled(type: String) async throws {
        let binary = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted(type)).binary()
        let original = try decode(try Fixtures.unencrypted(type))
        // Issues are collected and recorded here: `Issue.record` on the
        // sweep's own thread would not be attributed to this test.
        let problems = try await offThePool { () -> [String] in
            var problems: [String] = []
            for index in binary.indices {
                for bit in [0, 7] {
                    var damaged = binary
                    damaged[index] ^= UInt8(1 << bit)
                    do {
                        let key = try OpenSSHPrivateKeyFile.decode(OpenSSHKeyFileParts.armor(damaged), passphrase: nil)
                        if key.publicKeyBlob != original.publicKeyBlob {
                            problems.append("byte \(index) bit \(bit) decoded to another public key")
                        }
                    } catch is SSHKeyError {
                    } catch {
                        problems.append("unexpected error \(error) at byte \(index)")
                    }
                }
            }
            return problems
        }
        for problem in problems {
            Issue.record(Comment(rawValue: problem))
        }
    }
}
