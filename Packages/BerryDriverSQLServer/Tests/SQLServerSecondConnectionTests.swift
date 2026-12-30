import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Whether a second connection answers while the first one waits for a long
/// statement, on a real SQL Server from `BERRYDB_TEST_SQLSERVER`. The app's
/// plans and its session list depend on it. DB-Library blocks the thread that
/// sent a statement until the server answers, and it shares some state between
/// the connections of a process.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server second connection", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerSecondConnectionTests {
    /// Opens the second connection while the first waits.
    @Test func openSecondWhileFirstBlocks() async throws {
        try await whileAStatementBlocks {
            let second = try await SQLServerRepro.connect()
            let plan = try await Self.showPlan(on: second)
            await second.close()
            return plan
        }
    }

    /// Opens the second connection while the first is idle.
    @Test func useSecondOpenedEarlyWhileFirstBlocks() async throws {
        let second = try await SQLServerRepro.connect()
        try await whileAStatementBlocks { try await Self.showPlan(on: second) }
        await second.close()
    }

    /// Several connections open at once while the first waits.
    @Test func openSeveralWhileFirstBlocks() async throws {
        try await whileAStatementBlocks {
            try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        let connection = try await SQLServerRepro.connect()
                        let plan = try await Self.showPlan(on: connection)
                        await connection.close()
                        return plan
                    }
                }
                var plan = ""
                for try await next in group { plan = next }
                return plan
            }
        }
    }

    /// Runs `body` a second after a connection began to wait for fifteen, and
    /// expects its plan before that wait is over. Both times are read here:
    /// how long the wait took by this clock is not checked, because the server
    /// measures it with its own. Observed with SQL Server 2022 in a virtual
    /// machine whose clock was being set forward: five seconds were over after
    /// 3.5 to 4.0. Four connections can take more than four seconds on a
    /// machine with much to do. A wait that ends before `body` starts still
    /// fails.
    private func whileAStatementBlocks(
        _ body: @escaping @Sendable () async throws -> String
    ) async throws {
        let first = try await SQLServerRepro.connect()
        let clock = ContinuousClock()
        let started = clock.now
        let blocking = Task { () -> Duration in
            _ = try await SQLServerRepro.run(first, "WAITFOR DELAY '00:00:15'")
            return clock.now - started
        }
        try await Task.sleep(for: .seconds(1))

        let outcome = try await within(.seconds(60)) {
            let plan = try await body()
            return (plan, clock.now - started)
        }
        let firstFinished = try await blocking.value
        await first.close()
        #expect(outcome.0.contains("ShowPlanXML"))
        #expect(outcome.1 < firstFinished)
    }

    /// `SET SHOWPLAN_XML` must be alone in its batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql).
    private static func showPlan(on connection: SQLServerConnection) async throws -> String {
        let steps = try SQLServerDialect().planSteps(for: PlanRequest(statement: "SELECT 1", kind: .estimated))
        let plan = try await connection.capturePlan(steps, in: nil)
        return plan.rows.first?.first.map(SQLServerRepro.text(of:)) ?? ""
    }
}
