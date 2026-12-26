import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// SQL Server has no read-only mode of its own, so what the app sends there
/// is all that keeps a connection read-only.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server read-only mode", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerReadOnlyModeTests {
    private func open(_ server: TestServer, isReadOnly: Bool) async throws -> Session {
        // In `tempdb`, since other suites compare the objects of the test
        // database before and after.
        let config = ConnectionConfig(
            driver: .sqlserver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: "tempdb"
        )
        return try await ConnectionManager(driverType: { _ in SQLServerDriver.self })
            .open(config, protection: ConnectionProtection(confirmation: .never, isReadOnly: isReadOnly))
    }

    /// `RELEASE` is a statement elsewhere. Here the server looks for a
    /// procedure of that name.
    @Test(arguments: TestServer.sqlServerFamily)
    func aProcedureCalledByItsNameAloneIsRefused(server: TestServer) async throws {
        let writer = try await open(server, isReadOnly: false)
        let reader = try await open(server, isReadOnly: true)
        let table = "berry_release_\(UUID().uuidString.prefix(8).lowercased())"
        func run(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }
        func body() async throws {
            _ = try await run("CREATE TABLE \(table) (n INT)", on: writer)
            _ = try await run("CREATE OR ALTER PROCEDURE Release @n INT AS INSERT INTO \(table) VALUES (@n)", on: writer)
            _ = try await run("Release 5", on: writer)
            #expect(try await run("SELECT n FROM \(table)", on: reader) == [[.int(5)]])
            await #expect(throws: DriverError.self) { _ = try await run("Release 6", on: reader) }
            #expect(try await run("SELECT n FROM \(table)", on: reader) == [[.int(5)]])
        }
        var failure: (any Error)?
        do { try await body() } catch { failure = error }
        for sql in ["DROP PROCEDURE IF EXISTS Release", "DROP TABLE IF EXISTS \(table)"] { _ = try? await run(sql, on: writer) }
        for session in [writer, reader] { await session.connection.close() }
        if let failure { throw failure }
    }
}
