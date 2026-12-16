import BerryDriverKit
import NIOSSL
import Testing

@testable import BerryDriverRedis

/// TLS settings valkey-swift gets: through an SSH tunnel the driver dials
/// 127.0.0.1, and the certificate names the profile's host.
@Suite("Redis TLS settings")
struct RedisTLSSettingsTests {
    private func tunneled(host: String, tls: TLSMode, caCertPath: String? = nil) -> ConnectionConfig {
        ConnectionConfig(driver: .redis, name: "redis", host: host, port: 6379, tlsMode: tls, caCertPath: caCertPath)
            .replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
    }

    @Test("Without TLS there are no settings")
    func disable() throws {
        #expect(try RedisConnection.tlsSettings(for: tunneled(host: "cache.example.test", tls: .disable)) == nil)
    }

    @Test("Through a tunnel every TLS mode names the profile's host", arguments: [TLSMode.prefer, .require, .verifyCA, .verifyFull])
    func tunneledUsesProfileHost(mode: TLSMode) throws {
        let settings = try #require(try RedisConnection.tlsSettings(for: tunneled(host: "cache.example.test", tls: mode)))
        #expect(settings.serverName == "cache.example.test")
        #expect(settings.configuration.certificateVerification == .fullVerification)
    }

    @Test("A direct IP host sends no server name, which SwiftNIO SSL would refuse")
    func directIP() throws {
        let config = ConnectionConfig(driver: .redis, name: "redis", host: "10.0.0.5", tlsMode: .require)
        let settings = try #require(try RedisConnection.tlsSettings(for: config))
        #expect(settings.serverName == nil)
    }

    @Test("An IP host through a tunnel fails before dialing, since every TLS mode checks the name")
    func tunneledIPFails() {
        #expect(throws: DriverError.self) {
            try RedisConnection.tlsSettings(for: tunneled(host: "10.0.0.5", tls: .require))
        }
    }

    @Test("A verifying mode trusts the profile's CA file")
    func caFile() throws {
        let verifying = try #require(try RedisConnection.tlsSettings(for: tunneled(host: "cache.example.test", tls: .verifyFull, caCertPath: "/certs/ca.pem")))
        if case .file(let path)? = verifying.configuration.trustRoots {
            #expect(path == "/certs/ca.pem")
        } else {
            Issue.record("a CA path should set a .file trust root")
        }
    }
}
