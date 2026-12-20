@preconcurrency import Citadel
import BerryDriverKit
import Crypto
import Foundation
import NIOCore
import Testing

@testable import BerryTunnel

/// The method a connection hands to Citadel: the configured credential,
/// loaded by the tunnel and converted by the Citadel engine.
private func authMethod(for ssh: SSHConfig) async throws -> SSHAuthenticationMethod {
    try CitadelTransportEngine.authenticationMethod(
        username: ssh.username, credential: try await SSHTunnel.credential(for: ssh))
}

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
            _ = try await authMethod(for: config(keyPath: keyPath, passphrase: passphrase))
            return "no error"
        } catch {
            return message(of: error)
        }
    }

    /// Writes `contents` to a key file of its own and loads it the way a
    /// connection does: by path, through `authMethod(for:)`.
    private func loadKey(_ contents: Data, passphrase: String? = nil) async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keyPath = directory.path("key")
        try contents.write(to: URL(fileURLWithPath: keyPath))
        _ = try await authMethod(for: config(keyPath: keyPath, passphrase: passphrase))
    }

    private func failure(contents: Data, passphrase: String? = nil) async -> String {
        do {
            try await loadKey(contents, passphrase: passphrase)
            return "no error"
        } catch {
            return message(of: error)
        }
    }

    // MARK: Keys that load

    @Test(arguments: OpenSSHKeyFixtures.types)
    func loadsUnencryptedKeys(type: String) async throws {
        _ = try await authMethod(for: config(keyPath: try path(type, "unencrypted")))
    }

    /// ssh-keygen 10.6 writes aes256-ctr with 32 bcrypt rounds by default.
    @Test(arguments: OpenSSHKeyFixtures.types)
    func loadsKeysEncryptedWithTheCurrentSSHKeygenDefaults(type: String) async throws {
        _ = try await authMethod(
            for: config(keyPath: try path(type, "aes256-ctr-a32"), passphrase: Fixtures.passphrase))
    }

    @Test func readsAClassicPEMRSAKey() async throws {
        _ = try await authMethod(for: config(keyPath: try path("pem", "rsa-pkcs1")))
        _ = try await authMethod(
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
        try await loadKey(Data("\n  \n".utf8) + (try Fixtures.unencrypted("ed25519")))
    }

    /// Text pasted above the BEGIN line is skipped, as the PEM reader skips
    /// it, instead of sending the key to the PEM reader, which would call an
    /// OpenSSH key unsupported.
    @Test(arguments: ["Key for the staging bastion\n", "Comment: copied from the old laptop\r\n\r\n"])
    func readsAnOpenSSHKeyAfterTextBeforeTheBeginLine(prefix: String) async throws {
        try await loadKey(Data(prefix.utf8) + (try Fixtures.unencrypted("ed25519")))
        try await loadKey(
            Data(prefix.utf8) + (try Fixtures.encrypted(.init(type: "ecdsa-p256", cipher: "aes256-ctr", rounds: 16))),
            passphrase: Fixtures.passphrase)
    }

    // MARK: Messages

    /// Line breaks the OpenSSH reader does not split on: the key is not
    /// found, and is reported as damaged rather than as an unsupported type.
    @Test(arguments: ["comment\u{0B}", "comment\u{0C}", "comment\u{2028}"])
    func openSSHKeyAfterAnUnusualLineBreakIsReportedAsDamaged(prefix: String) async throws {
        let text = await failure(contents: Data(prefix.utf8) + (try Fixtures.unencrypted("ed25519")))
        #expect(text.contains("damaged or is not a private key"), "\(text)")
    }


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
        let text = await failure(contents: parts.armored(), passphrase: Fixtures.passphrase)
        #expect(text.contains("damaged"), "\(text)")
        #expect(!text.contains("passphrase"), "\(text)")
    }

    @Test func unsupportedCipherNamesItAndHowToConvert() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.cipher = "blowfish-cbc"
        let text = await failure(contents: parts.armored(), passphrase: Fixtures.passphrase)
        #expect(text.contains("blowfish-cbc"), "\(text)")
        #expect(text.contains("ssh-keygen -p -f"), "\(text)")
    }

    @Test func roundsAboveTheLimitAreExplained() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = 2_000_000
        let text = await failure(contents: parts.armored(), passphrase: Fixtures.passphrase)
        #expect(text.contains("2000000") && text.contains("1048576"), "\(text)")
    }

    @Test func securityKeysAreNamedAsUnsupported() async throws {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.unencrypted("ed25519"))
        parts.publicKey = OpenSSHKeyFileParts.string(Array("sk-ssh-ed25519@openssh.com".utf8))
        let text = await failure(contents: parts.armored())
        #expect(text.contains("security key"), "\(text)")
    }

    @Test func unreadableFileIsReported() async {
        let text = await failure("/nonexistent/berrydb-test-key")
        #expect(text.contains("cannot read private key"), "\(text)")
    }

    @Test func emptyFileIsReportedAsDamaged() async {
        let text = await failure(contents: Data())
        #expect(text.contains("damaged or is not a private key"), "\(text)")
    }

    /// Some editors start a UTF-8 file with a byte order mark.
    @Test func keysSavedWithAByteOrderMarkLoad() async throws {
        let byteOrderMark = Data([0xEF, 0xBB, 0xBF])
        try await loadKey(byteOrderMark + Fixtures.unencrypted("ed25519"))
        try await loadKey(byteOrderMark + Fixtures.file("rsa", "aes256-ctr-a16"), passphrase: Fixtures.passphrase)
        try await loadKey(byteOrderMark + Data(contentsOf: URL(fileURLWithPath: try path("pem", "rsa-pkcs1"))))
    }

    /// A sparse file of 4 GiB, which takes no disk space.
    private func makeSparseFile(at path: String) throws {
        try #require(FileManager.default.createFile(atPath: path, contents: nil))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 4 << 30)
        try handle.close()
    }

    @Test func oversizedFileIsRefused() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keyPath = directory.path("key")
        try Data(count: SSHPrivateKey.maximumFileSize + 1).write(to: URL(fileURLWithPath: keyPath))
        let text = await failure(keyPath)
        #expect(text.contains("damaged or is not a private key"), "\(text)")
        try makeSparseFile(at: keyPath)
        try expectRefusedUnread(keyPath)
    }

    /// Dotfile managers often install keys as symbolic links; the size
    /// limit applies to the file the link points to, which a check of the
    /// link itself would let through to be read whole.
    @Test func oversizedFileBehindASymbolicLinkIsRefused() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let target = directory.path("target")
        try makeSparseFile(at: target)
        try FileManager.default.createSymbolicLink(atPath: directory.path("key"), withDestinationPath: target)
        let text = await failure(directory.path("key"))
        #expect(text.contains("damaged or is not a private key"), "\(text)")
        try expectRefusedUnread(directory.path("key"))
    }

    /// The file is refused before it reaches the decoder, whose own size
    /// check would reject it too, but only after it was read whole. Reading
    /// a 4 GiB sparse file whole took 0.85 s on an Apple M1 Pro;
    /// refusing it takes microseconds.
    private func expectRefusedUnread(_ keyPath: String) throws {
        var bodyRan = false
        let clock = ContinuousClock()
        let started = clock.now
        #expect(throws: SSHKeyError.malformed) {
            try SSHTunnel.withKeyFile(atPath: keyPath, displayPath: keyPath) { _ in bodyRan = true }
        }
        #expect(clock.now - started < .milliseconds(250))
        #expect(!bodyRan)
    }

    @Test func keyBehindASymbolicLinkLoads() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        try FileManager.default.createSymbolicLink(
            atPath: directory.path("key"), withDestinationPath: try path("ed25519", "unencrypted"))
        _ = try await authMethod(for: config(keyPath: directory.path("key")))
    }

    /// A device or a named pipe has no size to check and may never end; a
    /// pipe with no writer would block the read for good.
    @Test func nonRegularFilesAreRefused() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let pipe = directory.path("pipe")
        try #require(mkfifo(pipe, 0o600) == 0)
        try FileManager.default.createSymbolicLink(atPath: directory.path("zero"), withDestinationPath: "/dev/zero")
        for keyPath in ["/dev/zero", directory.path("zero"), pipe, directory.path("")] {
            let text = await failure(keyPath)
            #expect(text.contains("is not a regular file"), "\(keyPath): \(text)")
        }
    }

    // MARK: Threads and progress

    /// An Ed25519 key encrypted with aes256-ctr (two 32-byte KDF output
    /// blocks) and `rounds` bcrypt rounds. Rewriting the rounds leaves the
    /// ciphertext as it was, so the derived key no longer opens it: the load
    /// ends with a wrong passphrase once the KDF has run in full.
    private func keyFile(rounds: UInt32, in directory: TemporaryDirectory) throws -> String {
        var parts = try OpenSSHKeyFileParts(armored: try Fixtures.encrypted(.init(type: "ed25519", cipher: "aes256-ctr", rounds: 16)))
        parts.bcryptRounds = rounds
        let keyPath = directory.path("key-\(rounds)")
        try parts.armored().write(to: URL(fileURLWithPath: keyPath))
        return keyPath
    }

    @Test func keyDerivationWorkCountsEveryOutputBlock() throws {
        func work(_ cipher: String, rounds: Int) throws -> Int {
            let file = try Fixtures.encrypted(.init(type: "ed25519", cipher: cipher, rounds: rounds))
            return try OpenSSHPrivateKeyFile.parseEnvelope(file).keyDerivationBlockRounds
        }
        #expect(try work("aes128-ctr", rounds: 16) == 16)
        #expect(try work("aes256-ctr", rounds: 32) == 64)
        #expect(try work("chacha20-poly1305@openssh.com", rounds: 24) == 48)
        #expect(try OpenSSHPrivateKeyFile.parseEnvelope(try Fixtures.unencrypted("ed25519")).keyDerivationBlockRounds == 0)
    }

    @Test func unlockingASlowKeyIsReportedBeforeTheKeyDerivation() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let events = EventLog()
        let slowRounds = UInt32(SSHTunnel.slowKeyDerivationBlockRounds / 2)
        do {
            _ = try await SSHTunnel.loadPrivateKey(
                atPath: try keyFile(rounds: slowRounds, in: directory), passphrase: Fixtures.passphrase,
                pool: KeyDecodingPool(maximumAbandoned: 1), progress: { events.append($0) })
            Issue.record("expected a wrong passphrase")
        } catch {
            #expect(message(of: error).contains("passphrase is wrong"), "\(error)")
        }
        #expect(events.all == [.unlockingKey, .unlockingKeyEnded])

        events.removeAll()
        _ = try await SSHTunnel.loadPrivateKey(
            atPath: try path("ed25519", "aes256-ctr-a32"), passphrase: Fixtures.passphrase,
            pool: KeyDecodingPool(maximumAbandoned: 1), progress: { events.append($0) })
        _ = try await SSHTunnel.loadPrivateKey(
            atPath: try path("ed25519", "unencrypted"), passphrase: nil,
            pool: KeyDecodingPool(maximumAbandoned: 1), progress: { events.append($0) })
        #expect(events.all.isEmpty)
    }

    /// A connection attempt cancelled during a long key derivation returns
    /// at once; the derivation finishes on its own thread.
    ///
    /// The derivation's thread is held before the KDF until the caller has
    /// returned. A real KDF of about a second ended before the cancel in a
    /// full test run on a 3-core runner, where the test waited longer than
    /// that for a cooperative thread.
    @Test func cancellingDuringASlowKeyDerivationReturnsPromptly() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let keyPath = try keyFile(rounds: UInt32(SSHTunnel.slowKeyDerivationBlockRounds / 2), in: directory)
        let held = BlockedJob()
        let pool = KeyDecodingPool(maximumAbandoned: 1, beforeKeyDerivation: { held.run(returning: ()) })
        let unlocking = Counter()
        let task = Task {
            try await SSHTunnel.loadPrivateKey(
                atPath: keyPath, passphrase: Fixtures.passphrase, pool: pool,
                progress: { if $0 == .unlockingKey { unlocking.enter() } })
        }
        await held.waitUntilStarted()
        #expect(unlocking.total == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!held.hasReturned)
        #expect(pool.abandonedKeyDerivations == 1)

        held.release()
        let deadline = ContinuousClock.now + .seconds(loadAllowance)
        while pool.abandonedKeyDerivations != 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(pool.abandonedKeyDerivations == 0)
    }

    /// Neither a key derivation in progress nor a pool that refuses new
    /// ones delays a key that needs none.
    @Test func keysWithoutAKeyDerivationLoadWhileOthersRun() async throws {
        let pool = KeyDecodingPool(maximumAbandoned: 1)
        let running = BlockedJob()
        let runningTask = Task { try await pool.runKeyDerivation { running.run(returning: 1) } }
        await running.waitUntilStarted()
        let abandoned = BlockedJob()
        let abandonedTask = Task { try await pool.runKeyDerivation { abandoned.run(returning: 2) } }
        await abandoned.waitUntilStarted()
        abandonedTask.cancel()
        _ = try? await abandonedTask.value

        for (type, name) in [("ed25519", "unencrypted"), ("pem", "rsa-pkcs1"), ("pem", "rsa-pkcs1-encrypted")] {
            _ = try await SSHTunnel.loadPrivateKey(atPath: try path(type, name), passphrase: Fixtures.passphrase, pool: pool)
        }
        // Both derivations stay blocked until released below, so keys that
        // loaded before then did not wait for either.
        #expect(!running.hasReturned && !abandoned.hasReturned)

        do {
            _ = try await SSHTunnel.loadPrivateKey(
                atPath: try path("ed25519", "aes256-ctr-a16"), passphrase: Fixtures.passphrase, pool: pool)
            Issue.record("expected the key derivation to be refused")
        } catch {
            #expect(message(of: error).contains("still unlocking"), "\(error)")
        }

        running.release()
        abandoned.release()
        #expect(try await runningTask.value == 1)
    }

    // MARK: Password auth

    @Test func passwordIsUsedWhenNoKeyIsConfigured() async throws {
        for keyPath in [nil, ""] as [String?] {
            let ssh = SSHConfig(host: "bastion.example", port: 22, username: "deploy",
                                password: "test-only-password", privateKeyPath: keyPath)
            _ = try await authMethod(for: ssh)
        }
    }

    @Test func neitherPasswordNorKeyIsReported() async {
        do {
            _ = try await authMethod(for: SSHConfig(host: "bastion.example", port: 22, username: "deploy"))
            Issue.record("expected an error")
        } catch {
            #expect(message(of: error).contains("missing password or private key"))
        }
    }
}

/// Progress events, in the order they arrived.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SSHTunnelProgress] = []

    var all: [SSHTunnelProgress] { lock.withLock { events } }

    func append(_ event: SSHTunnelProgress) {
        lock.withLock { events.append(event) }
    }

    func removeAll() {
        lock.withLock { events.removeAll() }
    }
}

/// A new empty directory for one test's files. Removed explicitly, in a
/// `defer`, because ARC may release an object before the end of its scope.
struct TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-key-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    func path(_ name: String) -> String {
        url.appendingPathComponent(name).path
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
