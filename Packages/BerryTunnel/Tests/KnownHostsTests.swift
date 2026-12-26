import BerryDriverKit
import Foundation
import Testing

@testable import BerryTunnel

/// A fresh, isolated known-hosts store — used by the conformance tests too so a
/// container regenerating its host key between runs never trips the pin.
func makeIsolatedKnownHosts() -> KnownHostsStore {
    KnownHostsStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory() + "berry-kh-\(UUID().uuidString)"))
}

extension KnownHostsStore {
    /// Pins `key` in full, as agreeing to it and connecting does.
    func record(host: String, port: Int, key: SSHHostPublicKey) {
        trust(host: host, port: port, fingerprint: key.fingerprint)
        _ = evaluate(host: host, port: port, key: key)
    }

    /// Pins `fingerprint` in place of whatever is pinned, as agreeing to a
    /// changed key does.
    func repin(host: String, port: Int, fingerprint: String) {
        trust(host: host, port: port, fingerprint: fingerprint, replacing: storedFingerprint(host: host, port: port))
    }

    /// Pins by fingerprint alone, as agreeing to a key does before the
    /// connection that shows it in full.
    func record(host: String, port: Int, fingerprint: String) {
        trust(host: host, port: port, fingerprint: fingerprint)
    }
}

/// An engine used by a person who agrees to the key of every new server, one
/// after the other, and to no changed key.
struct AgreeingEngine: SSHTransportEngine {
    var base: any SSHTransportEngine

    init(_ base: any SSHTransportEngine) { self.base = base }

    func connect(
        through jumps: [SSHHop], to hop: SSHHop, forwardingTo target: SSHForwardTarget
    ) async throws -> any SSHTransport {
        for _ in 0...jumps.count {
            do {
                return try await base.connect(through: jumps, to: hop, forwardingTo: target)
            } catch let DriverError.sshHostKeyUnknown(host, port, _, fingerprint, _) {
                let server = try #require((jumps + [hop]).first { $0.host == host && $0.port == port })
                server.knownHosts.trust(host: host, port: port, fingerprint: fingerprint)
            }
        }
        return try await base.connect(through: jumps, to: hop, forwardingTo: target)
    }
}

@Suite("KnownHostsStore")
struct KnownHostsTests {
    private let key = TestHostKeys.ed25519Key, other = TestHostKeys.ecdsaKey

    @Test func anUnknownKeyIsRefusedAndNothingIsStored() {
        let store = makeIsolatedKnownHosts()
        #expect(store.evaluate(host: "bastion", port: 22, key: key) == .unknown)
        #expect(store.storedFingerprint(host: "bastion", port: 22) == nil)
        #expect(!FileManager.default.fileExists(atPath: store.path))
    }

    @Test func theKeyAgreedToIsTrusted() {
        let store = makeIsolatedKnownHosts()
        store.trust(host: "h", port: 22, fingerprint: key.fingerprint)
        #expect(store.evaluate(host: "h", port: 22, key: key) == .trusted)
    }

    @Test func changedKeyIsRejectedAndNotOverwritten() {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(store.evaluate(host: "h", port: 22, key: other) == .mismatch(stored: key.fingerprint))
        // The trusted key must NOT be replaced by the rejected one.
        #expect(store.storedFingerprint(host: "h", port: 22) == key.fingerprint)
    }

    @Test func trustOverwritesChangedKey() {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(store.trust(host: "h", port: 22, fingerprint: other.fingerprint, replacing: key.fingerprint))
        #expect(store.evaluate(host: "h", port: 22, key: other) == .trusted)
    }

    /// The person agreed to a new server, or to a change from another key
    /// than the one that is pinned by now.
    @Test(arguments: [nil, "SHA256:older"])
    func aKeyPinnedAfterTheQuestionStays(replaced: String?) {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(!store.trust(host: "h", port: 22, fingerprint: other.fingerprint, replacing: replaced))
        #expect(store.storedFingerprint(host: "h", port: 22) == key.fingerprint)
    }

    @Test func persistsAcrossInstances() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory() + "berry-kh-\(UUID().uuidString)")
        KnownHostsStore(fileURL: url).record(host: "h", port: 2222, key: key)
        // A fresh store over the same file sees the recorded key.
        #expect(KnownHostsStore(fileURL: url).evaluate(host: "h", port: 2222, key: key) == .trusted)
    }

    @Test func differentPortsAreIndependent() {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(store.evaluate(host: "h", port: 2222, key: other) == .unknown)
    }

    @Test func theListNamesTheTypeAndTheDateAndSurvivesTheFirstConnection() throws {
        let store = makeIsolatedKnownHosts()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        store.trust(host: "b", port: 2222, fingerprint: key.fingerprint, on: date)
        #expect(store.trustedServers() == [
            .init(host: "b", port: 2222, keyType: nil, fingerprint: key.fingerprint, added: date),
        ])
        #expect(store.evaluate(host: "b", port: 2222, key: key) == .trusted)
        #expect(store.trustedServers() == [
            .init(host: "b", port: 2222, keyType: "ED25519", fingerprint: key.fingerprint, added: date),
        ])
        #expect(try #require(store.trustedServers().first).id == "b:2222")
    }

    /// The line of a server trusted before dates were kept.
    @Test func anEarlierPinIsListedWithoutADateAndRaisesNoQuestion() throws {
        let store = makeIsolatedKnownHosts()
        try "old\t22\t\(key.fingerprint)\n".write(toFile: store.path, atomically: true, encoding: .utf8)
        #expect(store.trustedServers() == [
            .init(host: "old", port: 22, keyType: nil, fingerprint: key.fingerprint, added: nil),
        ])
        #expect(store.evaluate(host: "old", port: 22, key: key) == .trusted)
    }

    @Test func aRemovedServerIsUnknownAgainAndLosesItsOutdatedAlgorithms() {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        store.record(host: "h", port: 2222, key: other)
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 22)
        store.remove(host: "h", port: 22)
        #expect(store.evaluate(host: "h", port: 22, key: key) == .unknown)
        #expect(store.legacyAlgorithms(host: "h", port: 22).isEmpty)
        #expect(store.evaluate(host: "h", port: 2222, key: other) == .trusted)
    }

    @Test func aRemovalIsKeptUntilTheServerIsTrustedAgain() throws {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(!store.wasRemoved(host: "h", port: 22))
        store.remove(host: "h", port: 22)
        // Whatever else is written to the file.
        store.trust(host: "h", port: 2222, fingerprint: other.fingerprint)
        #expect(store.evaluate(host: "h", port: 2222, key: other) == .trusted)
        store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 2222)
        store.revokeLegacyAlgorithms(host: "h", port: 2222)
        let later = KnownHostsStore(fileURL: URL(fileURLWithPath: store.path))
        #expect(later.wasRemoved(host: "h", port: 22))
        #expect(!later.wasRemoved(host: "h", port: 2222))
        #expect(later.trustedServers().map(\.id) == ["h:2222"])

        later.trust(host: "h", port: 22, fingerprint: key.fingerprint)
        #expect(!store.wasRemoved(host: "h", port: 22))
        #expect(store.evaluate(host: "h", port: 22, key: key) == .trusted)
    }
}
