import Testing

@testable import BerryDriverKit

@Suite("ConnectionConfig TLS server name")
struct ConnectionConfigTLSServerNameTests {
    private let profile = ConnectionConfig(
        driver: .postgres, name: "pg", host: "db.example.test", port: 5432,
        username: "app", password: "secret", database: "appdb",
        tlsMode: .verifyFull, caCertPath: "/certs/ca.pem"
    )

    @Test("A direct connection has no separate TLS server name")
    func directHasNone() {
        #expect(profile.tlsServerName == nil)
        #expect(profile.certificateHostName == "db.example.test")
    }

    @Test("The endpoint swap of an SSH tunnel keeps the profile's host as the TLS server name")
    func tunnelKeepsProfileHost() {
        let tunneled = profile.replacingEndpoint(host: "127.0.0.1", port: 6000)
        #expect(tunneled.host == "127.0.0.1")
        #expect(tunneled.tlsServerName == "db.example.test")
        #expect(tunneled.certificateHostName == "db.example.test")
    }

    @Test("A second endpoint swap keeps the first profile host, not the previous tunnel address")
    func secondSwapKeepsProfileHost() {
        let twice = profile.replacingEndpoint(host: "127.0.0.1", port: 6000)
            .replacingEndpoint(host: "127.0.0.1", port: 6001)
        #expect(twice.tlsServerName == "db.example.test")
    }

    @Test("A profile without a host gives the tunneled copy no TLS server name")
    func emptyHostIsNoName() {
        let noHost = ConnectionConfig(driver: .postgres, name: "pg", host: "")
        #expect(noHost.replacingEndpoint(host: "127.0.0.1", port: 6000).tlsServerName == nil)
    }

    @Test("The endpoint swap of an SSH tunnel keeps the profile's port as the tunnel target port")
    func tunnelKeepsProfilePort() {
        #expect(profile.tunnelTargetPort == nil)
        let tunneled = profile.replacingEndpoint(host: "127.0.0.1", port: 6000)
        #expect(tunneled.port == 6000)
        #expect(tunneled.tunnelTargetPort == 5432)
        let twice = tunneled.replacingEndpoint(host: "127.0.0.1", port: 6001)
        #expect(twice.tunnelTargetPort == 5432)
        #expect(tunneled.withApplicationName("BerryDB").tunnelTargetPort == 5432)
        #expect(tunneled.withDatabase("other").tunnelTargetPort == 5432)
    }

    @Test("A profile without a port gives the tunneled copy no tunnel target port")
    func noPortIsNoTargetPort() {
        let noPort = ConnectionConfig(driver: .dynamodb, name: "ddb", host: "db.example.test")
        #expect(noPort.replacingEndpoint(host: "127.0.0.1", port: 6000).tunnelTargetPort == nil)
    }

    @Test("Setting the application name keeps the TLS server name")
    func applicationNameKeepsIt() {
        let named = profile.replacingEndpoint(host: "127.0.0.1", port: 6000).withApplicationName("BerryDB")
        #expect(named.tlsServerName == "db.example.test")
        #expect(named.throughSSHTunnel)
    }

    @Test("Switching the database keeps every other setting, TLS and tunnel included")
    func databaseSwitchKeepsEverything() {
        let tunneled = profile.replacingEndpoint(host: "127.0.0.1", port: 6000).withApplicationName("BerryDB")
        let switched = tunneled.withDatabase("other")
        #expect(switched.database == "other")
        #expect(switched.host == "127.0.0.1")
        #expect(switched.port == 6000)
        #expect(switched.username == "app")
        #expect(switched.password == "secret")
        #expect(switched.tlsMode == .verifyFull)
        #expect(switched.caCertPath == "/certs/ca.pem")
        #expect(switched.applicationName == "BerryDB")
        #expect(switched.throughSSHTunnel)
        #expect(switched.tlsServerName == "db.example.test")
    }

