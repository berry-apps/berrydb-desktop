import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import Foundation
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// The connection that looks at what a saved profile's user may do, opened
/// from the MCP settings.
@Suite("Privilege check connection")
struct PrivilegeCheckConnectionTests {
    /// Named as what it is, so an administrator does not take it for the
    /// connection the user works on.
    @Test func theCheckIsNotOpenedAsTheMainConnection() async throws {
        let profile = ConnectionProfile(
            driverID: "postgres", name: "privilege-check-\(UUID().uuidString)", host: "db.example.com", username: "app"
        )
        let manager = ConnectionManager(ownSessions: OwnServerSessions(), driverType: { _ in CheckedDriver.self })

        let findings = try await MCPProjectsSettingsModel.livePrivilegeChecker(profile, manager: manager)

        #expect(findings == [])
        #expect(CheckedDriver.names(of: profile.name) == ["BerryDB privilege check"])
    }
}

/// Answers the check as a server with nothing to report does, and keeps the
/// name each connection was opened under.
private struct CheckedDriver: DatabaseDriver {
    static let id = DriverID.postgres
    static let displayName = "Checked"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = TestSQLDialect()
    private static let opened = Mutex<[String: [String?]]>([:])
    init() {}

    static func names(of config: String) -> [String?] { opened.withLock { $0[config] ?? [] } }

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        Self.opened.withLock { $0[config.name, default: []].append(config.applicationName) }
        return RecordedConnection(matching: .contains, replies: [
            .rows("superuser", columns: ["string_agg"], rows: [[.null]])
        ])
    }
}
