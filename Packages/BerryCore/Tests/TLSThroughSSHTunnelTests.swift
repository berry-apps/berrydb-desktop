import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverRedis
import BerryDriverTestKit
import BerryTunnel
import Foundation
import Testing

@testable import BerryCore

/// A profile with SSH and Verify certificate checks the certificate against
/// the profile's host, not the tunnel's local address. Needs the servers of
/// Tests/docker/tls-tunnel/compose.yml: each certificate lists only its
/// compose service name, and `<service>-alias` reaches the same server under
/// a name the certificate does not list.
@Suite(
    "TLS through an SSH tunnel",
    .serialized,
    .enabled(if: TestServer.tlsTunnelSSH != nil && TestServer.tlsTunnelCA != nil)
)
struct TLSThroughSSHTunnelTests {
    private let ssh: SSHConfig
    private let caPath: String
    private let knownHostsFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("berry-kh-\(UUID().uuidString)")

    init() throws {
        let server = try #require(TestServer.tlsTunnelSSH)
        ssh = SSHConfig(host: server.host, port: server.port, username: server.username, password: server.password, acceptsNewHostKeys: true)
        caPath = try #require(TestServer.tlsTunnelCA)
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
    }

    private func profile(_ driver: DriverID, host: String, port: Int, caCertPath: String?) -> ConnectionConfig {
        switch driver {
        case .mysql:
            ConnectionConfig(
                driver: .mysql, name: "mysql", host: host, port: port,
                username: "root", password: "berrypass", database: "berrydb_test",
                tlsMode: .verifyFull, caCertPath: caCertPath, ssh: ssh
            )
        default:
            ConnectionConfig(
                driver: .postgres, name: "pg", host: host, port: port,
                username: "berry", password: "berrypass", database: "berrydb_test",
                tlsMode: .verifyFull, caCertPath: caCertPath, ssh: ssh
            )
        }
    }

    /// Opens a session through ConnectionManager and returns the first value
    /// of `SELECT 1`.
    private func selectOne(_ config: ConnectionConfig) async throws -> BerryValue? {
        let manager = ConnectionManager(knownHosts: KnownHostsStore(fileURL: knownHostsFile))
        let session = try await manager.open(config)
        defer { Task { await manager.close(session.id) } }
        var value: BerryValue?
        for try await event in session.connection.execute("SELECT 1") {
            if case let .rows(rows) = event { value = rows.first?.first }
        }
        return value
    }

    private func failure(_ config: ConnectionConfig) async -> String? {
        do {
            _ = try await selectOne(config)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test("SQL drivers connect when the certificate names the profile's host", arguments: [DriverID.postgres, .mysql])
    func verifiedByProfileHost(driver: DriverID) async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        let port = driver == .mysql ? 3306 : 5432
        let value = try await selectOne(profile(driver, host: driver.rawValue, port: port, caCertPath: caPath))
        #expect(value != nil && value != .null)
    }

    /// Nothing is asked behind a tunnel. What the server showed is kept, and
    /// the second connection is held to it.
    @Test("In the Automatic setting the server is met through the tunnel", arguments: [DriverID.postgres, .mysql])
    func metThroughTheTunnel(driver: DriverID) async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        var config = profile(driver, host: driver.rawValue, port: driver == .mysql ? 3306 : 5432, caCertPath: nil)
        config.recognition = .new
        let manager = ConnectionManager(knownHosts: KnownHostsStore(fileURL: knownHostsFile))
        let session = try await manager.open(config)
        await manager.close(session.id)
        let known = try #require(session.config.recognition?.known)
        #expect(known != .withoutTLS)
        let value = try await selectOne(session.config)
        #expect(value != nil && value != .null)
    }

    @Test("SQL drivers refuse a profile host the certificate does not list", arguments: [DriverID.postgres, .mysql])
    func wrongHostRefused(driver: DriverID) async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        let port = driver == .mysql ? 3306 : 5432
        let message = await failure(profile(driver, host: "\(driver.rawValue)-alias", port: port, caCertPath: caPath))
        let text = try #require(message)
        #expect(text.contains("does not name “\(driver.rawValue)-alias”"), "\(text)")
    }

    @Test("SQL drivers refuse a server whose CA is not trusted", arguments: [DriverID.postgres, .mysql])
    func untrustedCARefused(driver: DriverID) async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        let port = driver == .mysql ? 3306 : 5432
        let message = await failure(profile(driver, host: driver.rawValue, port: port, caCertPath: nil))
        let text = try #require(message)
        #expect(text.contains("CERTIFICATE_VERIFY_FAILED"))
    }

    /// Redis is a key-value driver with no ConnectionManager, so this opens
    /// the tunnel and swaps the endpoint the way the workspace does. A
    /// failure to open the tunnel is thrown from here; the result is the
    /// outcome of connecting through it.
    private func redisPing(host: String, caCertPath: String?) async throws -> Result<Bool, any Error> {
        let tunnel = try await SSHTunnel.open(
            ssh, targetHost: host, targetPort: 6379, knownHosts: KnownHostsStore(fileURL: knownHostsFile)
        )
        defer { Task { await tunnel.close() } }
        let config = ConnectionConfig(
            driver: .redis, name: "valkey", host: host, port: 6379,
            tlsMode: .verifyFull, caCertPath: caCertPath, ssh: ssh
        ).replacingEndpoint(host: "127.0.0.1", port: tunnel.localPort, socketPath: tunnel.localSocketPath)
        do {
            let connection = try await RedisDriver().connect(config)
            defer { Task { await connection.close() } }
            return .success(await connection.ping())
        } catch {
            return .failure(error)
        }
    }

    @Test("Redis connects when the certificate names the profile's host")
    func redisVerifiedByProfileHost() async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        #expect(try await redisPing(host: "valkey", caCertPath: caPath).get())
    }

    /// valkey-swift 1.4.0 retries a failed handshake in the background and
    /// does not report its error, so the driver makes one of its own to say
    /// what is wrong.
    @Test("Redis refuses a profile host the certificate does not list, and an untrusted CA")
    func redisRefusals() async throws {
        defer { try? FileManager.default.removeItem(at: knownHostsFile) }
        #expect(try await redisPing(host: "valkey", caCertPath: caPath).get())
        for (host, ca, reason) in [
            ("valkey-alias", caPath, "Couldn't find valkey-alias in certificate"), ("valkey", nil, "CERTIFICATE_VERIFY_FAILED"),
        ] as [(String, String?, String)] {
            switch try await redisPing(host: host, caCertPath: ca) {
            case .success:
                Issue.record("\(host) with CA \(ca ?? "none") connected")
            case .failure(let error):
                #expect(error.localizedDescription.contains(reason), "\(error.localizedDescription)")
            }
        }
    }
}

extension TestServer {
    /// The bastion of Tests/docker/tls-tunnel/compose.yml, `HOST:PORT:USER:PASSWORD`.
    static let tlsTunnelSSH = fromEnv("BERRYDB_TEST_TLS_SSH")
    /// The CA file make-certs.sh wrote for that compose project.
    static let tlsTunnelCA = ProcessInfo.processInfo.environment["BERRYDB_TEST_TLS_CA"]
}
