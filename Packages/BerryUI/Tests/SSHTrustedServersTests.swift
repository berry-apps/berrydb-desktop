import BerryDriverKit
import BerryTunnel
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Trusted SSH servers")
struct SSHTrustedServersTests {
    private static let fingerprint = "SHA256:eJTrfMKc//TjlR8hbaINi0DIZpHdg9I7oLXuVltkUT0"
    private static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

    private let folder: URL
    private let defaults: UserDefaults

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-servers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: "berry-servers-\(UUID().uuidString)"))
    }

    private func store() -> KnownHostsStore {
        let store = KnownHostsStore(fileURL: folder.appendingPathComponent("store"))
        store.trust(host: "bastion.example.com", port: 22, fingerprint: Self.fingerprint)
        store.trust(host: "10.0.0.7", port: 2222, fingerprint: "SHA256:" + String(repeating: "A", count: 43))
        return store
    }

    @Test func theListIsSearchedByAddressTypeAndFingerprint() {
        let servers = [
            KnownHostsStore.TrustedServer(
                host: "bastion.example.com", port: 22, keyType: "ED25519", fingerprint: Self.fingerprint, added: nil),
            KnownHostsStore.TrustedServer(host: "10.0.0.7", port: 2222, keyType: "RSA", fingerprint: "SHA256:x", added: nil),
        ]
        func hosts(_ query: String) -> [String] { SSHServersSettingsView.matching(query, in: servers).map(\.host) }
        #expect(hosts(" ").count == 2)
        #expect(hosts("BASTION") == ["bastion.example.com"])
        #expect(hosts(":2222") == ["10.0.0.7"])
        #expect(hosts("rsa") == ["10.0.0.7"])
        #expect(hosts("ejtrf") == ["bastion.example.com"])
        #expect(hosts("nothing").isEmpty)
    }

    /// What the person reads names the file.
    @Test func aKeyThatCannotBeSavedIsReported() throws {
        let store = store()
        try Data([0xFF, 0xFE]).write(to: folder.appendingPathComponent("store"))
        let error = DriverError.sshHostKeyUnknown(
            host: "bastion.example.com", port: 22, keyType: "ED25519", fingerprint: Self.fingerprint, listed: nil)
        let question = try #require(SSHHostKeyQuestion(error: error))
        let failure = try #require(SSHTrust.trust(question, in: store))
        #expect(failure.localizedDescription.contains(folder.path))
        #expect(store.trustedServers().isEmpty)
    }

    /// The file is followed when `ssh-keygen` replaces it, and never written.
    @Test func thePersonsFileIsReadAsItIsNow() throws {
        let file = folder.appendingPathComponent("known_hosts")
        try "bastion \(Self.key)\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(SSHKnownHostsAccess.state(in: defaults) == .off)
        #expect(SSHKnownHostsAccess.read(defaults) == nil)

        try SSHKnownHostsAccess.use(file, in: defaults)
        #expect(SSHKnownHostsAccess.state(in: defaults) == .on(path: file.path, count: 1))
        let more = "bastion \(Self.key)\nother \(Self.key)\n"
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("known_hosts.old"))
        try more.write(to: file, atomically: true, encoding: .utf8)
        #expect(SSHKnownHostsAccess.read(defaults)?.count == 2)
        #expect(try String(contentsOf: file, encoding: .utf8) == more)

        SSHKnownHostsAccess.stop(in: defaults)
        #expect(SSHKnownHostsAccess.state(in: defaults) == .off)
    }

    @Test func aFileThatIsGoneIsSaidToBe() throws {
        let file = folder.appendingPathComponent("known_hosts")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        try SSHKnownHostsAccess.use(file, in: defaults)
        try FileManager.default.removeItem(at: file)
        #expect(SSHKnownHostsAccess.state(in: defaults) == .unreadable(path: file.path))
    }

    /// A revoked key is no question: it is refused.
    @Test func onlyANewAndAChangedKeyAreQuestions() {
        let new = SSHHostKeyQuestion(error: DriverError.sshHostKeyUnknown(
            host: "h", port: 22, keyType: "RSA", fingerprint: "SHA256:n", listed: "ED25519 SHA256:o"))
        #expect(new?.keyType == "RSA" && new?.trusted == nil && new?.fingerprint == "SHA256:n")
        #expect(new?.listed == "ED25519 SHA256:o")
        let changed = SSHHostKeyQuestion(error: DriverError.sshHostKeyChanged(
            host: "h", port: 22, stored: "SHA256:o", presented: "SHA256:n"))
        #expect(changed?.trusted == "SHA256:o" && changed?.fingerprint == "SHA256:n")
        #expect(SSHHostKeyQuestion(error: DriverError.sshHostKeyRevoked(host: "h", port: 22, fingerprint: "f")) == nil)
        #expect(SSHHostKeyQuestion(error: DriverError.notConnected) == nil)
    }

    private static let algorithms = [
        SSHServerAlgorithms(
            server: "edge.example.com:22", keyExchange: "mlkem768x25519-sha256", cipher: "chacha20-poly1305@openssh.com",
            hostKeyType: "ssh-ed25519"),
        SSHServerAlgorithms(
            server: "10.0.0.7:2222", keyExchange: "curve25519-sha256", cipher: "aes256-gcm@openssh.com",
            hostKeyType: "rsa-sha2-512"),
    ]

    @Test func theCopiedStatusNamesEveryAlgorithmOfEveryServer() {
        let text = SSHStatusDetail.text(Self.algorithms)
        for server in Self.algorithms {
            for value in [server.server, server.keyExchange, server.cipher, server.hostKeyType] {
                #expect(text.contains(value))
            }
        }
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let new = try #require(SSHHostKeyQuestion(error: DriverError.sshHostKeyUnknown(
            host: "bastion.example.com", port: 22, keyType: "ED25519", fingerprint: Self.fingerprint, listed: nil)))
        let listed = try #require(SSHHostKeyQuestion(error: DriverError.sshHostKeyUnknown(
            host: "bastion.example.com", port: 22, keyType: "ED25519", fingerprint: Self.fingerprint,
            listed: "RSA SHA256:" + String(repeating: "A", count: 43))))
        let changed = try #require(SSHHostKeyQuestion(error: DriverError.sshHostKeyChanged(
            host: "bastion.example.com", port: 22, stored: "SHA256:" + String(repeating: "A", count: 43),
            presented: Self.fingerprint)))
        try await ViewSnapshot.write(
            "host-key-new", size: CGSize(width: 500, height: 330), SSHHostKeySheet(question: new) {})
        try await ViewSnapshot.write(
            "host-key-listed", size: CGSize(width: 500, height: 420), SSHHostKeySheet(question: listed) {})
        try await ViewSnapshot.write(
            "host-key-changed", size: CGSize(width: 500, height: 340), SSHHostKeySheet(question: changed) {})
        try await ViewSnapshot.write(
            "ssh-servers", size: CGSize(width: 560, height: 560), SSHServersSettingsView(store: store(), defaults: defaults))
        let status = HStack(alignment: .top) {
            SSHStatusDetail(status: L("SSH: connected"), servers: Self.algorithms)
            SSHStatusDetail(status: L("SSH: reconnecting"), servers: [])
        }
        try await ViewSnapshot.write("ssh-status", size: CGSize(width: 720, height: 260), status)
    }
}
