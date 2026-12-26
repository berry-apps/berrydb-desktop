import BerryDriverKit
import Testing

@testable import BerryDriverMySQL

/// The server name MySQLNIO sends and checks: through an SSH tunnel the
/// driver dials 127.0.0.1, and the certificate names the profile's host.
@Suite("MySQL TLS server name")
struct MySQLTLSServerNameTests {
    private func tunneled(host: String, tls: TLSMode) -> ConnectionConfig {
        ConnectionConfig(driver: .mysql, name: "my", host: host, port: 3306, tlsMode: tls)
            .replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
    }

    @Test("Through a tunnel every TLS mode dials the tunnel and names the profile's host", arguments: [TLSMode.prefer, .require, .verifyCA, .verifyFull])
    func tunneledUsesProfileHost(mode: TLSMode) throws {
        let target = try MySQLDriverConnection.endpoint(for: tunneled(host: "db.example.test", tls: mode))
        #expect(target.host == "127.0.0.1")
        #expect(target.port == 6000)
        #expect(target.serverHostname == "db.example.test")
    }

    @Test("A direct DNS host is its own server name, and an IP host sends none")
    func direct() throws {
        let dns = ConnectionConfig(driver: .mysql, name: "my", host: "db.example.test", tlsMode: .verifyFull)
        #expect(try MySQLDriverConnection.endpoint(for: dns).serverHostname == "db.example.test")
        let ip = ConnectionConfig(driver: .mysql, name: "my", host: "10.0.0.5", tlsMode: .verifyFull)
        #expect(try MySQLDriverConnection.endpoint(for: ip).serverHostname == nil)
        #expect(try MySQLDriverConnection.endpoint(for: ip).port == 3306)
    }

    @Test("Verify certificate for an IP host through a tunnel fails before dialing")
    func tunneledIPVerifyFullFails() throws {
        #expect(throws: DriverError.self) {
            try MySQLDriverConnection.endpoint(for: tunneled(host: "10.0.0.5", tls: .verifyFull))
        }
        #expect(try MySQLDriverConnection.endpoint(for: tunneled(host: "10.0.0.5", tls: .verifyCA)).serverHostname == nil)
    }
}
