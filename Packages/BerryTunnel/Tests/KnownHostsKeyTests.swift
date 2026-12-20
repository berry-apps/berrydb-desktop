import Crypto
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Testing

@testable import BerryTunnel

/// Public halves of throwaway host keys made with `ssh-keygen` for these tests
/// only. The fingerprints are what `ssh-keygen -l` (OpenSSH 10) printed for
/// them, so a change to how the store computes fingerprints shows up here.
enum TestHostKeys {
    static let ed25519 =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMyECdt3nhrpr6uvTDDENi/GnGZK7JRuLiN2Vm3RvtSU"
    static let ed25519Fingerprint = "SHA256:uDIiRLa64enEz/q0id0fl0yGDKqQUF29T3PVg9b/5JU"

    static let ecdsaP256 =
        "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBNQUfEFNHyY9HEN3ndX9GZeIFWIMT5irYPcNvoMQuPtHsO3RDjUR1+fdAndFmmu/IwAPYVsobjggLR+3dX+ORYw="
    static let ecdsaP256Fingerprint = "SHA256:2i3mm2EFcn4Q6SIC1BaPsY5PGoZJy/QWswOzY+6S4fo"

    static func key(_ openSSH: String) -> SSHHostPublicKey {
        let fields = openSSH.split(separator: " ")
        return SSHHostPublicKey(wireBlob: Data(base64Encoded: String(fields[1]))!)!
    }

    static var ed25519Key: SSHHostPublicKey { key(ed25519) }
    static var ecdsaKey: SSHHostPublicKey { key(ecdsaP256) }
}

private func temporaryStoreURL() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory() + "berry-kh-\(UUID().uuidString)")
}

private func contents(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

/// The rule every earlier build reads the file with, kept verbatim so a file
/// written now is checked against what an older build on the same data
/// folder would trust.
private func legacyParse(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let port = Int(parts[1]) else { continue }
        out["\(parts[0]):\(port)"] = String(parts[2])
    }
    return out
}

@Suite("KnownHostsStore full host keys")
struct KnownHostsKeyTests {
    // MARK: Fingerprint and key value

