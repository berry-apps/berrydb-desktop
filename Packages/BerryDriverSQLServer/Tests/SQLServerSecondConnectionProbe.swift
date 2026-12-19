import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// Runs only when `BERRYDB_TEST_SQLSERVER_HANG_PROBE=1` is set as well as
/// `BERRYDB_TEST_SQLSERVER`. The comment on
/// `SQLServerConnection.cancelCurrentQuery` records a process-wide deadlock
/// when a second `DBPROCESS` was opened while the first was blocked in a
/// long statement, so these tests may hang the whole test process. A full
/// run (`scripts/test-docker.sh`) unsets the variable; each test runs on its
/// own, one `swift test --filter` per test, under a short timeout.
///
/// The gate reads only the environment, with no `TestServer` in the trait:
/// `scripts/test-test-docker.sh` requires every suite whose trait reads a
/// test server to run in a full run, and this one must not.
enum SQLServerHangProbeGate {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["BERRYDB_TEST_SQLSERVER_HANG_PROBE"] == "1"
    }
}

/// Whether a second connection can show a plan while the first connection
/// runs a statement. Each test asserts that it can: the second connection
/// opens and its three batches finish while the first is still blocked. A
/// hang, the outcome the driver comment describes, fails the test with
/// `DeadlinePassed` after 60 seconds, or ends the run at its timeout when
/// the hang also holds the threads the deadline needs.
@Suite("SQL Server second connection while the first blocks", .serialized, .enabled(if: SQLServerHangProbeGate.isEnabled))
struct SQLServerSecondConnectionProbe {
    /// Five seconds: long enough for the second connection to open and run
    /// three short batches while the first is still waiting.
    static let block = "WAITFOR DELAY '00:00:05'"

    /// The second connection is opened while the first is blocked, the case
    /// the driver comment describes.
    @Test func openSecondWhileFirstBlocks() async throws {
        let first = try await SQLServerRepro.connect()
        let clock = ContinuousClock()
        let started = clock.now
        let blocking = Task { () -> Duration in
            _ = try await SQLServerRepro.run(first, Self.block)
            return clock.now - started
        }
        // Gives the first connection time to send its statement and block.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let outcome = try await within(.seconds(60)) {
            let second = try await SQLServerRepro.connect()
            let opened = clock.now - started
            print("SQLServerSecondConnectionProbe openSecondWhileFirstBlocks: second connection opened after \(opened)")
            let plan = try await Self.showPlan(on: second)
            await second.close()
            return (plan, clock.now - started)
        }
        let firstFinished = try await blocking.value
        await first.close()
        print("SQLServerSecondConnectionProbe openSecondWhileFirstBlocks: second finished after \(outcome.1), first after \(firstFinished), plan \(outcome.0.prefix(120))")
        #expect(outcome.0.contains("ShowPlanXML"))
        #expect(outcome.1 < firstFinished)
    }

    /// The second connection is opened while the first is idle, as
    /// `MetadataConnections` opens its connection, and used while the first
    /// is blocked.
    @Test func useSecondOpenedEarlyWhileFirstBlocks() async throws {
        let first = try await SQLServerRepro.connect()
        let second = try await SQLServerRepro.connect()
        let clock = ContinuousClock()
        let started = clock.now
        let blocking = Task { () -> Duration in
            _ = try await SQLServerRepro.run(first, Self.block)
            return clock.now - started
        }
        // Gives the first connection time to send its statement and block.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        let outcome = try await within(.seconds(60)) {
            let plan = try await Self.showPlan(on: second)
            return (plan, clock.now - started)
        }
        let firstFinished = try await blocking.value
        await second.close()
        await first.close()
        print("SQLServerSecondConnectionProbe useSecondOpenedEarlyWhileFirstBlocks: second finished after \(outcome.1), first after \(firstFinished), plan \(outcome.0.prefix(120))")
        #expect(outcome.0.contains("ShowPlanXML"))
        #expect(outcome.1 < firstFinished)
    }

    /// `SET SHOWPLAN_XML` must be alone in its batch
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/set-showplan-xml-transact-sql),
    /// so the three statements go as three batches. Returns the plan text.
    private static func showPlan(on connection: SQLServerConnection) async throws -> String {
        _ = try await SQLServerRepro.run(connection, "SET SHOWPLAN_XML ON")
        let plan = try await SQLServerRepro.run(connection, "SELECT 1")
        _ = try await SQLServerRepro.run(connection, "SET SHOWPLAN_XML OFF")
        return plan.rows.first?.first.map(SQLServerRepro.text(of:)) ?? ""
    }
}
