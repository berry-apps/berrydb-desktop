import BerryCore
import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

/// The plan harvester on a real SQL Server from `BERRYDB_TEST_SQLSERVER`.
///
/// `SQLServerDialect.explainPrefix(analyze:)` is `SET SHOWPLAN_XML ON;`
/// followed by a `--` comment line, so a one-line statement sent after it is
/// commented out and the session is left with SHOWPLAN_XML on. With that
/// option on, SQL Server returns the plan of each later statement and does
/// not run it
/// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql).
/// Observed on SQL Server 2022 while the driver still reported EXPLAIN: after
/// one harvest, the next `SELECT` on the same connection came back as a
/// single XML Showplan column and the next `INSERT` wrote no row. The driver
/// now reports no EXPLAIN, so the harvest must send nothing, even when the
/// probe policy would allow a probe, and the user's statements run.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Plan harvester on SQL Server", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerPlanHarvesterTests {
    @Test func harvestSendsNoProbeAndLaterStatementsRun() async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let config = ConnectionConfig(
            driver: .sqlserver, name: "harvest", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config, profileID: UUID())
        let observer = try await manager.open(config)
        let table = "berry_probe_\(String(UUID().uuidString.prefix(8)).lowercased())"
        // Held until the sessions are closed: a deferred Task would not run
        // before the test process exits.
        var failure: (any Error)?
        do {
            _ = try await Self.result("CREATE TABLE \(table) (id INT)", on: observer)
            #expect(!session.capabilities.explain)

            let harvest = await PlanHarvester.analyze(statements: ["SELECT 1 AS x"], session: session) { .run }
            #expect(harvest.skipped == .planUnsupported)
            #expect(harvest.insights.isEmpty)

            let next = try await Self.result("SELECT 1 AS x", on: session)
            #expect(next.columns == ["x"])
            #expect(next.rows == [[.int(1)]])

            _ = try await Self.result("INSERT INTO \(table) (id) VALUES (1)", on: session)
            let count = try await Self.result("SELECT COUNT(*) FROM \(table)", on: observer).rows
            #expect(count == [[.int(1)]])
        } catch {
            failure = error
        }
        // Turns the option off in case a regression left it on, so a failed
        // run does not depend on closing the session to clear it.
        _ = try? await Self.result("SET SHOWPLAN_XML OFF", on: session)
        _ = try? await Self.result("DROP TABLE IF EXISTS \(table)", on: observer)
        await manager.close(session.id)
        await manager.close(observer.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        SessionStateTracker.shared.forget(sessionID: observer.id)
        if let failure { throw failure }
    }

    private static func result(_ sql: String, on session: Session) async throws -> (columns: [String], rows: [[BerryValue]]) {
        var columns: [String] = []
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            switch event {
            case .columns(let metas): columns = metas.map(\.name)
            case .rows(let batch): rows += batch
            case .complete: break
            }
        }
        return (columns, rows)
    }
}
