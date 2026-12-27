import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres
@testable import BerryTunnel

/// Every way a single-hop tunnel signs in, each followed by a query to the
/// `postgres16` service of Tests/docker/compose.yml, which resolves only
/// inside the compose network, so the rows can only have come through the
/// tunnel. Each case names the engine it runs on and checks that
/// `SSHTransportPolicy` routes the credential there, so a key that stops
/// working on its engine, or a policy that moves it to another engine,
/// fails here.
///
/// Ed25519 and ECDSA keys run on both engines: in process by default, and
/// on the system ssh when a server shares no algorithm with SwiftNIO SSH
/// (`NIOSSHEngine.fallback`). So does an RSA key, which starts on the system
/// ssh and goes on in process where a server wants more than the key
/// (`SSHEngineChoiceTests`). A password runs in process only.
///
/// The bastions run OpenSSH 10.3p1, whose sshd accepts no SHA-1 `ssh-rsa`
/// signature: `sshd -T` in the image pinned in compose.yml lists only
/// rsa-sha2-512 and rsa-sha2-256 for RSA in `PubkeyAcceptedAlgorithms`, and
/// neither the image's configuration nor `provision.sh` changes it. Every
/// RSA case therefore also shows the key signs with SHA-2.
enum SSHSignInMatrix {
    static let target = SSHForwardTarget(host: "postgres16", port: 5432)

    /// Ed25519 and ECDSA keys in every container the decoder reads, with
    /// and without a passphrase. The OpenSSH keys are encrypted as
    /// `ssh-keygen` 10.6 does by default: aes256-ctr and 32 bcrypt rounds.
    static let curveKeys: [SSHKeyFixtures.ClientKey] = {
        var keys: [SSHKeyFixtures.ClientKey] = []
        for type in ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521"] {
            keys.append(.plain("OpenSSHKeys/\(type)/unencrypted"))
            keys.append(.encrypted("OpenSSHKeys/\(type)/aes256-ctr-a32"))
        }
        keys.append(.encrypted("PEMKeys/ed25519-pkcs8-encrypted"))
        keys.append(.plain("PEMKeys/p256-sec1"))
        keys.append(.plain("PEMKeys/p256-pkcs8"))
        keys.append(.encrypted("PEMKeys/p384-sec1-aes256"))
        keys.append(.plain("PEMKeys/p521-pkcs8"))
        for curve in ["prime256v1", "secp384r1", "secp521r1"] {
            keys.append(.plain("PEMKeys/named-\(curve)-sec1"))
            keys.append(.plain("PEMKeys/named-\(curve)-pkcs8"))
        }
        keys.append(.encrypted("PEMKeys/named-prime256v1-pkcs8-encrypted"))
        keys.append(.plain("PEMKeys/ec-parameters-sec1"))
        return keys
    }()

    /// The RSA key in every container and cipher the decoder reads: the
    /// OpenSSH format, PKCS#1 plain and with each classic PEM cipher, and
    /// PKCS#8 plain and with each PBES2 cipher.
    static let rsaKeys: [SSHKeyFixtures.ClientKey] = {
        var keys: [SSHKeyFixtures.ClientKey] = [
            .plain("OpenSSHKeys/rsa/unencrypted"),
            .encrypted("OpenSSHKeys/rsa/aes256-ctr-a32"),
            .plain("OpenSSHKeys/pem/rsa-pkcs1"),
            .encrypted("OpenSSHKeys/pem/rsa-pkcs1-encrypted"),
            .plain("PEMKeys/rsa-pkcs1"),
            .encrypted("PEMKeys/rsa-pkcs1-encrypted"),
            .plain("PEMKeys/rsa-pkcs8"),
            .encrypted("PEMKeys/rsa-pkcs8-encrypted"),
        ]
        for cipher in ["aes128", "aes192", "aes256", "des3"] {
            keys.append(.encrypted("PEMKeys/rsa-pkcs1-\(cipher)"))
            keys.append(.encrypted("PEMKeys/rsa-pkcs8-pbes2-\(cipher)"))
        }
        keys.append(.encrypted("PEMKeys/rsa-pkcs8-pbes2-sha256"))
        return keys
    }()

    /// The system ssh engine with the supervisor `swift test` builds and a
    /// process log of its own, removed by the caller.
    static func systemEngine(log: URL) -> AgreeingEngine {
        AgreeingEngine(SystemSSHEngine(
            supervisor: SystemSSHEngineTests.supervisor, processLog: SystemSSHProcessLog(fileURL: log),
            readinessTimeout: .seconds(30)))
    }

    static func processLog() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory() + "ssh-processes-\(UUID().uuidString)")
    }

    /// The engine the app would choose for `hop`.
    static func chosenEngine(for hop: SSHHop) -> any SSHTransportEngine {
        SSHTransportPolicy.engine(for: hop, target: target, supervisor: SystemSSHEngineTests.supervisor)
    }

    /// Opens a tunnel to `postgres16` through `engine` and returns the rows
    /// of `SELECT 1` read through it.
    static func selectOne(hop: SSHHop, engine: any SSHTransportEngine) async throws -> [[BerryValue]] {
        let tunnel = try await SSHTunnel.open(
            hop: hop, targetHost: target.host, targetPort: target.port, engine: engine)
        do {
            let pg = try #require(TestServer.postgres)
            let connection = try await PostgresDriverConnection(config: ConnectionConfig(
                driver: .postgres, name: "via-tunnel", host: "127.0.0.1", port: tunnel.localPort,
                username: pg.username, password: pg.password, database: pg.database))
            let result = try await DriverConformance { connection }.drain(connection.execute("SELECT 1"))
            await connection.close()
            await tunnel.close()
            return result.rows
        } catch {
            await tunnel.close()
            throw error
        }
    }
}

