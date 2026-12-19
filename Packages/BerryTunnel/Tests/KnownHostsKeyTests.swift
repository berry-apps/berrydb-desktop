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

    /// Any `[host]:port` line stops the fallback for that port, whatever its
    /// key type: OpenSSH 10.6 reports a changed key rather than checking the
    /// bare line (see `KnownHostsConnectionTests`).
    @Test func portTwentyTwoKeyIsKeptWhenAnotherPortExportsItsOwnKey() {
        let store = KnownHostsStore(fileURL: temporaryStoreURL())
        _ = store.evaluate(host: "bastion", port: 22, key: TestHostKeys.ed25519Key)
        _ = store.evaluate(host: "bastion", port: 2222, key: TestHostKeys.ecdsaKey)
        #expect(store.openSSHKnownHostsLines() == [
            "bastion \(TestHostKeys.ed25519)",
            "[bastion]:2222 \(TestHostKeys.ecdsaP256)",
        ])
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
