import BerryDataSourceKit
import BerryDriverBootstrap
import BerryDriverKit
import BerryKeyValueKit
import Testing

/// The rule in `ConnectionConfig.tlsRefusal` counts for every driver the app
/// registers, and before anything is dialed: the host names no server.
@Suite("TLS choice at every driver")
struct DriverTLSChoiceTests {
    private typealias Connect = (ConnectionConfig) async throws -> Void

    private func drivers() -> [DriverID: Connect] {
        var connects: [DriverID: Connect] = [:]
        let registrar = BerryDriverRegistrar(
            registerSQL: { driver in connects[driver.id] = { _ = try await driver.init().connect($0) } },
            registerDataSource: { driver in connects[driver.id] = { _ = try await driver.init().connect($0) } },
            registerKeyValue: { driver in connects[driver.id] = { _ = try await driver.init().connect($0) } }
        )
        BerryDriverBootstrap.registerAll(using: registrar)
        return connects
    }

    private func refusal(of connect: Connect, _ config: ConnectionConfig) async -> String? {
        do {
            try await connect(config)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    @Test func aRefusedChoiceReachesNoServer() async throws {
        var refused = 0
        for (driver, connect) in drivers() {
            for mode in [TLSMode.verifyCA, nil] {
                guard let expected = ConnectionConfig.tlsRefusal(driver: driver, mode: mode, caCertPath: nil) else { continue }
                var config = ConnectionConfig(
                    driver: driver, name: "db", host: "tls-choice.invalid", username: "app", password: "secret",
                    tlsMode: mode ?? .verifyFull
                )
                config.hasUnknownTLSMode = mode == nil
                let message = try #require(await refusal(of: connect, config))
                #expect(message.contains(expected), "\(driver.rawValue): \(message)")
                refused += 1
            }
        }
        // Seven drivers refuse both, Redis only the unknown mode.
        #expect(refused == 15)
    }
}
