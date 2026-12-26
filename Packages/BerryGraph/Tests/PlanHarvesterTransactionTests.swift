@testable import BerryCore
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
/// https://www.postgresql.org/docs/current/sql-commit.html). A probe never
/// runs on the user's connection, so their row is committed: with a
/// transaction the policy knows of no probe is sent, and with one it does not
/// know of the probe fails on a connection of its own.
@Suite("Plan harvester inside a user transaction")
struct PlanHarvesterTransactionTests {
    @Test(.enabled(if: TestServer.postgres != nil))
    func failedProbeDoesNotAbortUserTransaction() async throws {
        try await Self.withTable { table, session, router in
            _ = try await Self.rows("BEGIN", on: session)
            _ = try await Self.rows("INSERT INTO \(table) VALUES (1)", on: session)

            let result = await Self.probeMissingTable(on: session, through: router)
            #expect(result.skipped == .sessionHoldsHiddenState)

            #expect(try await Self.rows("SELECT 1 AS one", on: session).first?.first?.displayString == "1")
            _ = try await Self.rows("COMMIT", on: session)
            #expect(try await Self.rows("SELECT count(*) FROM \(table)", on: session).first?.first?.displayString == "1")
        }
    }

    /// Sent to the connection directly, so nothing is recorded of the
    /// transaction, as after a batch that failed behind its BEGIN.
    @Test(.enabled(if: TestServer.postgres != nil))
    func failedProbeDoesNotAbortATransactionTheTrackerMissed() async throws {
        try await Self.withTable { table, session, router in
            _ = try await Self.direct("BEGIN", on: session)
            _ = try await Self.direct("INSERT INTO \(table) VALUES (1)", on: session)
            #expect(!SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

            let result = await Self.probeMissingTable(on: session, through: router)
            // The probe was sent and refused, which ends nothing.
            #expect(result.skipped == nil)
            #expect(await router.readOnly.cachedSessionCount == 1)

            #expect(try await Self.direct("SELECT 1 AS one", on: session).first?.first?.displayString == "1")
            _ = try await Self.direct("COMMIT", on: session)
            #expect(try await Self.direct("SELECT count(*) FROM \(table)", on: session).first?.first?.displayString == "1")
        }
    }

    /// Runs `body` with an empty table, a session of a saved profile and a
    /// router for its plans, and removes them afterwards.
    private static func withTable(_ body: (String, Session, PlanRouter) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let table = "berry_repro_\(UUID().uuidString.prefix(8).lowercased())"
        let manager = ConnectionManager()
        let router = PlanRouter()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: "probe", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ), profileID: UUID())
        // Dropped before returning: a deferred Task would not run before the
        // test process exits.
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table) (id integer)", on: session)
            try await body(table, session, router)
        } catch {
            failure = error
        }
        await router.closeAll()
        _ = try? await rows("ROLLBACK", on: session)
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: session)
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    private static func probeMissingTable(on session: Session, through router: PlanRouter) async -> PlanHarvestResult {
        await PlanHarvester.analyze(
            statements: ["SELECT * FROM berry_missing_table"], session: session, through: router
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
    }

    /// Runs through `QueryService`, the path that tells the tracker a
    /// transaction was opened or closed.
    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        try await collect(QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false))
    }

    /// Past the tracker.
    private static func direct(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        try await collect(session.connection.execute(sql))
    }

    private static func collect(_ events: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var result: [[BerryValue]] = []
        for try await event in events {
            if case let .rows(batch) = event { result += batch }
        }
        return result
    }
}
