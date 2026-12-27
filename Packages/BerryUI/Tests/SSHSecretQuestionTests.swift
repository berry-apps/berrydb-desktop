import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverQdrant
import BerryDriverRedis
import BerryDriverSQLite
import BerryDriverTestKit
import BerryKeyValueKit
import BerryStore
import Foundation
import SQLite3
import Testing

@testable import BerryCore
@testable import BerryTunnel
@testable import BerryUI

private func hasStopped(_ state: TunnelWatch.State) -> Bool {
    if case .down(let status) = state, status.phase == .stopped(.refused) { true } else { false }
}

/// Whether this process can keep something in the Keychain, which a
/// machine without a login session does not allow.
private let hasKeychain: Bool = {
    let id = UUID()
    defer { KeychainService.deleteSecrets(profileID: id) }
    return KeychainService.savePassword("probe", kind: .ssh, profileID: id)
}()

@MainActor
@Suite("SSH passwords asked for in the workspace", .timeLimit(.minutes(5)))
struct SSHSecretQuestionTests {
    private let knownHosts = KnownHostsStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("berry-kh-\(UUID().uuidString)"))

    /// A workspace and a saved profile that asks for its password, through
    /// `server`.
    private func workspace(
        _ driver: DriverID, filePath: String? = nil, through server: LoopbackSSHServer, store: TemporaryStoreFile
    ) throws -> (WorkspaceViewModel, ConnectionProfile) {
        let vm = try WorkspaceViewModel(storePath: store.path)
        vm.connectionManager = ConnectionManager(knownHosts: knownHosts)
        vm.tunnelKnownHosts = knownHosts
        // One left in the Keychain is not used.
        vm.secretReader = { kind, _ in kind == .ssh ? "outdated" : nil }
        var profile = ConnectionProfile(
            driverID: driver.rawValue, name: "asks", filePath: filePath, host: "db.test", port: 1, username: "u",
            database: "d", tlsMode: TLSMode.disable.rawValue)
        profile.sshEnabled = true
        profile.sshHost = "127.0.0.1"
        profile.sshPort = server.port
        profile.sshUsername = LoopbackSSHServer.username
        profile.sshAcceptsNewHostKeys = true
        profile.sshAsksForSecrets = true
        vm.save(profile: profile, secrets: ConnectionSecrets())
        return (vm, profile)
    }

    /// The answer connects and is forgotten. After a drop the connection
    /// waits, asks once somebody wants it back, and keeps its session.
    @Test func thePersonIsAskedWhenConnectingAndAgainAfterADrop() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let store = TemporaryStoreFile()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-asks-\(UUID().uuidString).sqlite")
        defer {
            store.remove()
            try? FileManager.default.removeItem(at: file)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE t (id INTEGER PRIMARY KEY);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let server = try await LoopbackSSHServer.start()
        let (vm, profile) = try workspace(.sqlite, filePath: file.path, through: server, store: store)

        await vm.connect(profile: profile)
        let first = try #require(vm.sshSecretQuestion)
        #expect(first.server == "tester@127.0.0.1:\(server.port)")
        #expect(server.signInRequests == 0)
        // A wrong answer leads to another question, which says so.
        await vm.connect(profile: try #require(vm.answer(first, with: "wrong")))
        let second = try #require(vm.sshSecretQuestion)
        #expect(second.wasWrong)
        await vm.connect(profile: try #require(vm.answer(second, with: LoopbackSSHServer.password)))
        #expect(vm.sshSecretQuestion == nil)
        let session = try #require(vm.session)

        let watch = try #require(vm.tunnelWatch)
        await server.close()
        let back = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port)
        try await until { await MainActor.run { hasStopped(watch.state) } }
        #expect(vm.sshSecretQuestion == nil)
        #expect(back.signInRequests == 0)

        watch.tryNow()
        let again = try #require(vm.sshSecretQuestion)
        vm.continueSSH(try #require(vm.answer(again, with: "wrong")))
        // The person is there, so the next question needs no click.
        try await until { await MainActor.run { vm.sshSecretQuestion != nil } }
        let last = try #require(vm.sshSecretQuestion)
        #expect(last.wasWrong)
        vm.continueSSH(try #require(vm.answer(last, with: LoopbackSSHServer.password)))
        try await until { await MainActor.run { watch.state == .connected } }
        #expect(vm.session?.id == session.id)

        // The question about a server that was taken off the list comes
        // before anything is sent to it, and what was typed is not lost.
        await back.close()
        knownHosts.remove(host: "127.0.0.1", port: server.port)
        let third = try await LoopbackSSHServer.start(hostKey: server.hostKey, port: server.port)
        try await until { await MainActor.run { hasStopped(watch.state) } }
        watch.tryNow()
        let typed = try #require(vm.sshSecretQuestion)
        vm.continueSSH(try #require(vm.answer(typed, with: LoopbackSSHServer.password)))
        try await until { await MainActor.run { vm.hostKeyQuestion != nil } }
        #expect(third.signInRequests == 0)
        let key = try #require(vm.hostKeyQuestion)
        vm.continueSSH(try #require(vm.admitHostKey(key)))
        try await until { await MainActor.run { watch.state == .connected } }
        #expect(vm.sshSecretQuestion == nil)
        vm.disconnect()
        await third.close()
    }

    /// A second window through the same SSH server uses its open
    /// connection. Once that is gone the question comes in the window that
    /// connects, and the answer leads to the database of that window.
    @Test func theWindowOfAnotherDatabaseKeepsItThroughTheQuestion() async throws {
        let store = TemporaryStoreFile(), databases = StubDatabaseServer()
        defer { store.remove() }
        let server = try await LoopbackSSHServer.start()
        func window() throws -> (WorkspaceViewModel, ConnectionProfile) {
            let (vm, _) = try workspace(.postgres, through: server, store: store)
            vm.intelligenceEntitled = false
            vm.connectionManager = ConnectionManager(knownHosts: knownHosts, driverType: { _ in StubDatabaseDriver.self })
            vm.metadataConnections = MetadataConnections(driverType: { _ in StubDatabaseDriver.self })
            var profile = try #require(vm.profiles.first)
            profile.name = databases.name
            profile.database = "shop"
            vm.save(profile: profile, secrets: ConnectionSecrets())
            return (vm, profile)
        }
        let (other, profile) = try window()
        let target = DatabaseWorkspaceTarget(profileID: profile.id, database: "archive")

        await other.connectDatabaseWorkspace(target)
        let question = try #require(other.sshSecretQuestion)
        #expect(other.session == nil && other.disconnectedTarget == target && databases.openedDatabases.isEmpty)
        other.continueSSH(try #require(other.answer(question, with: LoopbackSSHServer.password)))
        try await until { await MainActor.run { other.session != nil && !other.isConnecting } }
        #expect(other.otherDatabase == "archive" && databases.openedDatabases.first == "archive")

        // The connection's own window joins the sign-in of the other one.
        let signIns = server.signInRequests
        let own = try WorkspaceViewModel(storePath: store.path)
        own.intelligenceEntitled = false
        own.secretReader = other.secretReader
        own.connectionManager = other.connectionManager
        await own.connect(profile: profile)
        #expect(own.sshSecretQuestion == nil && own.session != nil, "\(own.errorMessage ?? "no message")")
        #expect(server.signInRequests == signIns)
        own.disconnect()
        other.disconnect()
        await server.close()
    }

    /// The question comes for every kind of database, when connecting and in
    /// Test Connection. No database answers here.
    @Test(arguments: [DriverID.postgres, .qdrant, .redis])
    func everyKindOfDatabaseAsks(driver: DriverID) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DataSourceRegistry.register(QdrantDriver.self)
        KeyValueRegistry.register(RedisDriver.self)
        let store = TemporaryStoreFile()
        defer { store.remove() }
        // Nothing listens there. The stand-in for a target would answer Redis
        // with bytes that are no reply, on which valkey-swift 1.4.0 drops a
        // promise (`close()` in ValkeyChannelHandler+stateMachine.swift), and
        // a debug build of SwiftNIO stops the process. Remove the route with
        // an update to 1.5.0 or later, which has the correction:
        // https://github.com/valkey-io/valkey-swift/pull/401
        let server = try await LoopbackSSHServer.start(routes: ["db.test:1": 1])
        let (vm, profile) = try workspace(driver, through: server, store: store)

        let config = profile.makeConfig(password: nil, sshPassword: "outdated")
        let report = await vm.testConnection(config)
        let needed = try #require(report.sshSecret)
        #expect(server.signInRequests == 0)
        var typed = SSHTypedSecrets()
        typed.set(LoopbackSSHServer.password, for: needed)
        let answered = await vm.testConnection(config, typed: typed)
        #expect(answered.sshSecret == nil)
        #expect(answered.steps.first?.passed == true)

        await vm.connect(profile: profile)
        #expect(vm.sshSecretQuestion == needed)
        vm.dismissSSHSecretQuestion()
        #expect(vm.sshSecretQuestion == nil)
        await vm.connect(profile: profile)
        await vm.connect(profile: try #require(vm.answer(needed, with: LoopbackSSHServer.password)))
        #expect(vm.sshSecretQuestion == nil)
        #expect(server.signInRequests >= 2)
        vm.disconnect()
        await server.close()
    }

    @Test(.enabled(if: hasKeychain)) func choosingToBeAskedRemovesWhatWasSaved() throws {
        let store = TemporaryStoreFile()
        let vm = try WorkspaceViewModel(storePath: store.path)
        var profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "asks", host: "db.test", sshEnabled: true,
            sshHost: "bastion.test", sshUsername: "ops")
        let id = profile.id
        defer {
            store.remove()
            KeychainService.deleteSecrets(profileID: id)
        }
        func stored(_ kind: KeychainService.SecretKind) -> String? {
            KeychainService.readPassword(kind: kind, profileID: id)
        }
        vm.save(profile: profile, secrets: ConnectionSecrets(dbPassword: "db", sshPassword: "ssh", sshPassphrase: "key"))
        #expect(stored(.ssh) == "ssh")
        profile.sshAsksForSecrets = true
        vm.save(profile: profile, secrets: ConnectionSecrets(sshPassword: "typed", sshJumpHosts: "typed"))
        for kind in [KeychainService.SecretKind.ssh, .sshPassphrase, .sshJumpHosts] { #expect(stored(kind) == nil) }
        #expect(stored(.database) == "db")
        #expect(vm.storeError == nil)
    }

    @Test(.enabled(if: hasKeychain)) func aPasswordOfAnotherServerIsNotKept() throws {
        let store = TemporaryStoreFile()
        let vm = try WorkspaceViewModel(storePath: store.path)
        var profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "moves", host: "db.test", sshEnabled: true,
            sshHost: "bastion.test", sshUsername: "ops")
        let id = profile.id
        defer {
            store.remove()
            KeychainService.deleteSecrets(profileID: id)
        }
        func stored(_ kind: KeychainService.SecretKind) -> String? {
            KeychainService.readPassword(kind: kind, profileID: id)
        }
        vm.save(profile: profile, secrets: ConnectionSecrets(dbPassword: "db", sshPassword: "ssh"))
        profile.name = "renamed"
        vm.save(profile: profile, secrets: ConnectionSecrets())
        #expect(stored(.ssh) == "ssh")
        profile.sshHost = "other.test"
        vm.save(profile: profile, secrets: ConnectionSecrets())
        #expect(stored(.ssh) == nil)
        #expect(stored(.database) == "db")
        profile.sshHost = "third.test"
        vm.save(profile: profile, secrets: ConnectionSecrets(sshPassword: "typed"))
        #expect(stored(.ssh) == "typed")
    }

    /// A Keychain that refuses to remove a password leaves the connection as
    /// it was when the password would go to another server, and only says so
    /// where nothing uses it any more.
    @Test func aPasswordThatStaysKeepsItsServer() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        var asked: [[KeychainService.SecretKind]] = []
        vm.secretRemover = { kinds, _ in
            asked.append(kinds)
            return kinds.isEmpty
        }
        func saved() -> ConnectionProfile? { vm.profiles.first }
        let jump = SSHJumpHostProfile(host: "edge.test", username: "ops")
        let profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "stays", host: "db.test", sshEnabled: true,
            sshHost: "bastion.test", sshUsername: "ops", sshJumpHosts: [jump])
        vm.save(profile: profile, secrets: ConnectionSecrets())
        #expect(vm.storeError == nil)

        var renamed = profile
        renamed.name = "renamed"
        vm.save(profile: renamed, secrets: ConnectionSecrets())
        #expect(vm.storeError == nil)
        #expect(saved()?.name == "renamed")

        var moved = renamed
        moved.sshHost = "other.test"
        asked = []
        vm.save(profile: moved, secrets: ConnectionSecrets())
        #expect(asked == [[.ssh]])
        #expect(vm.storeError != nil)
        #expect(saved()?.sshHost == "bastion.test")

        var movedJump = renamed
        movedJump.sshJumpHosts[0].host = "other.test"
        asked = []
        vm.save(profile: movedJump, secrets: ConnectionSecrets())
        #expect(asked == [[.sshJumpHosts]])
        #expect(saved()?.sshJumpHosts == [jump])

        var off = renamed
        (off.sshEnabled, off.sshHost, off.sshUsername, off.sshJumpHosts) = (false, nil, nil, [])
        asked = []
        vm.save(profile: off, secrets: ConnectionSecrets())
        #expect(asked == [[], [.ssh, .sshPassphrase, .sshJumpHosts]])
        #expect(vm.storeError != nil)
        #expect(saved()?.sshEnabled == false)
        // Without a tunnel there is nothing to remove.
        asked = []
        vm.save(profile: off, secrets: ConnectionSecrets())
        #expect(asked == [[], []])
        #expect(vm.storeError == nil)
    }

    /// The SSH config file can lead to another server under the same name,
    /// so the server a password is for counts and not only what was typed.
    @Test func aPasswordThatStaysKeepsTheServerOfItsConfigHost() throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        var asked: [[KeychainService.SecretKind]] = []
        vm.secretRemover = { kinds, _ in
            asked.append(kinds)
            return kinds.isEmpty
        }
        func saved() -> ConnectionProfile? { vm.profiles.first }
        var linked = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "linked", sshEnabled: true, sshConfigHost: "db")
        linked.sshPasswordServer = "ops@a.test:22"
        vm.save(profile: linked, secrets: ConnectionSecrets())
        #expect(vm.storeError == nil)

        // Refused, so nothing is written for the new server either.
        var followed = linked
        followed.sshPasswordServer = "ops@b.test:22"
        asked = []
        vm.save(profile: followed, secrets: ConnectionSecrets(sshPassword: "typed"))
        #expect(asked == [[.ssh]])
        #expect(vm.storeError != nil)
        #expect(saved()?.sshPasswordServer == "ops@a.test:22")

        var asking = linked
        asking.sshPasswordServer = nil
        asking.sshAsksForSecrets = true
        asked = []
        vm.save(profile: asking, secrets: ConnectionSecrets())
        #expect(asked == [[], [.ssh, .sshPassphrase, .sshJumpHosts]])
        #expect(saved()?.sshAsksForSecrets == true)

        // What could not be removed then is not used once nothing is asked.
        var keeping = asking
        keeping.sshAsksForSecrets = false
        asked = []
        vm.save(profile: keeping, secrets: ConnectionSecrets())
        #expect(asked == [[.ssh, .sshJumpHosts]])
        #expect(saved()?.sshAsksForSecrets == true)
    }

    /// What is typed for the new server is written after the old password is
    /// gone. A sheet that still knows the old server keeps no newer password.
    @Test(.enabled(if: hasKeychain)) func aPasswordOfAnotherConfigServerIsNotKept() throws {
        let store = TemporaryStoreFile()
        let vm = try WorkspaceViewModel(storePath: store.path)
        var profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "linked", sshEnabled: true, sshConfigHost: "db")
        let id = profile.id
        defer {
            store.remove()
            KeychainService.deleteSecrets(profileID: id)
        }
        func stored() -> String? { KeychainService.readPassword(kind: .ssh, profileID: id) }
        profile.sshPasswordServer = "ops@a.test:22"
        vm.save(profile: profile, secrets: ConnectionSecrets(sshPassword: "first"))
        var renamed = profile
        renamed.name = "renamed"
        vm.save(profile: renamed, secrets: ConnectionSecrets())
        #expect(stored() == "first")
        var followed = renamed
        followed.sshPasswordServer = "ops@b.test:22"
        vm.save(profile: followed, secrets: ConnectionSecrets(sshPassword: "second"))
        #expect(stored() == "second")
        vm.save(profile: renamed, secrets: ConnectionSecrets())
        #expect(stored() == nil)
    }

    /// The copy of the secrets may still be on its way when the new
    /// connection is changed, and must not bring back what that removes.
    @Test(.enabled(if: hasKeychain)) func aCopyThatIsToAskKeepsNothing() async throws {
        let store = TemporaryStoreFile()
        let vm = try WorkspaceViewModel(storePath: store.path)
        let profile = ConnectionProfile(
            driverID: DriverID.postgres.rawValue, name: "original", host: "db.test", sshEnabled: true,
            sshHost: "bastion.test", sshUsername: "ops")
        vm.save(profile: profile, secrets: ConnectionSecrets(dbPassword: "db", sshPassword: "ssh", sshPassphrase: "key"))
        vm.duplicate(profile: profile)
        var copy = try #require(vm.profiles.first { $0.id != profile.id })
        let ids = [profile.id, copy.id]
        defer {
            store.remove()
            for id in ids { KeychainService.deleteSecrets(profileID: id) }
        }
        copy.sshAsksForSecrets = true
        vm.save(profile: copy, secrets: ConnectionSecrets())
        let secrets = await vm.storedSecrets(of: copy)
        #expect(secrets.password == "db")
        #expect(secrets.sshPassword == nil)
        #expect(secrets.sshPassphrase == nil)
    }

    /// An attempt can succeed although it was told to stop.
    @Test func whatOpensAfterCancelIsClosed() async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        #expect(vm.beginConnect())
        let closed = Closed()
        var failure: (any Error)?
        do {
            _ = try await vm.waiting {
                vm.cancelConnecting()
                return 7
            } closing: { closed.values.append($0) }
        } catch {
            failure = error
        }
        #expect(failure is CancellationError)
        #expect(closed.values == [7])
    }

    /// The test of a connection waits for its tunnel the way an attempt does.
    @Test func aTestRunsAfterAStoppedAttempt() async throws {
        let store = TemporaryStoreFile()
        defer { store.remove() }
        let vm = try WorkspaceViewModel(storePath: store.path)
        _ = try? await vm.waiting { vm.cancelConnecting() } closing: { _ in }
        #expect(vm.wasStopped)
        _ = await vm.testConnection(ConnectionConfig(driver: .redis, name: "test", host: "127.0.0.1", port: 1))
        #expect(!vm.wasStopped)
        let value = try await vm.waiting { 7 } closing: { _ in }
        #expect(value == 7)
    }

    @MainActor private final class Closed {
        var values: [Int] = []
    }

    @Test func theQuestionNamesTheServerAndTheKey() {
        let password = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "ops@edge:22", message: ""))
        #expect(password.spokenField.contains("ops@edge:22"))
        #expect(password.keyPath == nil)
        let hidden = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "ops\u{202E}@edge:22", message: ""))
        #expect(!hidden.spokenField.contains("\u{202E}"))
        let afterKey = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "ops@edge:22", message: "", followsKey: true))
        #expect(afterKey.explanation != password.explanation)
        let both = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: true, server: "ops@edge:22", message: "", followsKey: true))
        #expect(both.explanation.contains("neither the private key nor the password"))
        let moved = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "ops@edge:22", message: "",
            withheldPassword: .savedFor("ops\u{202E}@old:22")))
        #expect(moved.explanation.contains("ops\\u{202E}@old:22"))
        let unknown = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "ops@edge:22", message: "", withheldPassword: .savedForUnknownServer))
        #expect(Set([password, afterKey, moved, unknown].map(\.explanation)).count == 4)
        let key = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .passphrase(keyPath: "/keys/edge"), wasWrong: false, server: "ops@edge:22", message: ""))
        #expect(key.keyPath == "/keys/edge")
        #expect(key.spokenField.contains("ops@edge:22"))
        let wrong = SSHSecretSheet.Words(SSHSecretNeeded(
            kind: .passphrase(keyPath: "/keys/edge"), wasWrong: true, server: "ops@edge:22", message: ""))
        #expect(wrong.explanation != key.explanation)
        #expect(wrong.title == key.title)
    }

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let password = SSHSecretNeeded(
            kind: .password, wasWrong: true, server: "deploy@bastion.example.com:22", message: "")
        let moved = SSHSecretNeeded(
            kind: .password, wasWrong: false, server: "deploy@bastion.example.com:22", message: "",
            withheldPassword: .savedFor("deploy@old-bastion.example.com:22"))
        let passphrase = SSHSecretNeeded(
            kind: .passphrase(keyPath: "/Volumes/Keys/work/id_ed25519"), wasWrong: false,
            server: "deploy@bastion.example.com:22", message: "")
        try await ViewSnapshot.write(
            "ssh-password-wrong", size: CGSize(width: 440, height: 250), SSHSecretSheet(question: password) { _ in })
        try await ViewSnapshot.write(
            "ssh-password-other-server", size: CGSize(width: 440, height: 270),
            SSHSecretSheet(question: moved) { _ in })
        try await ViewSnapshot.write(
            "ssh-passphrase", size: CGSize(width: 440, height: 290), SSHSecretSheet(question: passphrase) { _ in })
    }
}
