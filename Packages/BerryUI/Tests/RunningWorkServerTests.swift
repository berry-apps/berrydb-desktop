import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The question before quitting says that the statements stop. A server runs
/// a statement on after its client is gone, so it has to be told.
@MainActor
@Suite("Quitting during a statement", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty || !TestServer.mysqlFamily.isEmpty))
struct RunningWorkServerTests {
    @Test(arguments: TestServer.postgresFamily, [true, false])
    func theStatementEndsOnPostgres(server: TestServer, closesWindow: Bool) async throws {
        try await check(
            PostgresDriver.self, server, closesWindow: closesWindow,
            slowRows: "SELECT 100 + n, 0 FROM generate_series(1, 300) AS s(n) WHERE pg_sleep(0.1) IS NOT NULL",
            running: "SELECT count(*) FROM pg_stat_activity WHERE state = 'active' AND pid <> pg_backend_pid() AND query LIKE"
        )
    }

    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func theStatementEndsOnMySQL(server: TestServer, closesWindow: Bool) async throws {
        try await check(
            MySQLDriver.self, server, closesWindow: closesWindow,
            slowRows: """
                WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 300) SELECT 100 + n, SLEEP(0.1) FROM s
                """,
            running: "SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND INFO LIKE"
        )
    }

    /// Runs three inserts, of which the second takes half a minute, and ends the app
    /// or the last window during it. `running` counts the statements on the
    /// server whose text is like what follows.
    private func check(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, closesWindow: Bool, slowRows: String, running: String
    ) async throws {
        DriverRegistry.register(driver)
        let observer = try await driver.init().connect(ConnectionConfig(
            driver: driver.id, name: "observer", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_quit_\(UUID().uuidString.prefix(8).lowercased())"
        let count = "\(running) 'INSERT INTO \(table) %100 + n%'"
        let store = TemporaryStoreFile()
        let workspace = try WorkspaceViewModel(storePath: store.path)
        workspace.connectionManager = ConnectionManager()
        // The schema's statistics are read with a prepared statement, and
        // mysql-nio 1.10.0 stops a debug build that closes a connection while
        // one runs. Remove once a release no longer asserts there.
        workspace.intelligenceEntitled = false
        let password = server.password
        workspace.secretReader = { kind, _ in kind == .database ? password : nil }
        var failure: (any Error)?
        do {
            _ = try await rows("CREATE TABLE \(table) (id INT PRIMARY KEY, n INT)", on: observer)
            await workspace.connect(profile: ConnectionProfile(
                driverID: driver.id.rawValue, name: "quit", host: server.host, port: server.port,
                username: server.username, database: server.database
            ))
            let session = try #require(workspace.session, "\(workspace.errorMessage ?? "no session")")
            workspace.newEditorTab()
            guard case .editor(let document) = workspace.activeTab else { throw DriverError.unsupported("no editor") }
            document.text = """
                INSERT INTO \(table) VALUES (1, 0);
                INSERT INTO \(table) \(slowRows);
                INSERT INTO \(table) VALUES (2, 0);
                """
            document.run(.all, on: session, presenter: nil)
            try await until { (try? await self.rows(count, on: observer)) == [[.int(1)]] }

            if closesWindow { workspace.closeWorkspace() }
            await WorkspaceViewModel.stopWorkAndCloseSessions(
                of: closesWindow ? [] : [workspace], in: workspace.connectionManager
            )

            try await until { (try? await self.rows(count, on: observer)) == [[.int(0)]] }
            #expect(try await rows("SELECT id FROM \(table)", on: observer) == [[.int(1)]])
        } catch {
            failure = error
        }
        workspace.disconnect()
        await workspace.closingGraphWork?.value
        _ = try? await rows("DROP TABLE IF EXISTS \(table)", on: observer)
        await observer.close()
        store.remove()
        if let failure { throw failure }
    }

    private nonisolated func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