    @Test func fingerprintsMatchOpenSSH() throws {
        let ed = try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ed25519)
        let ec = try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ecdsaP256)
        #expect(KnownHostsStore.fingerprint(of: ed) == TestHostKeys.ed25519Fingerprint)
        #expect(KnownHostsStore.fingerprint(of: ec) == TestHostKeys.ecdsaP256Fingerprint)
        #expect(TestHostKeys.ed25519Key.fingerprint == TestHostKeys.ed25519Fingerprint)
        #expect(TestHostKeys.ecdsaKey.fingerprint == TestHostKeys.ecdsaP256Fingerprint)
    }

    @Test func keyFromNIOSSHCarriesAlgorithmAndWireBlob() throws {
        let ed = try #require(SSHHostPublicKey(try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ed25519)))
        #expect(ed.algorithm == "ssh-ed25519")
        #expect(ed.openSSHString == TestHostKeys.ed25519)
        let ec = try #require(SSHHostPublicKey(try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ecdsaP256)))
        #expect(ec.algorithm == "ecdsa-sha2-nistp256")
        #expect(ec.openSSHString == TestHostKeys.ecdsaP256)
    }

    private static func bytes(_ parts: [UInt8]...) -> Data {
        Data(parts.joined())
    }

    static let malformedBlobs: [Data] = [
        Data(),
        bytes([0, 0, 0]),
        // Name length 11 with only 3 name bytes present.
        bytes([0, 0, 0, 11], Array("ssh".utf8)),
        // Zero-length name.
        bytes([0, 0, 0, 0, 1, 2, 3]),
        // Name with a space, then a name with a control character.
        bytes([0, 0, 0, 3], Array("a b".utf8), [1]),
        bytes([0, 0, 0, 3], [0x61, 0x0A, 0x62], [1]),
        // A name and nothing after it: no key material.
        bytes([0, 0, 0, 11], Array("ssh-ed25519".utf8)),
    ]

    @Test(arguments: malformedBlobs)
    func malformedWireBlobIsRejected(blob: Data) {
        #expect(SSHHostPublicKey(wireBlob: blob) == nil)
    }

    // MARK: Recording, upgrade and mismatch

    @Test func firstUseRecordsTheFullKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == TestHostKeys.ed25519Fingerprint)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)
    }

    @Test func legacyEntryIsUpgradedByAMatchingKey() throws {
        let url = temporaryStoreURL()
        let legacyLine = "bastion\t22\t\(TestHostKeys.ed25519Fingerprint)"
        try (legacyLine + "\n").write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)
        #expect(store.openSSHKnownHostsLines().isEmpty)

        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)

        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
        // The fingerprint line an older build reads is unchanged byte for byte.
        let lines = try contents(url).split(separator: "\n").map(String.init)
        #expect(lines.contains(legacyLine))
        #expect(KnownHostsStore(fileURL: url).openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    @Test func legacyEntryRejectsADifferentKeyWithoutWriting() throws {
        let url = temporaryStoreURL()
        let original = "bastion\t22\t\(TestHostKeys.ed25519Fingerprint)\n"
        try original.write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)

        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey)
            == .mismatch(stored: TestHostKeys.ed25519Fingerprint))
        #expect(try contents(url) == original)
    }

    @Test func upgradedEntryRejectsADifferentKeyAndKeepsTheStoredOne() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ed25519Key)

        #expect(store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ecdsaKey)
            == .mismatch(stored: TestHostKeys.ed25519Fingerprint))
        #expect(store.storedFingerprint(host: "bastion", port: 2222) == TestHostKeys.ed25519Fingerprint)
        #expect(store.openSSHKnownHostsLines() == ["[bastion]:2222 \(TestHostKeys.ed25519)"])
    }

    @Test func trustingANewFingerprintDropsTheOldKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)

        store.trust(host: "bastion", port: 22, fingerprint: TestHostKeys.ecdsaP256Fingerprint)

        #expect(store.storedFingerprint(host: "bastion", port: 22) == TestHostKeys.ecdsaP256Fingerprint)
        #expect(store.openSSHKnownHostsLines().isEmpty)
        // The reconnect after the user trusts the new key stores it in full.
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey) == .trusted)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ecdsaP256)"])
    }

    @Test func trustingTheStoredFingerprintKeepsTheKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        store.trust(host: "bastion", port: 22, fingerprint: TestHostKeys.ed25519Fingerprint)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    @Test func trustedConnectWithAStoredKeyDoesNotRewriteTheFile() throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        // A line the store does not write survives only if the file is left alone.
        let marked = try contents(url) + "unrelated line\n"
        try marked.write(to: url, atomically: true, encoding: .utf8)

        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)
        #expect(try contents(url) == marked)
    }

    // MARK: Compatibility with earlier builds

    @Test func earlierBuildsReadTheSameFingerprints() throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "::1", port: 2222, key: TestHostKeys.ecdsaKey)
        // Numeric host names are the case an older parser could mistake for a port.
        _ = store.evaluate(host: "2130706433", port: 22, key: TestHostKeys.ecdsaKey)
        _ = store.evaluate(host: "legacy", port: 22, fingerprint: "SHA256:fingerprint-only")

        #expect(legacyParse(try contents(url)) == [
            "bastion:22": TestHostKeys.ed25519Fingerprint,
            "::1:2222": TestHostKeys.ecdsaP256Fingerprint,
            "2130706433:22": TestHostKeys.ecdsaP256Fingerprint,
            "legacy:22": "SHA256:fingerprint-only",
        ])
    }

    @Test func fileRewrittenByAnEarlierBuildIsUpgradedAgain() throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        // An earlier build writes back only the lines it parsed.
        let rewritten = legacyParse(try contents(url))
            .map { key, fingerprint in
                let separator = key.lastIndex(of: ":")!
                return "\(key[..<separator])\t\(key[key.index(after: separator)...])\t\(fingerprint)"
            }
            .joined(separator: "\n") + "\n"
        try rewritten.write(to: url, atomically: true, encoding: .utf8)
        #expect(store.openSSHKnownHostsLines().isEmpty)

        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    // MARK: Damaged files

    @Test(arguments: [
        // Base64 that does not decode.
        "bastion\tkey\t22\tssh-ed25519\t!!!not-base64!!!",
        // Base64 cut short, as a partially written line would be.
        "bastion\tkey\t22\tssh-ed25519\t\(TestHostKeys.ed25519.split(separator: " ")[1].prefix(30))",
        // A valid key whose fingerprint is not the pinned one.
        "bastion\tkey\t22\tecdsa-sha2-nistp256\t\(TestHostKeys.ecdsaP256.split(separator: " ")[1])",
        // An algorithm name that disagrees with the one inside the key.
        "bastion\tkey\t22\tssh-rsa\t\(TestHostKeys.ed25519.split(separator: " ")[1])",
        // A port that is not a number.
        "bastion\tkey\tport\tssh-ed25519\t\(TestHostKeys.ed25519.split(separator: " ")[1])",
        // Missing the key field.
        "bastion\tkey\t22\tssh-ed25519",
    ])
    func damagedKeyLineFallsBackToTheFingerprint(keyLine: String) throws {
        let url = temporaryStoreURL()
        let text = "bastion\t22\t\(TestHostKeys.ed25519Fingerprint)\n\(keyLine)\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)

        #expect(store.openSSHKnownHostsLines().isEmpty)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == TestHostKeys.ed25519Fingerprint)
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey)
            == .mismatch(stored: TestHostKeys.ed25519Fingerprint))
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    @Test func keyLineWithoutAPinTrustsNothing() throws {
        let url = temporaryStoreURL()
        let keyLine = "bastion\tkey\t22\tssh-ed25519\t\(TestHostKeys.ed25519.split(separator: " ")[1])"
        try (keyLine + "\n").write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)

        #expect(store.storedFingerprint(host: "bastion", port: 22) == nil)
        #expect(store.openSSHKnownHostsLines().isEmpty)
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey) == .recordedFirstUse)
    }

    @Test func garbageLinesAreSkipped() throws {
        let url = temporaryStoreURL()
        let text = """
            not a record
            \t\t\t
            other\tnot-a-port\tSHA256:x
            bastion\t22\t\(TestHostKeys.ed25519Fingerprint)
            bastion\tkey
            """
        try text.write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .trusted)
        #expect(store.storedFingerprint(host: "other", port: 22) == nil)
    }

    @Test func truncatedFileKeepsEveryCompletePin() throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        _ = store.evaluate(host: "alpha", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "beta", port: 22, key: TestHostKeys.ecdsaKey)
        let full = try contents(url)
        // Cut inside the last line, the key line of "beta".
        try String(full.dropLast(20)).write(to: url, atomically: true, encoding: .utf8)

        let reread = KnownHostsStore(fileURL: url)
        #expect(reread.openSSHKnownHostsLines() == ["alpha \(TestHostKeys.ed25519)"])
        #expect(reread.evaluate(host: "beta", port: 22, key: TestHostKeys.ecdsaKey) == .trusted)
        #expect(reread.openSSHKnownHostsLines() == [
            "alpha \(TestHostKeys.ed25519)", "beta \(TestHostKeys.ecdsaP256)",
        ])
    }

    @Test func fileThatIsNotUTF8IsReadAsEmpty() throws {
        let url = temporaryStoreURL()
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: url)
        let store = KnownHostsStore(fileURL: url)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == nil)
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    @Test func hostThatCannotBeWrittenKeepsOnlyItsFingerprint() throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        #expect(store.evaluate(host: "tab\there", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        #expect(!(try contents(url)).contains("\tkey\t"))
    }

    // MARK: Validator

    @Test func validatorUpgradesALegacyEntryAndReportsAMismatch() async throws {
        let url = temporaryStoreURL()
        try "bastion\t22\t\(TestHostKeys.ed25519Fingerprint)\n".write(to: url, atomically: true, encoding: .utf8)
        let store = KnownHostsStore(fileURL: url)
        let loop = MultiThreadedEventLoopGroup.singleton.next()

        let accepting = TOFUHostKeyValidator(store: store, host: "bastion", port: 22)
        let accepted = loop.makePromise(of: Void.self)
        accepting.validateHostKey(
            hostKey: try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ed25519), validationCompletePromise: accepted
        )
        try await accepted.futureResult.get()
        #expect(accepting.mismatch == nil)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])

        let rejecting = TOFUHostKeyValidator(store: store, host: "bastion", port: 22)
        let rejected = loop.makePromise(of: Void.self)
        rejecting.validateHostKey(
            hostKey: try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ecdsaP256), validationCompletePromise: rejected
        )
        await #expect(throws: (any Error).self) { try await rejected.futureResult.get() }
        #expect(rejecting.mismatch?.stored == TestHostKeys.ed25519Fingerprint)
        #expect(rejecting.mismatch?.presented == TestHostKeys.ecdsaP256Fingerprint)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    /// The key exchange of the sign-in goes to the pin check; any later one
    /// is refused, even for the pinned key and with the store unchanged, so
    /// the connection ends before SwiftNIO SSH would send NEWKEYS, and the
    /// refusal is recorded as the reason the connection ends.
    @Test func aKeyExchangeAfterTheSignInIsRefusedWithoutAPinCheck() async throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let key = try NIOSSHPublicKey(openSSHPublicKey: TestHostKeys.ed25519)
        let ends = SSHConnectionEndRecorder()
        let keyExchanges = InitialKeyExchangeOnly(
            TOFUHostKeyValidator(store: store, host: "bastion", port: 22), ends: ends)

        let first = loop.makePromise(of: Void.self)
        keyExchanges.validateHostKey(hostKey: key, validationCompletePromise: first)
        try await first.futureResult.get()
        #expect(store.storedFingerprint(host: "bastion", port: 22) == TestHostKeys.ed25519Fingerprint)

        // Before the sign-in completes, a key exchange is still checked.
        let beforeSignIn = loop.makePromise(of: Void.self)
        keyExchanges.validateHostKey(hostKey: key, validationCompletePromise: beforeSignIn)
        try await beforeSignIn.futureResult.get()
        #expect(ends.recorded == nil)

        keyExchanges.signedIn()
        let pinned = try contents(url)
        let afterSignIn = loop.makePromise(of: Void.self)
        keyExchanges.validateHostKey(hostKey: key, validationCompletePromise: afterSignIn)
        await #expect(throws: KeyExchangeAfterSignInRefused.self) { try await afterSignIn.futureResult.get() }
        #expect(try contents(url) == pinned)
        #expect(ends.recorded == .serverStartedKeyExchange)
    }

    /// A host key whose wire encoding cannot be read is refused, whether or
    /// not the host is pinned, and nothing is recorded for it: its
    /// fingerprint would be that of no key at all.
    @Test(arguments: [false, true])
    func validatorRefusesAHostKeyItCannotRead(pinned: Bool) async throws {
        let url = temporaryStoreURL()
        let store = KnownHostsStore(fileURL: url)
        if pinned {
            #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        }
        let before = (try? contents(url)) ?? ""
        let loop = MultiThreadedEventLoopGroup.singleton.next()

        let validator = TOFUHostKeyValidator(store: store, host: "bastion", port: 22)
        let result = loop.makePromise(of: Void.self)
        validator.validate(SSHHostPublicKey(wireBlob: Data()), promise: result)
        await #expect(throws: (any Error).self) { try await result.futureResult.get() }
        #expect(validator.mismatch == nil)
        #expect(validator.unreadableKey)
        #expect(((try? contents(url)) ?? "") == before)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == (pinned ? TestHostKeys.ed25519Fingerprint : nil))
    }

    /// The wire encoding is read back from the OpenSSH public key line
    /// SwiftNIO SSH writes; a line without a readable, non-empty second
    /// field gives none.
    @Test(arguments: ["ssh-ed25519", "ssh-ed25519 ", "ssh-ed25519 !!!", "ssh-ed25519 ="])
    func noWireBlobFromAnUnreadableLine(line: String) {
        #expect(SSHHostPublicKey.wireBlob(fromOpenSSHLine: line) == nil)
    }
}

