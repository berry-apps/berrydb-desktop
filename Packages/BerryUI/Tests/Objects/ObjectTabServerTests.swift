import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What an object tab asks PostgreSQL, where one refused statement leaves the
/// whole transaction only able to roll back.
@MainActor
@Suite("Object tabs on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct ObjectTabPostgresTests {
    @discardableResult
    private func run(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func withSession(_ server: TestServer, _ body: (Session, String) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let config = ConnectionConfig(
            driver: .postgres, name: "objects", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        )
        let manager = ConnectionManager(), session = try await manager.open(config)
        let table = "berry_object_\(UUID().uuidString.prefix(8).lowercased())"
        // Held until everything is dropped.
        var failure: (any Error)?
        do {
            for suffix in ["_kept", "_gone"] { try await run("CREATE TABLE \(table)\(suffix) (id INT PRIMARY KEY)", on: session) }
            try await body(session, table)
        } catch {
            failure = error
        }
        _ = try? await run("ROLLBACK", on: session)
        for suffix in ["_kept", "_gone"] { _ = try? await run("DROP TABLE IF EXISTS \(table)\(suffix)", on: session) }
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// The person's rows are saved whatever the tab asks, on whichever
    /// connection.
    @Test(arguments: TestServer.postgresFamily)
    func aDroppedTableKeepsTheTransaction(server: TestServer) async throws {
        try await withSession(server) { session, table in
            let catalog = SchemaCatalog(session: session), connections = ObjectConnections()
            let reader = ObjectReader(session: session, catalog: catalog, connections: connections, isTransactionOpen: { true })
            let gone = SchemaObject(kind: .table, name: table + "_gone", database: "public")
            for sql in ["BEGIN", "INSERT INTO \(table)_kept VALUES (1)", "DROP TABLE \(table)_gone"] {
                try await run(sql, on: session)
            }

            // The other connection still sees the table, or waits for its
            // lock until it gives up.
            _ = try? await reader.definition(gone, .apart)
            await #expect(throws: DriverError.self) { _ = try await reader.detail(gone.ref, .inTransaction) }
            #expect(try await reader.isListed(gone, .inTransaction) == false)
            await #expect(throws: DriverError.self) { _ = try await reader.definition(gone, .inTransaction) }

            try await run("COMMIT", on: session)
            #expect(try await run("SELECT id FROM \(table)_kept", on: session) == [[.int(1)]])
            await connections.closeAll()
        }
    }

    /// The tab has its answer while a statement of the person runs.
    @Test(arguments: TestServer.postgresFamily)
    func theTabDoesNotWaitForARunningStatement(server: TestServer) async throws {
        try await withSession(server) { session, table in
            let catalog = SchemaCatalog(session: session), connections = ObjectConnections()
            let reader = ObjectReader(session: session, catalog: catalog, connections: connections, isTransactionOpen: { false })
            let kept = TableRef(database: "public", name: table + "_kept")
            let isRunning = Flag()
            await isRunning.set(true)
            let statement = Task {
                _ = try? await run("SELECT pg_sleep(120)", on: session)
                await isRunning.set(false)
            }
            let detail = try #require(try await within { try? await reader.detail(kept, .apart) })
            #expect(detail.columns.map(\.name) == ["id"])
            #expect(await isRunning.value)
            session.connection.cancelCurrentQuery()
            await statement.value
            await connections.closeAll()
        }
    }
}

private actor Flag {
    private(set) var value = false
    func set(_ value: Bool) { self.value = value }
}
