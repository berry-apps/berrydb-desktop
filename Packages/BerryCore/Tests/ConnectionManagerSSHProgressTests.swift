import BerryDriverKit
import BerryDriverPostgres
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

/// Opening a session through an SSH tunnel reports a slow key unlock to
/// the caller, which shows it as the connection's status.
@Suite("ConnectionManager SSH progress")
struct ConnectionManagerSSHProgressTests {
    /// The passphrase-protected Ed25519 test key of BerryTunnel's fixtures
    /// (aes256-ctr, 16 bcrypt rounds), rewritten to 128 rounds: two 32-byte
    /// output blocks at 128 rounds take about a second. The ciphertext is
    /// unchanged, so once the derivation has run the passphrase is reported
    /// as wrong, before any network connection is made.
    private func slowKeyFile(in directory: URL) throws -> String {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("BerryTunnel/Tests/Fixtures/OpenSSHKeys/ed25519/aes256-ctr-a16")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        let lines = text.split(separator: "\n").map(String.init)
        var binary = [UInt8](try #require(Data(base64Encoded: lines.dropFirst().dropLast().joined())))
        // openssh-key-v1\0, then the cipher and KDF names and the KDF
        // options (a 16-byte salt, then the round count), each a uint32
        // length and its bytes (PROTOCOL.key in OpenSSH).
        var offset = 15
        for _ in 0..<2 { offset += 4 + Int(readUInt32(binary, at: offset)) }
        let roundsOffset = offset + 4 + 4 + 16
        try #require(readUInt32(binary, at: roundsOffset) == 16)
        binary.replaceSubrange(roundsOffset..<roundsOffset + 4, with: [0, 0, 0, 128])
        let armored = [lines.first!] + Data(binary).base64EncodedString(options: .lineLength64Characters)
            .components(separatedBy: "\r\n") + [lines.last!]
        let keyPath = directory.appendingPathComponent("key").path
        try (armored.joined(separator: "\n") + "\n").write(toFile: keyPath, atomically: true, encoding: .utf8)
        return keyPath
    }

    private func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    @Test func unlockingASlowKeyIsReportedWhileOpening() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("berry-progress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ssh = SSHConfig(
            host: "127.0.0.1", port: 1, username: "deploy",
            privateKeyPath: try slowKeyFile(in: directory), keyPassphrase: "not-the-passphrase")
        let config = ConnectionConfig(driver: .postgres, name: "x", host: "db.internal", port: 5432, ssh: ssh)

        let events = ProgressEvents()
        do {
            _ = try await ConnectionManager().open(config, progress: { events.append($0) })
            Issue.record("expected a wrong passphrase")
        } catch {
            #expect(error.localizedDescription.contains("passphrase is wrong"), "\(error)")
        }
        #expect(events.all == [.unlockingKey, .unlockingKeyEnded])
    }
}

private final class ProgressEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SSHTunnelProgress] = []

    var all: [SSHTunnelProgress] { lock.withLock { events } }

    func append(_ event: SSHTunnelProgress) {
        lock.withLock { events.append(event) }
    }
}