    @Suite("Server name for NIOSSL-based drivers")
    struct SNIName {
        private func config(host: String, tls: TLSMode, tunneled: Bool) -> ConnectionConfig {
            let direct = ConnectionConfig(driver: .postgres, name: "pg", host: host, port: 5432, tlsMode: tls)
            return tunneled ? direct.replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s") : direct
        }

        /// Over the tunnel's TCP port SwiftNIO SSL would accept a certificate
        /// for 127.0.0.1 whatever the name, so a config without the socket
        /// must not reach a driver that checks the name.
        @Test("Checking the name through a tunnel without its socket fails")
        func tunneledWithoutSocketFails() throws {
            let profile = ConnectionConfig(driver: .postgres, name: "pg", host: "db.example.test", port: 5432, tlsMode: .verifyFull)
            let withoutSocket = profile.replacingEndpoint(host: "127.0.0.1", port: 6000)
            #expect(throws: DriverError.self) { try withoutSocket.sniServerName(checksHostName: true) }
            #expect(try withoutSocket.sniServerName(checksHostName: false) == "db.example.test")
        }

        @Test("Through a tunnel the profile's DNS name is sent and verified")
        func tunneledDNSName() throws {
            let tunneled = config(host: "db.example.test", tls: .verifyFull, tunneled: true)
            #expect(try tunneled.sniServerName(checksHostName: true) == "db.example.test")
        }

        @Test("A direct DNS host is its own server name")
        func directDNSName() throws {
            let direct = config(host: "db.example.test", tls: .require, tunneled: false)
            #expect(try direct.sniServerName(checksHostName: false) == "db.example.test")
        }

        @Test("An IP host sends no server name when nothing ties the name to the tunnel address")
        func ipWithoutNameCheck() throws {
            #expect(try config(host: "10.0.0.5", tls: .verifyFull, tunneled: false).sniServerName(checksHostName: true) == nil)
            #expect(try config(host: "10.0.0.5", tls: .verifyCA, tunneled: true).sniServerName(checksHostName: false) == nil)
            #expect(try config(host: "fd00::5", tls: .require, tunneled: true).sniServerName(checksHostName: false) == nil)
        }

        @Test("Checking the name of an IP host through a tunnel fails instead of checking 127.0.0.1")
        func tunneledIPWithNameCheckFails() {
            let tunneled = config(host: "10.0.0.5", tls: .verifyFull, tunneled: true)
            #expect(throws: DriverError.self) { try tunneled.sniServerName(checksHostName: true) }
        }

        /// Redis checks the host name in every TLS mode, so the message
        /// must not name a mode the profile may not have chosen.
        @Test("The failure names no TLS mode")
        func failureNamesNoMode() throws {
            let tunneled = config(host: "10.0.0.5", tls: .require, tunneled: true)
            let error = try #require(throws: DriverError.self) { try tunneled.sniServerName(checksHostName: true) }
            guard case .connectionFailed(let message) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(message.hasPrefix("TLS through an SSH tunnel needs the server's DNS name"))
        }
    }
}

@Suite("ConnectionConfig tunnel socket")
struct ConnectionConfigTunnelSocketTests {
    @Test("The tunnel's socket path travels with every copy of a tunneled config")
    func socketPathIsKept() {
        let profile = ConnectionConfig(driver: .postgres, name: "pg", host: "db.example.test", port: 5432, tlsMode: .verifyFull)
        #expect(profile.tunnelSocketPath == nil)
        let tunneled = profile.replacingEndpoint(host: "127.0.0.1", port: 6000, socketPath: "/tmp/bt/s")
        #expect(tunneled.tunnelSocketPath == "/tmp/bt/s")
        #expect(tunneled.withDatabase("other").tunnelSocketPath == "/tmp/bt/s")
        #expect(tunneled.withApplicationName("BerryDB").tunnelSocketPath == "/tmp/bt/s")
    }
}
