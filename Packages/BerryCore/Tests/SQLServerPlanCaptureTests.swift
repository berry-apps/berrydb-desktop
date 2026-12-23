import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Plans of a real SQL Server from `BERRYDB_TEST_SQLSERVER`, asked for the
/// way the app does, and what they leave of the session.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server query plans", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerPlanCaptureTests {
    private func withSession(_ body: (Session) async throws -> Void) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .sqlserver, name: "plans", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        var failure: (any Error)?
        do { try await body(session) } catch { failure = error }
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func plan(_ sql: String, on session: Session) async throws -> String {
        let plan = try await QueryService.capturePlan(QueryService.planSteps(for: sql, on: session), on: session)
        guard case .text(let xml)? = plan.rows.first?.first else { return "" }
        return xml
    }

    /// After `USE` the plan is of the table in the database it chose.
    @Test func aPlanIsMadeInTheCurrentDatabase() async throws {
        try await withSession { session in
            try await rows("USE msdb", on: session)

            let xml = try await plan("SELECT * FROM dbo.sysjobs", on: session)

            #expect(xml.contains("Database=\"[msdb]\""))
            #expect(try await rows("SELECT 42 AS answer", on: session) == [[.int(42)]])
        }
    }

    @Test func aSessionThatHoldsSomethingIsRefusedAndKeepsIt() async throws {
        try await withSession { session in
            try await rows("CREATE TABLE #held (id INT)", on: session)
            await #expect(throws: PlanRefusedOnSessionState.sessionLocalState) {
                try await plan("SELECT * FROM #held", on: session)
            }
            #expect(try await rows("SELECT * FROM #held", on: session).isEmpty)
        }
        try await withSession { session in
            try await rows("BEGIN TRAN", on: session)
            await #expect(throws: PlanRefusedOnSessionState.openTransaction) { try await plan("SELECT 1", on: session) }
            #expect(try await rows("SELECT @@TRANCOUNT", on: session) == [[.int(1)]])

            try await rows("ROLLBACK", on: session)
            #expect(try await plan("SELECT 1", on: session).hasPrefix("<ShowPlanXML"))
        }
        try await withSession { session in
            try await rows("SET IMPLICIT_TRANSACTIONS ON", on: session)
            await #expect(throws: PlanRefusedOnSessionState.implicitTransactions) {
                try await plan("SELECT 1", on: session)
            }
        }
    }

    /// Statements sent at the same time get their rows, not a plan.
    @Test func statementsAroundAPlanStillRun() async throws {
        try await withSession { session in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for number in 0..<20 {
                    group.addTask {
                        if number.isMultiple(of: 3) {
                            let xml = try await plan("SELECT * FROM sys.objects", on: session)
                            #expect(xml.hasPrefix("<ShowPlanXML"))
                        } else {
                            let answer = try await rows("SELECT \(number) AS n", on: session)
                            #expect(answer == [[.int(Int64(number))]])
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
    }
}
