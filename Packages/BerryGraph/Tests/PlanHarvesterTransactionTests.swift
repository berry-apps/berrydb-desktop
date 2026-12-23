import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

/// A plan probe for a statement that no longer plans, such as one on a table
/// dropped since it ran, fails on the server. On PostgreSQL an error inside a
/// transaction block puts it in an aborted state: later statements are
/// rejected and COMMIT rolls back
/// (https://www.postgresql.org/docs/current/tutorial-transactions.html,
/// https://www.postgresql.org/docs/current/sql-commit.html). With the policy
/// the harvest uses, no probe is sent while the user's transaction is open,
/// so the user's row is committed.
@Suite("Plan harvester inside a user transaction")
struct PlanHarvesterTransactionTests {
    @Test(.enabled(if: TestServer.postgres != nil))
    func failedProbeDoesNotAbortUserTransaction() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = TestServer.postgres!
        let table = "berry_repro_\(UUID().uuidString.prefix(8).lowercased())"
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: "probe", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ), profileID: UUID())
        // Dropped before returning: a deferred Task would not run before the
        // test process exits.
        var failure: (any Error)?
        do {
            try await Self.probeInsideTransaction(table: table, on: session)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("ROLLBACK", on: session)
        _ = try? await Self.rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    private static func probeInsideTransaction(table: String, on session: Session) async throws {
        _ = try await rows("CREATE TABLE \(table) (id integer)", on: session)
        _ = try await rows("BEGIN", on: session)
        _ = try await rows("INSERT INTO \(table) VALUES (1)", on: session)

        let result = await PlanHarvester.analyze(
            statements: ["SELECT * FROM berry_missing_table"], session: session
        ) {
            PlanProbePolicy.decide(ProbeInput(
                driver: session.config.driver,
                profileID: session.profileID,
                isProduction: session.isProduction,
                explainSupported: session.capabilities.explain,
                sessionState: SessionStateTracker.shared.state(for: session.id),
                manualTransactionActive: false
            ))
        }
        #expect(result.skipped == .sessionHoldsHiddenState)

        #expect(try await rows("SELECT 1 AS one", on: session).first?.first?.displayString == "1")
        _ = try await rows("COMMIT", on: session)
        #expect(try await rows("SELECT count(*) FROM \(table)", on: session).first?.first?.displayString == "1")
    }

    /// Runs through `QueryService`, the path that tells the tracker a
    /// transaction was opened or closed.
    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var result: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case let .rows(batch) = event { result += batch }
        }
        return result
    }
}