/// Key sign-in in process, against the `ssh-keys` bastion
/// (`BERRYDB_TEST_SSH_KEYS`), whose ed25519 host key SwiftNIO SSH accepts.
@Suite(
    "SSH sign-in matrix in process",
    .enabled(if: TestServer.sshKeys != nil && TestServer.postgres != nil))
struct SSHSignInMatrixInProcessTests {
    @Test(arguments: SSHSignInMatrix.curveKeys)
    func aCurveKeyQueriesInProcess(key: SSHKeyFixtures.ClientKey) async throws {
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(TestServer.sshKeys!, key: key), knownHosts: makeIsolatedKnownHosts())
        #expect(SSHSignInMatrix.chosenEngine(for: hop) is NIOSSHEngine)
        // No fallback, so a sign-in that fails in process is not hidden by
        // the system ssh.
        let engine = AgreeingEngine(NIOSSHEngine(fallback: nil))
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: engine)
        #expect(rows == [[.int(1)]])
    }

    /// The key without a passphrase and with one: which container it comes
    /// in is decided before either engine sees it.
    @Test(arguments: SSHSignInMatrix.rsaKeys.prefix(2))
    func anRSAKeyQueriesInProcess(key: SSHKeyFixtures.ClientKey) async throws {
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(TestServer.sshKeys!, key: key), knownHosts: makeIsolatedKnownHosts())
        let engine = AgreeingEngine(NIOSSHEngine(fallback: nil))
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: engine)
        #expect(rows == [[.int(1)]])
    }
}

/// Key sign-in on the system ssh, against the same bastion. Serialized as
/// the other suites that start the supervisor are.
@Suite(
    "SSH sign-in matrix on the system ssh",
    .enabled(if: TestServer.sshKeys != nil && TestServer.postgres != nil), .serialized)
struct SSHSignInMatrixSystemTests {
    @Test(arguments: SSHSignInMatrix.rsaKeys)
    func anRSAKeyQueriesThroughTheSystemSSH(key: SSHKeyFixtures.ClientKey) async throws {
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(TestServer.sshKeys!, key: key), knownHosts: makeIsolatedKnownHosts())
        #expect(SSHSignInMatrix.chosenEngine(for: hop) is SystemSSHEngine)
        let log = SSHSignInMatrix.processLog()
        defer { try? FileManager.default.removeItem(at: log) }
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: SSHSignInMatrix.systemEngine(log: log))
        #expect(rows == [[.int(1)]])
    }

    /// The engine the in-process one falls back to signs with these keys
    /// as well.
    @Test(arguments: SSHSignInMatrix.curveKeys)
    func aCurveKeyQueriesThroughTheSystemSSH(key: SSHKeyFixtures.ClientKey) async throws {
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(TestServer.sshKeys!, key: key), knownHosts: makeIsolatedKnownHosts())
        let log = SSHSignInMatrix.processLog()
        defer { try? FileManager.default.removeItem(at: log) }
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: SSHSignInMatrix.systemEngine(log: log))
        #expect(rows == [[.int(1)]])
    }

    /// A store written before full host keys were kept pins a server by
    /// its fingerprint alone, which no known_hosts line can hold. An RSA
    /// key, which moves the connection to the system ssh, still connects
    /// to that server and keeps its pin.
    @Test func anRSAKeyConnectsToAServerPinnedByItsFingerprintAlone() async throws {
        let server = TestServer.sshKeys!
        let knownHosts = makeIsolatedKnownHosts()
        knownHosts.record(host: server.host, port: server.port, fingerprint: SSHKeyFixtures.ed25519HostFingerprint)
        let hop = try await SSHTunnel.hop(
            for: SSHKeyFixtures.config(server, key: .encrypted("OpenSSHKeys/rsa/aes256-ctr-a32")),
            knownHosts: knownHosts)
        #expect(SystemSSHConfig.HostKeyCheck.from(knownHosts, host: server.host, port: server.port)
            == .pinnedFingerprint(SSHKeyFixtures.ed25519HostFingerprint))
        let log = SSHSignInMatrix.processLog()
        defer { try? FileManager.default.removeItem(at: log) }
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: SSHSignInMatrix.systemEngine(log: log))
        #expect(rows == [[.int(1)]])
        #expect(knownHosts.storedFingerprint(host: server.host, port: server.port)
            == SSHKeyFixtures.ed25519HostFingerprint)
    }
}

/// Password sign-in, against the `sshd` bastion (`BERRYDB_TEST_SSH`), the
/// one that accepts a password.
@Suite(
    "SSH sign-in matrix with a password",
    .enabled(if: TestServer.ssh != nil && TestServer.postgres != nil))
struct SSHSignInMatrixPasswordTests {
    @Test func aPasswordQueriesInProcess() async throws {
        let server = TestServer.ssh!
        let config = SSHConfig(
            host: server.host, port: server.port, username: server.username, password: server.password, acceptsNewHostKeys: true)
        let hop = try await SSHTunnel.hop(for: config, knownHosts: makeIsolatedKnownHosts())
        #expect(SSHSignInMatrix.chosenEngine(for: hop) is NIOSSHEngine)
        let engine = AgreeingEngine(NIOSSHEngine(fallback: nil))
        let rows = try await SSHSignInMatrix.selectOne(hop: hop, engine: engine)
        #expect(rows == [[.int(1)]])
    }
}