@Suite("KnownHostsStore OpenSSH export")
struct KnownHostsExportTests {
    @Test func hostPatternFollowsOpenSSHPortRules() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion.example.test", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion.example.test", port: 2222, key: TestHostKeys.ecdsaKey)
        _ = store.evaluate(host: "::1", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "::1", port: 2222, key: TestHostKeys.ecdsaKey)
        _ = store.evaluate(host: "fe80::1%en0", port: 2200, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "192.0.2.10", port: 22, key: TestHostKeys.ecdsaKey)

        // Sorted by host, then port, so the same store always exports the same file.
        #expect(store.openSSHKnownHostsLines() == [
            "192.0.2.10 \(TestHostKeys.ecdsaP256)",
            "::1 \(TestHostKeys.ed25519)",
            "[::1]:2222 \(TestHostKeys.ecdsaP256)",
            "bastion.example.test \(TestHostKeys.ed25519)",
            "[bastion.example.test]:2222 \(TestHostKeys.ecdsaP256)",
            "[fe80::1%en0]:2200 \(TestHostKeys.ed25519)",
        ])
    }

    @Test func entriesWithoutAFullKeyAreLeftOut() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "legacy", port: 22, fingerprint: TestHostKeys.ed25519Fingerprint)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ecdsaP256)"])
    }

    @Test func namesThatDifferOnlyInCaseArePinnedToOneKeyOrLeftOut() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "Bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey)
        _ = store.evaluate(host: "Legacy", port: 22, fingerprint: TestHostKeys.ed25519Fingerprint)
        _ = store.evaluate(host: "legacy", port: 22, key: TestHostKeys.ecdsaKey)
        _ = store.evaluate(host: "Same", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "same", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "Other", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "other", port: 2222, key: TestHostKeys.ecdsaKey)

        #expect(store.openSSHKnownHostsLines() == [
            "Other \(TestHostKeys.ed25519)",
            "Same \(TestHostKeys.ed25519)",
            "[other]:2222 \(TestHostKeys.ecdsaP256)",
            "same \(TestHostKeys.ed25519)",
        ])
    }

    // MARK: Port-22 fallback
    //
    // `ssh` checks a port that has no `[host]:port` line against the bare
    // host line instead. These tests pin when the bare line has to be left
    // out so that `ssh` cannot accept the port-22 key on a port the store
    // pinned to another one.

    @Test func portTwentyTwoKeyIsLeftOutWhenAnotherPortHasOnlyADifferentFingerprint() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        #expect(store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        #expect(store.evaluate(host: "bastion", port: 2222, fingerprint: TestHostKeys.ecdsaP256Fingerprint)
            == .recordedFirstUse)
        _ = store.evaluate(host: "other", port: 22, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == ["other \(TestHostKeys.ecdsaP256)"])
    }

    @Test func portTwentyTwoKeyIsKeptWhenAnotherPortHasOnlyTheSameFingerprint() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, fingerprint: TestHostKeys.ed25519Fingerprint)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    /// Names are compared without regard to case, as `ssh` compares them.
    @Test func portTwentyTwoKeyIsLeftOutForAnyCaseOfTheName() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "BASTION", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "Bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, fingerprint: TestHostKeys.ecdsaP256Fingerprint)
        #expect(store.openSSHKnownHostsLines().isEmpty)
    }

    /// Two names on port 2222 that differ only in case and are pinned to
    /// different keys get no line, so `ssh` falls back for that port; at
    /// least one of the two pins always differs from the port-22 key.
    @Test func portTwentyTwoKeyIsLeftOutWhenAnotherPortHasCaseCollidingPins() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "Bastion", port: 2222, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines().isEmpty)
    }

    /// A fingerprint-only pin does not need the fallback when another case
    /// of the name on the same port exports the key it names: `ssh` finds
    /// that line and never reaches the bare host line.
    @Test func portTwentyTwoKeyIsKeptWhenTheOtherPortIsCoveredByAnotherCaseOfTheName() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "Bastion", port: 2222, fingerprint: TestHostKeys.ecdsaP256Fingerprint)
        _ = store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == [
            "bastion \(TestHostKeys.ed25519)",
            "[bastion]:2222 \(TestHostKeys.ecdsaP256)",
        ])
    }

    /// A `[host]:port` line that `ssh` can load stops the fallback for that
    /// port, whatever its key type: OpenSSH 10.6 reports a changed key rather
    /// than checking the bare line (see `KnownHostsConnectionTests`).
    @Test func portTwentyTwoKeyIsKeptWhenAnotherPortExportsItsOwnKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == [
            "bastion \(TestHostKeys.ed25519)",
            "[bastion]:2222 \(TestHostKeys.ecdsaP256)",
        ])
    }

    /// `ssh` skips a known_hosts line it cannot load ("parse error in
    /// hostkeys file") and then checks the port against the bare host line,
    /// so such a line must not count as covering its port.
    @Test(arguments: [OpenSSHKeyBlobs.unknownAlgorithm, OpenSSHKeyBlobs.rsa(bits: 768)])
    func portTwentyTwoKeyIsLeftOutWhenAnotherPortHoldsAKeySSHCannotLoad(blob: Data) throws {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        let unloadable = try #require(SSHHostPublicKey(wireBlob: blob))
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        #expect(store.evaluate(host: "bastion", port: 2222, key: unloadable) == .recordedFirstUse)
        _ = store.evaluate(host: "other", port: 22, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == ["other \(TestHostKeys.ecdsaP256)"])
    }

    @Test func portTwentyTwoKeyIsKeptWhenAnotherPortHoldsAnRSAKeySSHCanLoad() throws {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        let rsa = try #require(SSHHostPublicKey(wireBlob: OpenSSHKeyBlobs.rsa(bits: 2048)))
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, key: rsa)
        #expect(store.openSSHKnownHostsLines() == [
            "bastion \(TestHostKeys.ed25519)",
            "[bastion]:2222 \(rsa.openSSHString)",
        ])
    }

    /// The export decides which keys `ssh` can load without running it; the
    /// system `ssh-keygen -l` reads a known_hosts line with the same parser
    /// `ssh` uses, so each case is checked against it as well.
    @Test(arguments: OpenSSHKeyBlobs.cases)
    func loadableByOpenSSHAgreesWithSSHKeygen(name: String, blob: Data, loadable: Bool) throws {
        let key = try #require(SSHHostPublicKey(wireBlob: blob), "\(name)")
        #expect(key.isLoadableByOpenSSH == loadable, "\(name)")

        let file = temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try "[bastion]:2222 \(key.openSSHString)\n".write(to: file, atomically: true, encoding: .utf8)
        let listed = (try? sshKeygen(["-l", "-f", file.path])) != nil
        #expect(listed == loadable, "\(name)")
    }

    /// Neither engine can connect to a port outside 1...65535, so a pin
    /// there needs no fallback protection.
    @Test func pinOnAPortOutsideTheTCPRangeKeepsThePortTwentyTwoKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 0, fingerprint: TestHostKeys.ecdsaP256Fingerprint)
        _ = store.evaluate(host: "bastion", port: 65536, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ed25519)"])
    }

    @Test(arguments: [0, -1, 65536])
    func portOutsideTheTCPRangeIsLeftOut(port: Int) {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: port, key: TestHostKeys.ed25519Key)
        #expect(store.openSSHKnownHostsLines().isEmpty)
    }

    /// Each of these would be read by OpenSSH as a pattern, a marker, a
    /// second field or a second host rather than as this one host.
    @Test(arguments: [
        "two words", "a,b", "*.example.test", "host?", "!host", "@cert-authority", "|1|hashed", "#comment",
        "[bracketed]", "", "line\nbreak", "caf\u{E9}.example.test",
    ])
    func hostThatOpenSSHWouldReadDifferentlyIsLeftOut(host: String) {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: host, port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == ["bastion \(TestHostKeys.ecdsaP256)"])
    }

    /// The exported lines are checked with the system `ssh-keygen`, which
    /// matches a host pattern with the same code `ssh` uses for known_hosts.
    /// It does not repeat the lookup without the port that `ssh` makes for a
    /// port with no `[host]:port` line; `KnownHostsConnectionTests` covers
    /// that with `ssh` itself.
    @Test func sshKeygenFindsEveryExportedHostWithTheStoredFingerprint() throws {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        let hosts: [(host: String, port: Int, key: SSHHostPublicKey, pattern: String)] = [
            ("bastion.example.test", 22, TestHostKeys.ed25519Key, "bastion.example.test"),
            ("bastion.example.test", 2222, TestHostKeys.ecdsaKey, "[bastion.example.test]:2222"),
            ("::1", 22, TestHostKeys.ecdsaKey, "::1"),
            ("::1", 2222, TestHostKeys.ed25519Key, "[::1]:2222"),
            ("192.0.2.10", 2200, TestHostKeys.ed25519Key, "[192.0.2.10]:2200"),
        ]
        for entry in hosts {
            _ = store.evaluate(host: entry.host, port: entry.port, key: entry.key)
        }
        let file = temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: file) }
        try (store.openSSHKnownHostsLines().joined(separator: "\n") + "\n")
            .write(to: file, atomically: true, encoding: .utf8)

        for entry in hosts {
            let found = try sshKeygen(["-F", entry.pattern, "-f", file.path])
            #expect(found.contains("\(entry.pattern) \(entry.key.openSSHString)"), "\(entry.pattern)")
        }
        // "-l" prints "<bits> <fingerprint> <host pattern> (<type>)" per line.
        let listed = try sshKeygen(["-l", "-f", file.path])
            .split(separator: "\n")
            .map { $0.split(separator: " ").map(String.init) }
        #expect(listed.count == hosts.count)
        for entry in hosts {
            let line = listed.first { $0.count >= 3 && $0[2] == entry.pattern }
            #expect(line?[1] == store.storedFingerprint(host: entry.host, port: entry.port), "\(entry.pattern)")
        }
        // A port that was never stored is not matched by a neighbouring
        // `[host]:port` entry. (`ssh` would still check it against the bare
        // port-22 line.)
        #expect(throws: (any Error).self) { try sshKeygen(["-F", "[bastion.example.test]:2200", "-f", file.path]) }
    }

    private enum ToolFailure: Error { case exit(Int32) }

    private func sshKeygen(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ToolFailure.exit(process.terminationStatus) }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Host-key blobs built in the SSH wire encoding of RFC 4253 section 6.6 and
