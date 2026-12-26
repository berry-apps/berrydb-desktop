import Testing

@testable import BerryDriverKit

@Suite("ConnectionConfig CA certificate path")
struct ConnectionConfigCATests {
    @Test("An empty CA path means no custom CA, so verification uses the system roots")
    func emptyPathIsNoCA() {
        let config = ConnectionConfig(driver: .postgres, name: "pg", tlsMode: .verifyFull, caCertPath: "")
        #expect(config.caCertPath == nil)
    }

    @Test("A CA path survives the endpoint swap of an SSH tunnel")
    func pathKept() {
        let config = ConnectionConfig(driver: .postgres, name: "pg", tlsMode: .verifyFull, caCertPath: "/certs/ca.pem")
        #expect(config.replacingEndpoint(host: "127.0.0.1", port: 6000).caCertPath == "/certs/ca.pem")
    }
}
