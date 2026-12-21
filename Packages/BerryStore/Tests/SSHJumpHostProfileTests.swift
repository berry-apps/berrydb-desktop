import BerryDriverKit
import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("SSH jump hosts in profiles")
struct SSHJumpHostProfileTests {
    private static let first = SSHJumpHostProfile(
        id: UUID(uuidString: "aaaaaaaa-0000-0000-0000-000000000001")!,
        host: "edge.example", port: 2222, username: "ops", keyPath: "/keys/edge", keyBookmark: Data([1, 2]))
    private static let second = SSHJumpHostProfile(
        id: UUID(uuidString: "aaaaaaaa-0000-0000-0000-000000000002")!,
        host: "inner.internal", port: 22, username: "relay")

    private static func tunnelled(jumps: [SSHJumpHostProfile]) -> ConnectionProfile {
        ConnectionProfile(
            driverID: "postgres", name: "Behind two hops", host: "db.internal", port: 5432, username: "app",
            sshEnabled: true, sshHost: "bastion.internal", sshPort: 22, sshUsername: "tunnel",
            sshJumpHosts: jumps)
    }

    @Test func jumpHostsRoundTripInTheirOrder() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = Self.tunnelled(jumps: [Self.first, Self.second])
        try store.save(profile)

        let loaded = try #require(try store.allProfiles().first)
        #expect(loaded.sshJumpHosts == [Self.first, Self.second])
    }

    @Test func aReorderIsSaved() throws {
        let store = try BerryStore(path: ":memory:")
        var profile = Self.tunnelled(jumps: [Self.first, Self.second])
        try store.save(profile)
        profile.sshJumpHosts = [Self.second, Self.first]
        try store.save(profile)

        #expect(try store.allProfiles().first?.sshJumpHosts.map(\.host) == ["inner.internal", "edge.example"])
    }

    /// Each jump host gets the secrets stored under its own ID, so moving a
    /// host in the list never hands its password to another one.
    @Test func theConfigurationCarriesEachJumpHostWithItsOwnSecrets() throws {
        let profile = Self.tunnelled(jumps: [Self.second, Self.first])
        let config = profile.makeConfig(
            password: nil, sshPassword: "bastion-password",
            jumpHostSecrets: [
                Self.first.id: SSHJumpHostSecret(password: nil, keyPassphrase: "edge-passphrase"),
                Self.second.id: SSHJumpHostSecret(password: "inner-password", keyPassphrase: nil),
            ])
        let ssh = try #require(config.ssh)
        #expect(ssh.password == "bastion-password")
        #expect(ssh.jumpHosts.map(\.host) == ["inner.internal", "edge.example"])
        #expect(ssh.jumpHosts.map(\.port) == [22, 2222])
        #expect(ssh.jumpHosts.map(\.username) == ["relay", "ops"])
        #expect(ssh.jumpHosts.map(\.password) == ["inner-password", nil])
        #expect(ssh.jumpHosts.map(\.privateKeyPath) == [nil, "/keys/edge"])
        #expect(ssh.jumpHosts.map(\.keyPassphrase) == [nil, "edge-passphrase"])
    }

    @Test func aProfileWithoutTheTunnelEnabledHasNoJumpHosts() {
        var profile = Self.tunnelled(jumps: [Self.first])
        profile.sshEnabled = false
        #expect(profile.makeConfig(password: nil).ssh == nil)
    }

    @Test func theSecretsRoundTripThroughTheirKeychainText() throws {
        let secrets: [UUID: SSHJumpHostSecret] = [
            Self.first.id: SSHJumpHostSecret(password: "p\u{e9}ss \"quoted\"", keyPassphrase: nil),
            Self.second.id: SSHJumpHostSecret(password: nil, keyPassphrase: "phrase"),
        ]
        let text = try SSHJumpHostSecret.encode(secrets)
        #expect(SSHJumpHostSecret.decode(text) == secrets)
        #expect(SSHJumpHostSecret.decode(nil).isEmpty)
        #expect(SSHJumpHostSecret.decode("not json").isEmpty)
    }

    /// A secret typed in the connection sheet replaces only the field
    /// typed; a host no longer in the list loses its secrets.
    @Test func typedSecretsMergeIntoTheStoredOnesOfTheHostsKept() {
        let removed = UUID()
        let stored: [UUID: SSHJumpHostSecret] = [
            Self.first.id: SSHJumpHostSecret(password: "old", keyPassphrase: "phrase"),
            removed: SSHJumpHostSecret(password: "gone"),
        ]
        let typed: [UUID: SSHJumpHostSecret] = [
            Self.first.id: SSHJumpHostSecret(password: "new"),
            Self.second.id: SSHJumpHostSecret(keyPassphrase: "inner"),
        ]
        let merged = SSHJumpHostSecret.merged(stored: stored, typed: typed, keeping: [Self.first.id, Self.second.id])
        #expect(merged == [
            Self.first.id: SSHJumpHostSecret(password: "new", keyPassphrase: "phrase"),
            Self.second.id: SSHJumpHostSecret(keyPassphrase: "inner"),
        ])
        #expect(SSHJumpHostSecret.merged(stored: stored, typed: [:], keeping: []).isEmpty)
        let nothingTyped = SSHJumpHostSecret.merged(
            stored: [:], typed: [Self.first.id: SSHJumpHostSecret()], keeping: [Self.first.id])
        #expect(nothingTyped.isEmpty)
    }

    /// Rows written before the column existed read back with no jump hosts.
    @Test func aRowFromBeforeJumpHostsReadsBackWithNone() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        let profileID = UUID()
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO connection_profile (id, driverID, name, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled, sshHost, sshUsername) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                arguments: [profileID, "postgres", "Fixture", 0, Date(), "prefer", true, true, false, "bastion", "ops"]
            )
        }
        try BerryStore.migrator.migrate(queue)

        let loaded = try #require(try queue.read { try ConnectionProfile.fetchOne($0, key: profileID) })
        #expect(loaded.sshJumpHosts.isEmpty)
        #expect(loaded.makeConfig(password: nil).ssh?.jumpHosts.isEmpty == true)
    }
}
