import BerryDriverKit
import Testing

/// Which TLS modes a connection is made with, and what each one promises.
@Suite("TLS choice")
struct TLSChoiceTests {
    private static let needingAFile: [DriverID] = [
        .postgres, .mysql, .mongodb, .elasticsearch, .qdrant, .dynamodb, .sqlserver,
    ]

    private func config(_ driver: DriverID, _ mode: TLSMode, caCertPath: String? = nil) -> ConnectionConfig {
        ConnectionConfig(driver: driver, name: "db", host: "db.example.test", tlsMode: mode, caCertPath: caCertPath)
    }

    @Test("Verify CA without a CA file is refused and says what to choose", arguments: needingAFile)
    func verifyCANeedsAFile(driver: DriverID) throws {
        for path in [nil, ""] as [String?] {
            let refused = config(driver, .verifyCA, caCertPath: path)
            let error = try #require(throws: DriverError.self) { try refused.checkTLSChoice() }
            #expect(error.localizedDescription.contains("Verify certificate"))
        }
        try config(driver, .verifyCA, caCertPath: "/certs/ca.pem").checkTLSChoice()
    }

    @Test("Every other mode works without a CA file", arguments: needingAFile)
    func otherModesNeedNoFile(driver: DriverID) throws {
        for mode in TLSMode.allCases where mode != .verifyCA {
            try config(driver, mode).checkTLSChoice()
        }
    }

    /// Redis checks the name in every mode, SQLite has no network, and the
    /// address of a libSQL database decides about TLS.
    @Test("A driver that does not depend on the file needs none", arguments: [DriverID.redis, .sqlite, .libsql])
    func noFileNeeded(driver: DriverID) throws {
        try config(driver, .verifyCA).checkTLSChoice()
    }

    @Test("A mode that is not known is refused, also in every copy")
    func unknownModeIsRefused() throws {
        var unknown = config(.postgres, .verifyFull)
        unknown.hasUnknownTLSMode = true
        let copies = [
            unknown, unknown.withDatabase("other"), unknown.withApplicationName("BerryDB monitor"),
            unknown.replacingEndpoint(host: "127.0.0.1", port: 6000),
        ]
        for copy in copies {
            let error = try #require(throws: DriverError.self) { try copy.checkTLSChoice() }
            #expect(error.localizedDescription.contains("does not know the TLS mode"))
        }
    }

    @Test("Only three drivers sign in to a server whose certificate is not checked", arguments: [TLSMode.prefer, .require])
    func uncheckedServers(mode: TLSMode) {
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            #expect(!mode.checksServer(on: driver))
            #expect(TLSMode.verifyFull.checksServer(on: driver))
        }
        for driver in [DriverID.mongodb, .redis, .elasticsearch, .qdrant, .dynamodb, .libsql] {
            #expect(mode.checksServer(on: driver))
            #expect(!TLSMode.disable.checksServer(on: driver))
        }
    }

    @Test("This Mac is known by its names and addresses")
    func thisMac() {
        for host in ["localhost", "LOCALHOST", "127.0.0.1", "127.8.9.10", "::1"] {
            #expect(ConnectionConfig.isThisMac(host), "\(host)")
        }
        for host in ["", "db.example.test", "localhost.example.test", "127.example.test", "128.0.0.1", "10.0.0.127", "::2"] {
            #expect(!ConnectionConfig.isThisMac(host), "\(host)")
        }
    }
}
