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
        #expect(store.trust(host: "h", port: 22, fingerprint: other.fingerprint, replacing: key.fingerprint) == nil)
        #expect(store.evaluate(host: "h", port: 22, key: other) == .trusted)
    }

    /// The person agreed to a new server, or to a change from another key
    /// than the one that is pinned by now.
    @Test(arguments: [nil, "SHA256:older"])
    func aKeyPinnedAfterTheQuestionStays(replaced: String?) {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        #expect(store.trust(host: "h", port: 22, fingerprint: other.fingerprint, replacing: replaced) == nil)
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

    /// Nothing is written over a file that cannot be read, whatever changes.
    @Test(arguments: [true, false])
    func aFileThatCannotBeReadIsLeftAsItIs(isText: Bool) throws {
        let store = makeIsolatedKnownHosts()
        let file = URL(fileURLWithPath: store.path)
        let bytes = isText ? Data("h\t22\t\(key.fingerprint)\n".utf8) : Data([0xFF, 0xFE, 0x00, 0x80])
        try bytes.write(to: file)
        if isText { try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: store.path) }
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(store.readProblem()?.localizedDescription.contains(store.path) == true)
        #expect(throws: DriverError.self) { try store.requireReadable(for: ["h"]) }
        let trusted = store.trust(host: "h", port: 22, fingerprint: other.fingerprint)
        #expect(trusted?.localizedDescription.contains(store.path) == true)
        #expect(store.remove(host: "h", port: 22) != nil)
        #expect(store.allowLegacyAlgorithms(["ssh-rsa"], host: "h", port: 22) != nil)
        #expect(store.revokeLegacyAlgorithms(host: "h", port: 22) != nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func aMissingFileIsAnEmptyList() throws {
        let store = makeIsolatedKnownHosts()
        #expect(store.readProblem() == nil)
        try store.requireReadable(for: ["h"])
        #expect(store.trustedServers().isEmpty)
    }

    @Test func aKeyThatCannotBeSavedIsReported() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = KnownHostsStore(fileURL: folder.appendingPathComponent("known_hosts"))
        let failure = store.trust(host: "h", port: 22, fingerprint: key.fingerprint)
        #expect(failure?.localizedDescription.contains(store.path) == true)
        #expect(store.storedFingerprint(host: "h", port: 22) == nil)
    }

    /// Each server is one line of the file.
    @Test(arguments: ["a\nh", "a\th", "a\r\nh", "a\u{0}", "", "ann@h"])
    func aHostThatIsNoNameIsNeverWritten(host: String) throws {
        let store = makeIsolatedKnownHosts()
        store.record(host: "h", port: 22, key: key)
        let before = try String(contentsOfFile: store.path, encoding: .utf8)
        #expect(store.trust(host: host, port: 22, fingerprint: other.fingerprint) != nil)
        #expect(throws: DriverError.self) { try store.requireReadable(for: ["h", host]) }
        #expect(try String(contentsOfFile: store.path, encoding: .utf8) == before)
        for good in ["h", "10.0.0.7", "::1", "fe80::1%en0"] { try store.requireReadable(for: [good]) }
    }
}
