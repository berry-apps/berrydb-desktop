import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverQdrant
import BerryDriverRedis
import BerryDriverTestKit
import BerryKeyValueKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The secrets every connect path reads for a saved profile. The data
/// source and key-value paths once read only the database password (and
/// the Elasticsearch API key), so a tunnel whose SSH host or jump host
/// signs in with a password or an encrypted key passed the sheet's test,
/// which merges stored secrets, and then failed the real connect with
/// "missing password or private key".
///
/// The items come from `WorkspaceViewModel.secretReader`, never from the
/// login keychain.
@MainActor
@Suite("Stored profile secrets", .serialized)
struct StoredProfileSecretsTests {
    private func makeViewModel(items: [KeychainService.SecretKind: String], of profile: ConnectionProfile) throws
        -> WorkspaceViewModel
    {
        let vm = try WorkspaceViewModel(
            storePath: NSTemporaryDirectory() + "berry-secrets-\(UUID().uuidString).sqlite")
        let id = profile.id
        vm.secretReader = { kind, profileID in profileID == id ? items[kind] : nil }
        return vm
    }

    private func tunnelledProfile(driverID: String, sshPort: Int = 22, jumpHosts: [SSHJumpHostProfile])
        -> ConnectionProfile
    {
        ConnectionProfile(
            driverID: driverID, name: "tunnelled-\(driverID)", host: "db.internal", port: 6379,
            tlsMode: TLSMode.disable.rawValue, sshEnabled: true, sshHost: "bastion.example", sshPort: sshPort,
            sshUsername: "ops", sshJumpHosts: jumpHosts)
    }

    @Test(arguments: ["redis", "mongodb", "qdrant", "elasticsearch", "postgres"])
    func theTunnelsSecretsReachTheConfiguration(driverID: String) async throws {
        let edge = SSHJumpHostProfile(host: "edge.example", username: "hop")
        let inner = SSHJumpHostProfile(host: "inner.example", username: "hop", keyPath: "/keys/inner")
        var profile = tunnelledProfile(driverID: driverID, jumpHosts: [edge, inner])
        profile.sshKeyPath = "/keys/id_ed25519"
        let vm = try makeViewModel(items: [
            .database: "db-password",
            .ssh: "ssh-host-password",
            .sshPassphrase: "ssh-host-passphrase",
            .sshJumpHosts: try SSHJumpHostSecret.encode([
                edge.id: SSHJumpHostSecret(password: "edge-password"),
                inner.id: SSHJumpHostSecret(keyPassphrase: "inner-passphrase"),
            ]),
        ], of: profile)

        let config = await vm.storedSecrets(of: profile).config(for: profile)
        #expect(config.password == "db-password")
        let ssh = try #require(config.ssh)
        #expect(ssh.password == "ssh-host-password")
        #expect(ssh.keyPassphrase == "ssh-host-passphrase")
        #expect(ssh.jumpHosts.map(\.host) == ["edge.example", "inner.example"])
        #expect(ssh.jumpHosts[0].password == "edge-password")
        #expect(ssh.jumpHosts[0].keyPassphrase == nil)
        #expect(ssh.jumpHosts[1].password == nil)
        #expect(ssh.jumpHosts[1].keyPassphrase == "inner-passphrase")
        #expect(ssh.jumpHosts[1].privateKeyPath == "/keys/inner")
    }

    /// The API key reaches an Elasticsearch profile in API-key mode, and is
    /// not read for other drivers, which `makeConfig` would not pass it to.
    @Test func theElasticsearchAPIKeyIsReadForElasticsearchOnly() async throws {
        let elasticsearch = ConnectionProfile(
            driverID: "elasticsearch", name: "es", host: "es.internal", port: 9200, elasticsearchAPIKeyEnabled: true)
        let mongo = ConnectionProfile(driverID: "mongodb", name: "mongo", host: "mongo.internal", port: 27017)
        let esSecrets = await (try makeViewModel(items: [.elasticsearchAPIKey: "api-key"], of: elasticsearch))
            .storedSecrets(of: elasticsearch)
        #expect(esSecrets.config(for: elasticsearch).elasticsearchAPIKey == "api-key")
        let mongoSecrets = await (try makeViewModel(items: [.elasticsearchAPIKey: "api-key"], of: mongo))
            .storedSecrets(of: mongo)
        #expect(mongoSecrets.elasticsearchAPIKey == nil)
    }

    /// Each connect path, the real one, with the SSH host and the jump host
    /// signing in with stored passwords only. Without them the tunnel stops
    /// before connecting, with "missing password or private key"; with them
    /// it connects to the jump host, here a port nothing listens on, and the
    /// failure is that host refusing the connection. No SSH server is
    /// reached, so no host key is recorded in the known hosts the app uses.
    @Test(.timeLimit(.minutes(5)), arguments: ["redis", "qdrant", "postgres"])
    func theConnectPathSignsInWithTheStoredPasswords(driverID: String) async throws {
        KeyValueRegistry.register(RedisDriver.self)
        DataSourceRegistry.register(QdrantDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        let unused = try await LoopbackSSHServer.start()
        let closedPort = unused.port
        await unused.close()
        let jump = SSHJumpHostProfile(host: "127.0.0.1", port: closedPort, username: "hop")
        let profile = tunnelledProfile(driverID: driverID, jumpHosts: [jump])
        let vm = try makeViewModel(items: [
            .database: "db-password",
            .ssh: "ssh-host-password",
            .sshJumpHosts: try SSHJumpHostSecret.encode([jump.id: SSHJumpHostSecret(password: "edge-password")]),
        ], of: profile)

        switch driverID {
        case "redis": await vm.connectKeyValue(profile: profile)
        case "qdrant": await vm.connectDataSource(profile: profile)
        default: await vm.connect(profile: profile)
        }
        let message = try #require(vm.errorMessage)
        #expect(!message.contains("missing password or private key"), "\(message)")
        #expect(message.contains("jump host 1 (127.0.0.1:\(closedPort)): "), "\(message)")
        #expect(message.contains("Connection refused"), "\(message)")
        #expect(vm.keyValueSession == nil && vm.dataSourceSession == nil && vm.session == nil)
    }
}
