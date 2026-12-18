import BerryCore
import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

/// Opens a `BerryCore` session on a real SQL Server from
/// `BERRYDB_TEST_SQLSERVER` (see Tests/docker/compose.yml); skipped when the
/// variable is unset. The type name contains `SQLServer` so that a
/// `--filter SQLServer` run selects it together with the driver's own suites.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers, the reason `SQLServerConformanceTests`
/// runs its tests one at a time.
@Suite("SQL Server session smoke", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerSessionSmokeTests {
    @Test func sessionOpensOnSQLServer() async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let manager = ConnectionManager()
        let session = try await manager.open(
            ConnectionConfig(
                driver: .sqlserver, name: "t", host: server.host, port: server.port,
                username: server.username, password: server.password, database: server.database
            ))
        var value: BerryValue?
        do {
            for try await event in session.connection.execute("SELECT 1") {
                if case let .rows(rows) = event { value = rows.first?.first }
            }
        } catch {
            await manager.close(session.id)
            throw error
        }
        await manager.close(session.id)

        #expect(session.dialect is SQLServerDialect)
        #expect(session.driverDisplayName == SQLServerDriver.displayName)
        #expect(value == .int(1))
    }
}
