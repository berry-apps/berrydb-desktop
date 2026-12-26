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

    @Test func certificatesAreSavedAndGoWithTheirServer() throws {
        let store = try BerryStore(path: ":memory:")
        var jump = Self.first
        jump.certificatePath = "/keys/edge-cert.pub"
        jump.certificateBookmark = Data([3])
        var profile = Self.tunnelled(jumps: [jump, Self.second])
        #expect(profile.makeConfig(password: nil).ssh?.certificatePaths == [])
        profile.sshKeyPath = "/keys/me"
        profile.sshCertificatePath = "/keys/me-cert.pub"
        profile.sshCertificateBookmark = Data([4])
        try store.save(profile)

        let loaded = try #require(try store.allProfiles().first)
        #expect(loaded.sshCertificatePath == "/keys/me-cert.pub")
        #expect(loaded.sshCertificateBookmark == Data([4]))
        #expect(loaded.sshJumpHosts == [jump, Self.second])
        let ssh = try #require(loaded.makeConfig(password: nil).ssh)
        #expect(ssh.certificatePaths == ["/keys/me-cert.pub"])
        #expect(ssh.jumpHosts.map(\.certificatePaths) == [["/keys/edge-cert.pub"], []])
    }

    /// Lists saved before certificates existed have no such fields.
    @Test func aJumpHostSavedWithoutACertificateHasNone() throws {
        let saved = try JSONEncoder().encode(Self.second)
        let text = String(decoding: saved, as: UTF8.self)
        #expect(!text.contains("certificate"))
        #expect(try JSONDecoder().decode(SSHJumpHostProfile.self, from: saved) == Self.second)
    }

    /// Profiles saved before the setting existed ask about a new server.
    @Test func newServersAreAskedAboutUnlessTheProfileSaysOtherwise() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v42-query-replay-plan-kind")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO connection_profile (id, driverID, name, sortOrder, tlsMode, sshEnabled, sshHost, sshUsername, createdAt)
                VALUES (?, 'postgres', 'old', 0, 'prefer', 1, 'bastion', 'ops', ?)
                """, arguments: [UUID(), Date()])
        }
        try BerryStore.migrator.migrate(queue)
        var profile = try #require(try queue.read { try ConnectionProfile.fetchOne($0) })
        #expect(profile.makeConfig(password: nil).ssh?.acceptsNewHostKeys == false)
        profile.sshAcceptsNewHostKeys = true
        #expect(profile.makeConfig(password: nil).ssh?.acceptsNewHostKeys == true)
    }

    /// What the Keychain still holds is not used by a connection that asks.
    @Test func aProfileThatAsksForItsSecretsUsesNoStoredOne() throws {
        let store = try BerryStore(path: ":memory:")
        var profile = Self.tunnelled(jumps: [Self.first])
        #expect(!profile.sshAsksForSecrets)
        profile.sshAsksForSecrets = true
        try store.save(profile)
        let loaded = try #require(try store.allProfiles().first)
        #expect(loaded.sshAsksForSecrets)
        let stored = [Self.first.id: SSHJumpHostSecret(password: "jump", keyPassphrase: "jump-phrase")]
        let config = loaded.makeConfig(
            password: "database", sshPassword: "host", sshPassphrase: "phrase", jumpHostSecrets: stored)
        let ssh = try #require(config.ssh)
        #expect(config.password == "database")
        #expect(ssh.password == nil && ssh.keyPassphrase == nil)
        #expect(ssh.jumpHosts.map(\.password) == [nil])
        #expect(ssh.jumpHosts.map(\.keyPassphrase) == [nil])
    }

    @Test func aJumpHostHasMovedWhenItsServerOrUserIsAnother() {
        let before = Self.tunnelled(jumps: [Self.first, Self.second])
        var reordered = before
        reordered.sshJumpHosts = [Self.second, Self.first]
        reordered.sshJumpHosts[0].keyPath = "/keys/other"
        #expect(!reordered.hasMovedJumpHost(since: before))
        #expect(!Self.tunnelled(jumps: [Self.first]).hasMovedJumpHost(since: before))
        #expect(!before.hasMovedJumpHost(since: Self.tunnelled(jumps: [])))
        var moved = before
        moved.sshJumpHosts[1].username = "other"
        #expect(moved.hasMovedJumpHost(since: before))
    }

    /// A new password is for the server the SSH config file named when it was
    /// typed. One that is kept stays with its own, and a connection entered
    /// by hand has its server in the profile.
    @Test func aLinkedProfileNotesTheServerOfItsPassword() throws {
        let store = try BerryStore(path: ":memory:")
        var profile = ConnectionProfile(driverID: "postgres", name: "linked", sshEnabled: true, sshConfigHost: "db")
        profile.bindSSHPassword(isNew: true, to: "ops@a:22", replacing: nil)
        try store.save(profile)
        let saved = try #require(try store.allProfiles().first)
        #expect(saved.sshPasswordServer == "ops@a:22")
        #expect(saved.makeConfig(password: nil, sshPassword: "p").ssh?.passwordServer == "ops@a:22")

        var renamed = saved
        renamed.name = "other"
        renamed.bindSSHPassword(isNew: false, to: "ops@b:22", replacing: saved)
        #expect(renamed.sshPasswordServer == "ops@a:22")
        renamed.bindSSHPassword(isNew: true, to: "ops@b:22", replacing: saved)
        #expect(renamed.sshPasswordServer == "ops@b:22")
        // The file could not be read when it was typed.
        renamed.bindSSHPassword(isNew: true, to: nil, replacing: saved)
        #expect(renamed.sshPasswordServer == nil)

        var moved = saved
        moved.sshConfigHost = "elsewhere"
        moved.bindSSHPassword(isNew: false, to: "ops@a:22", replacing: saved)
        #expect(moved.sshPasswordServer == nil)
        var byHand = saved
        byHand.sshConfigHost = nil
        byHand.bindSSHPassword(isNew: true, to: "ops@a:22", replacing: saved)
        #expect(byHand.sshPasswordServer == nil)
        var asking = saved
        asking.sshAsksForSecrets = true
        asking.bindSSHPassword(isNew: true, to: "ops@a:22", replacing: saved)
        #expect(asking.sshPasswordServer == nil)
    }

    /// Rows from before the column do not say which server the password is
    /// for: a linked one is asked about, one entered by hand goes on.
    @Test func olderProfilesNoteNoServer() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v143-ssh-certificate")
        try queue.write { db in
            for name in [nil, "db"] {
                try db.execute(sql: """
                    INSERT INTO connection_profile
                        (id, driverID, name, sortOrder, tlsMode, sshEnabled, sshHost, sshUsername, sshConfigHost, createdAt)
                    VALUES (?, 'postgres', 'old', 0, 'prefer', 1, 'bastion', 'ops', ?, ?)
                    """, arguments: [UUID(), name, Date()])
            }
        }
        try BerryStore.migrator.migrate(queue)
        let profiles = try queue.read { try ConnectionProfile.fetchAll($0) }
        #expect(profiles.count == 2)
        for profile in profiles {
            let ssh = try #require(profile.makeConfig(password: nil, sshPassword: "p").ssh)
            #expect(ssh.password == "p")
            #expect(ssh.passwordServer == nil)
        }
    }

    /// A profile linked to a host of the SSH config file keeps the name and
    /// what was typed in place of the file's values, and nothing else.
    @Test func aLinkedProfileKeepsTheNameAndTheTypedValues() throws {
        let store = try BerryStore(path: ":memory:")
        let linked = ConnectionProfile(driverID: "postgres", name: "linked", sshEnabled: true, sshConfigHost: "db")
        try store.save(linked)
        let loaded = try #require(try store.allProfiles().first)
        #expect(loaded.sshConfigHost == "db")
        let ssh = try #require(loaded.makeConfig(password: nil).ssh)
        #expect(ssh.configHost == "db")
        #expect(ssh.host.isEmpty)
        #expect(ssh.port == 0)
        #expect(ssh.username.isEmpty)

        var typed = loaded
        typed.sshUsername = "ops"
        typed.sshPort = 2222
        let overriding = try #require(typed.makeConfig(password: nil).ssh)
        #expect(overriding.username == "ops")
        #expect(overriding.port == 2222)
        #expect(overriding.host.isEmpty)

        try store.save(typed)
        let saved = try #require(try store.allProfiles().first)
        #expect(saved.sshHost == nil)
        #expect(saved.sshPort == 2222)
        #expect(saved.sshUsername == "ops")
    }

    /// A linked profile names no server a version without linked connections
    /// could reach.
    @Test(arguments: [(nil, nil), ("bastion", nil), (nil, "ops"), ("bastion", "ops")] as [(String?, String?)])
    func anOlderVersionCannotOpenALinkedProfileWithoutItsTunnel(host: String?, username: String?) throws {
        let store = try BerryStore(path: ":memory:")
        let linked = ConnectionProfile(
            driverID: "postgres", name: "prod", host: "localhost", port: 5432, sshEnabled: true, sshHost: host,
            sshUsername: username, sshConfigHost: "prod-bastion")
        try store.save(linked)
        let queue = try #require(store.dbQueue)
        let row = try #require(try queue.read { try Row.fetchOne($0, sql: "SELECT * FROM connection_profile") })
        let storedHost: String? = row["sshHost"]
        let storedUsername: String? = row["sshUsername"]
        #expect(storedHost?.hasSuffix("needs-newer-berrydb.invalid") == true)
        #expect(storedUsername?.isEmpty == false)

        let loaded = try #require(try store.allProfiles().first)
        #expect(loaded.sshHost == host)
        #expect(loaded.sshUsername == username)
    }

    @Test func aProfileWithoutItsServerStillWantsATunnel() throws {
        let profile = ConnectionProfile(driverID: "postgres", name: "half", host: "localhost", sshEnabled: true)
        #expect(profile.makeConfig(password: nil).ssh?.host.isEmpty == true)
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

    /// A saved password was meant for one user of one server.
    @Test func aSavedPasswordStaysWithItsServer() {
        let saved = Self.tunnelled(jumps: [Self.first, Self.second])
        var renamed = saved
        renamed.name = "other"
        renamed.sshKeyPath = "/keys/other"
        #expect(renamed.hasSSHHost(of: saved))
        let changes: [(inout ConnectionProfile) -> Void] = [
            { $0.sshHost = "other.example" }, { $0.sshPort = 2200 }, { $0.sshUsername = "root" },
            { $0.sshConfigHost = "bastion" },
        ]
        for change in changes {
            var changed = saved
            change(&changed)
            #expect(!changed.hasSSHHost(of: saved))
        }
        var linked = saved
        (linked.sshConfigHost, linked.sshPort) = ("bastion", nil)
        var typed = linked
        typed.sshPort = 22
        #expect(!typed.hasSSHHost(of: linked))

        #expect(renamed.keepsSSHPassword(of: saved))
        #expect(!linked.keepsSSHPassword(of: saved))
        var asking = saved
        asking.sshAsksForSecrets = true
        #expect(saved.hasSSHHost(of: asking))
        #expect(!saved.keepsSSHPassword(of: asking))

        let stored: [UUID: SSHJumpHostSecret] = [
            Self.first.id: SSHJumpHostSecret(password: "one", keyPassphrase: "phrase"),
            Self.second.id: SSHJumpHostSecret(password: "two"),
        ]
        var moved = Self.first
        moved.host = "other.example"
        let kept = SSHJumpHostSecret.ofUnchangedServers(
            stored, before: saved.sshJumpHosts, now: [Self.second, moved])
        #expect(kept[Self.first.id] == SSHJumpHostSecret(password: nil, keyPassphrase: "phrase"))
        #expect(kept[Self.second.id] == stored[Self.second.id])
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
