import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The connection plans are made on, on a real SQL Server from
/// `BERRYDB_TEST_SQLSERVER`.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server plan connection", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerPlanConnectionTests {
    private func withSession(_ body: (Session, PlanRouter) async throws -> Void) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .sqlserver, name: "plans", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let router = PlanRouter()
        var failure: (any Error)?
        do { try await body(session, router) } catch { failure = error }
        await router.closeAll()
        await manager.close(session.id)
        SessionStateTracker.shared.forget(sessionID: session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func plan(_ sql: String, on session: Session, through router: PlanRouter) async throws -> String {
        let plan = try await router.capture(QueryService.planSteps(for: sql, on: session), on: session)
        guard case .text(let xml)? = plan.rows.first?.first else { return "" }
        return xml
    }

    /// The server gives the plan up after five seconds, and the connection
    /// makes the next one.
    @Test func planCaptureFailsFastBehindUncommittedDDL() async throws {
        try await withSession { session, router in
            let table = "berry_blocked_\(UUID().uuidString.prefix(8))"
            let other = try await SQLServerDriver().connect(session.config)
            try await rows("CREATE TABLE \(table) (id INT)", on: other)
            try await rows("BEGIN TRANSACTION; ALTER TABLE \(table) ADD note INT", on: other)
            let clock = ContinuousClock()
            let began = clock.now

            await #expect(throws: PlanBlockedByLock.self) {
                try await within(.seconds(60)) { try await plan("SELECT * FROM \(table)", on: session, through: router) }
            }

            let waited = clock.now - began
            #expect(waited < .seconds(10))
            #expect(waited >= .seconds(4))
            #expect(await router.plain.cachedSessionCount == 1)
            try await rows("COMMIT", on: other)
            let xml = try await plan("SELECT note FROM \(table)", on: session, through: router)
            #expect(xml.contains("Table=\"[\(table)]\""))
            try await rows("DROP TABLE \(table)", on: other)
            await other.close()
        }
    }

    @Test func applicationNameShowsInSessions() async throws {
        try await withSession { session, router in
            _ = try await plan("SELECT 1", on: session, through: router)

            let own = await OwnServerSessions.shared.roles(sessionID: session.id, profileID: nil)
            let planning = try #require(own.first { $0.value == .plan }?.key)
            let names = try await rows(
                "SELECT program_name FROM sys.dm_exec_sessions WHERE session_id = \(planning.text)",
                on: session.connection
            )
            #expect(names == [[.text("BerryDB plan")]])
        }
    }

    @Test func aPlanDoesNotWaitForTheUsersStatement() async throws {
        try await withSession { session, router in
            let clock = ContinuousClock()
            let began = clock.now
            let running = Task { () -> Duration in
                for try await _ in QueryService.execute("WAITFOR DELAY '00:00:05'", on: session, recordHistory: false) {}
                return clock.now - began
            }
            try await Task.sleep(for: .seconds(1))

            let xml = try await plan("SELECT * FROM sys.objects", on: session, through: router)
            let planned = clock.now - began

            #expect(xml.hasPrefix("<ShowPlanXML"))
            #expect(planned < (try await running.value))
        }
    }

    /// The plan is of the table in the database the user is in, also when a
    /// batch moved there and then failed, which the session's tracker does
    /// not see.
    @Test func aPlanFollowsTheCurrentDatabase() async throws {
        try await withSession { session, router in
            for batch in ["USE msdb", "USE master", "USE msdb; SELECT * FROM dbo.berry_missing"] {
                do {
                    for try await _ in QueryService.execute(batch, on: session, recordHistory: false) {}
                } catch {
                    #expect(batch.contains("berry_missing"), "\(batch): \(error)")
                }
            }

            let xml = try await plan("SELECT * FROM dbo.sysjobs", on: session, through: router)

            #expect(xml.contains("Database=\"[msdb]\""))
            #expect(await router.plain.cachedSessionCount == 1)
        }
    }
}
