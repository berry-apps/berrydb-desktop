import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The connection plans are made on, as a PostgreSQL server from
/// `BERRYDB_TEST_POSTGRES` lists it.
@Suite("Postgres plan connection", .enabled(if: TestServer.postgres != nil))
struct PostgresPlanConnectionTests {
    @Test func planConnectionIsListedWithPlanLabel() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: "plans", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let router = PlanRouter()
        var failure: (any Error)?
        do {
            let steps = try QueryService.planSteps(for: "SELECT * FROM pg_class", on: session)
            let plan = try await router.capture(steps, on: session)
            #expect(!plan.rows.isEmpty)

            let own = await OwnServerSessions.shared.roles(sessionID: session.id, profileID: nil)
            let planning = try #require(own.first { $0.value == .plan }?.key)
            var listed: [[BerryValue]] = []
            let sql = "SELECT pid, application_name FROM pg_stat_activity WHERE application_name = 'BerryDB plan (read-only)'"
            for try await event in session.connection.execute(sql) {
                if case .rows(let batch) = event { listed += batch }
            }
            #expect(listed.contains { $0.first?.displayString == planning.text })
        } catch {
            failure = error
        }
        await router.closeAll()
        await manager.close(session.id)
        if let failure { throw failure }
    }
}
