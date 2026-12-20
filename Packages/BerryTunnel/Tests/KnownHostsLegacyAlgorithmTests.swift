import Foundation
import Testing

@testable import BerryTunnel

/// The outdated algorithms allowed for a server, kept in the known-hosts
/// store beside its host key pin.
@Suite("KnownHostsStore outdated algorithms")
struct KnownHostsLegacyAlgorithmTests {
    private func storeURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "berry-kh-\(UUID().uuidString)")
    }

    @Test func nothingIsAllowedUntilAllowed() {
        let store = KnownHostsStore(fileURL: storeURL())
        #expect(store.legacyAlgorithms(host: "old.example", port: 22).isEmpty)
    }

    /// Negotiation fails before any host key is seen, so the record stands
    /// without a pin, and pins nothing by itself.
    @Test func anAllowedAlgorithmIsKeptWithoutAPinAndAcrossInstances() {
        let url = storeURL()
        KnownHostsStore(fileURL: url).allowLegacyAlgorithms(["ssh-rsa"], host: "old.example", port: 2222)
        let store = KnownHostsStore(fileURL: url)
        #expect(store.legacyAlgorithms(host: "old.example", port: 2222) == ["ssh-rsa"])
        #expect(store.legacyAlgorithms(host: "old.example", port: 22).isEmpty)
        #expect(store.storedFingerprint(host: "old.example", port: 2222) == nil)
    }

    /// A further family is added under the same record; a family keeps one
    /// algorithm, the last allowed.
    @Test func eachFamilyKeepsOneAlgorithm() {
        let store = KnownHostsStore(fileURL: storeURL())
        store.allowLegacyAlgorithms(["diffie-hellman-group1-sha1"], host: "h", port: 22)
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 22)
        store.allowLegacyAlgorithms(["diffie-hellman-group14-sha1", "aes128-cbc"], host: "h", port: 22)
        #expect(store.legacyAlgorithms(host: "h", port: 22)
            == ["diffie-hellman-group14-sha1", "ssh-rsa", "aes128-cbc"])
    }

    /// Only names of the fixed list are stored or read back, so neither a
    /// caller nor an edited file can put anything else into the ssh
    /// configuration.
    @Test func onlyKnownOutdatedAlgorithmsAreKept() throws {
        let url = storeURL()
        let store = KnownHostsStore(fileURL: url)
        store.allowLegacyAlgorithms(["ssh-dss", "curve25519-sha256", "aes128-cbc\nHost *"], host: "h", port: 22)
        #expect(store.legacyAlgorithms(host: "h", port: 22).isEmpty)

        try "h\tlegacy\t22\tssh-dss,3des-cbc,ProxyCommand=x\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(store.legacyAlgorithms(host: "h", port: 22) == ["3des-cbc"])
    }

    @Test func revokingForgetsOnlyThatServer() {
        let store = KnownHostsStore(fileURL: storeURL())
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 22)
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 2222)
        store.revokeLegacyAlgorithms(host: "h", port: 22)
        #expect(store.legacyAlgorithms(host: "h", port: 22).isEmpty)
        #expect(store.legacyAlgorithms(host: "h", port: 2222) == ["ssh-rsa"])
    }

    /// Pinning a host and trusting a changed key rewrite the file; the
    /// record survives both, and the pins read as before.
    @Test func pinsAndTheRecordLiveSideBySide() {
        let store = KnownHostsStore(fileURL: storeURL())
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 22)
        #expect(store.evaluate(host: "h", port: 22, key: TestHostKeys.ed25519Key) == .recordedFirstUse)
        #expect(store.legacyAlgorithms(host: "h", port: 22) == ["ssh-rsa"])
        store.trust(host: "h", port: 22, fingerprint: TestHostKeys.ecdsaP256Fingerprint)
        #expect(store.legacyAlgorithms(host: "h", port: 22) == ["ssh-rsa"])
        #expect(store.storedFingerprint(host: "h", port: 22) == TestHostKeys.ecdsaP256Fingerprint)
        store.revokeLegacyAlgorithms(host: "h", port: 22)
        #expect(store.storedFingerprint(host: "h", port: 22) == TestHostKeys.ecdsaP256Fingerprint)
    }

    /// Earlier builds read a pin as "host\tport\tfingerprint" and skip a
    /// line whose second field is not a number, so the record never reads
    /// to them as a pin.
    @Test func earlierBuildsSkipTheRecord() throws {
        let url = storeURL()
        let store = KnownHostsStore(fileURL: url)
        _ = store.evaluate(host: "h", port: 22, fingerprint: "SHA256:pinned")
        store.allowLegacyAlgorithms(["ssh-rsa", "aes128-cbc"], host: "22", port: 22)
        var pins: [String: String] = [:]
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let port = Int(parts[1]) else { continue }
            pins["\(parts[0]):\(port)"] = String(parts[2])
        }
        #expect(pins == ["h:22": "SHA256:pinned"])
    }
}