/// RFC 5656 section 3.1, for keys `ssh` can and cannot load.
enum OpenSSHKeyBlobs {
    static func string(_ bytes: [UInt8]) -> [UInt8] {
        let count = UInt32(bytes.count)
        return [UInt8(count >> 24), UInt8(count >> 16 & 0xFF), UInt8(count >> 8 & 0xFF), UInt8(count & 0xFF)] + bytes
    }

    static func string(_ text: String) -> [UInt8] { string(Array(text.utf8)) }

    /// An odd modulus with its top bit set, so it has exactly `bits` bits.
    /// OpenSSH checks only its size, not that it is a product of two primes.
    static func modulus(bits: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xA5, count: (bits + 7) / 8)
        let topBit = (bits - 1) % 8
        bytes[0] = UInt8(1 << topBit) | (0xA5 & UInt8((1 << topBit) - 1))
        bytes[bytes.count - 1] |= 1
        return bytes
    }

    /// An SSH mpint: a leading zero byte keeps a set top bit from reading
    /// as negative.
    static func mpint(_ magnitude: [UInt8]) -> [UInt8] {
        string(magnitude.first.map { $0 & 0x80 != 0 } == true ? [0] + magnitude : magnitude)
    }

    static func rsa(bits: Int, exponent: [UInt8] = [0x01, 0x00, 0x01]) -> Data {
        Data(string("ssh-rsa") + mpint(exponent) + mpint(modulus(bits: bits)))
    }

    static var unknownAlgorithm: Data {
        Data(string("x-unknown@example.com") + string([UInt8](repeating: 1, count: 32)))
    }

    static func ecdsa(curve: String, point: [UInt8]) -> Data {
        Data(string("ecdsa-sha2-\(curve)") + string(curve) + string(point))
    }

    static var cases: [(String, Data, Bool)] {
        let ed25519 = TestHostKeys.ed25519Key.wireBlob
        let p256 = [UInt8](P256.Signing.PrivateKey().publicKey.x963Representation)
        let p384 = [UInt8](P384.Signing.PrivateKey().publicKey.x963Representation)
        let p521 = [UInt8](P521.Signing.PrivateKey().publicKey.x963Representation)
        var offCurve = p256
        offCurve[offCurve.count - 1] ^= 1
        return [
            ("ed25519", ed25519, true),
            ("ed25519 with trailing data", ed25519 + [0], false),
            ("ed25519 with a short key", Data(string("ssh-ed25519") + string([UInt8](repeating: 1, count: 31))), false),
            ("ecdsa P-256", ecdsa(curve: "nistp256", point: p256), true),
            ("ecdsa P-384", ecdsa(curve: "nistp384", point: p384), true),
            ("ecdsa P-521", ecdsa(curve: "nistp521", point: p521), true),
            ("ecdsa P-256 with trailing data", ecdsa(curve: "nistp256", point: p256) + [0], false),
            ("ecdsa point off the curve", ecdsa(curve: "nistp256", point: offCurve), false),
            ("ecdsa P-384 point under the P-256 name",
             Data(string("ecdsa-sha2-nistp256") + string("nistp256") + string(p384)), false),
            ("ecdsa curve name that differs from the algorithm",
             Data(string("ecdsa-sha2-nistp384") + string("nistp256") + string(p256)), false),
            ("rsa 768 bits", rsa(bits: 768), false),
            ("rsa 1023 bits", rsa(bits: 1023), false),
            ("rsa 1024 bits", rsa(bits: 1024), true),
            ("rsa 2048 bits", rsa(bits: 2048), true),
            ("rsa 16384 bits", rsa(bits: 16384), true),
            ("rsa 16385 bits", rsa(bits: 16385), false),
            ("rsa with trailing data", rsa(bits: 2048) + [0], false),
            ("rsa with a negative modulus",
             Data(string("ssh-rsa") + mpint([1, 0, 1]) + string(modulus(bits: 2048))), false),
            ("rsa modulus with extra leading zeros",
             Data(string("ssh-rsa") + mpint([1, 0, 1]) + string([0, 0] + modulus(bits: 2048))), true),
            ("rsa modulus encoded in more than 2049 bytes",
             Data(string("ssh-rsa") + mpint([1, 0, 1]) + string([UInt8](repeating: 0, count: 1794) + modulus(bits: 2048))),
             false),
            ("rsa with an empty exponent", rsa(bits: 2048, exponent: []), true),
            ("unknown algorithm", unknownAlgorithm, false),
        ]
    }
}
