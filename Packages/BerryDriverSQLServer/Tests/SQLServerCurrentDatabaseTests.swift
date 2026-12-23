import BerryDriverKit
import BerryDriverTestKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server current database", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCurrentDatabaseTests {
    private func openConnection(_ server: TestServer) async throws -> SQLServerConnection {
        try await SQLServerConnection(config: ConnectionConfig(
            driver: .sqlserver, name: "current-database", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
    }

    private func run(_ sql: String, on connection: SQLServerConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    /// The server announces every change of database
    /// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/2b3eb7e5-d43d-4d1b-bf4d-76b9e3afc791),
    /// and `dbname` returns the last one announced, so it answers without a
    /// round trip.
    @Test(arguments: TestServer.sqlServerFamily)
    func theAnnouncedNameIsTheOneTheServerReports(server: TestServer) async throws {
        let connection = try await openConnection(server)
        let long = "berry_" + String(repeating: "đ", count: 100) + UUID().uuidString.prefix(8).lowercased()
        func names() async throws -> (announced: String?, reported: BerryValue?) {
            let reported = try await connection.queryAll("SELECT DB_NAME()").first?.first
            return (dbname(connection.handle.dbproc).map { String(cString: $0) }, reported)
        }
        var failure: (any Error)?
        do {
            try await run("CREATE DATABASE [\(long)]", on: connection)
            for sql in [
                "SELECT 1", "USE tempdb", "USE MASTER", "USE no_such_database", "EXEC('USE tempdb')",
                "USE tempdb; SELECT 1 / 0", "BEGIN TRY EXEC('USE master; THROW 50000, ''x'', 1') END TRY BEGIN CATCH END CATCH",
                "USE [\(long)]", "USE msdb",
            ] {
                try? await run(sql, on: connection)
                let (announced, reported) = try await names()
                guard let announced, case .text(let reported)? = reported else {
                    Issue.record("no name after \(sql)")
                    continue
                }
                if SQLServerConnection.isWhole(announced) {
                    #expect(announced == reported, "\(sql)")
                } else {
                    #expect(reported == long, "\(sql)")
                }
            }
        } catch {
            failure = error
        }
        try? await run("USE master; DROP DATABASE [\(long)]", on: connection)
        await connection.close()
        if let failure { throw failure }
    }

    /// Both names are announced with the same 128 bytes.
    @Test(arguments: TestServer.sqlServerFamily)
    func longNamesAreComparedWhole(server: TestServer) async throws {
        let connection = try await openConnection(server)
        let stem = "berry_" + UUID().uuidString.prefix(8).lowercased() + String(repeating: "đ", count: 100)
        let names = [stem + "1", stem + "2"]
        var failure: (any Error)?
        do {
            for name in names { try await run("CREATE DATABASE [\(name)]", on: connection) }
            try await run("USE [\(names[1])]", on: connection)
            var read: String?
            for try await event in connection.execute("SELECT 1", in: names[1]) {
                if case .complete(let stats) = event { read = stats.database }
            }
            #expect(read == names[1])
            await #expect(throws: DriverError.self) {
                for try await _ in connection.execute("SELECT 1", in: names[0]) {}
            }
        } catch {
            failure = error
        }
        try? await run("USE master", on: connection)
        for name in names { try? await run("DROP DATABASE IF EXISTS [\(name)]", on: connection) }
        await connection.close()
        if let failure { throw failure }
    }

    /// The statement's own `USE` leaves its result without a database: part
    /// of it was read in each.
    @Test(arguments: TestServer.sqlServerFamily)
    func aResultSaysWhereItWasRead(server: TestServer) async throws {
        let connection = try await openConnection(server)
        func database(of sql: String) async throws -> String? {
            var read: String?
            for try await event in connection.execute(sql) {
                if case .complete(let stats) = event { read = stats.database }
            }
            return read
        }
        var failure: (any Error)?
        do {
            try await run("USE tempdb", on: connection)
            #expect(try await database(of: "SELECT 1") == "tempdb")
            #expect(try await database(of: "USE msdb SELECT 1") == nil)
            #expect(try await database(of: "SELECT 1") == "msdb")
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aBoundStatementRunsOnlyInItsDatabase(server: TestServer) async throws {
        let connection = try await openConnection(server)
        func isRefusal(_ error: any Error) -> Bool {
            guard case .databaseChanged(expected: "tempdb", current: "msdb")? = error as? DriverError else { return false }
            return true
        }
        var failure: (any Error)?
        do {
            try await run("USE tempdb", on: connection)
            for try await _ in connection.execute("CREATE TABLE #kept (id INT)", in: "tempdb") {}
            _ = try await connection.introspector(in: "tempdb").objects(in: nil)
            try await run("USE msdb", on: connection)
            await #expect {
                for try await _ in connection.execute("DROP TABLE #kept", in: "tempdb") {}
            } throws: { isRefusal($0) }
            await #expect {
                _ = try await connection.introspector(in: "tempdb").objects(in: nil)
            } throws: { isRefusal($0) }
            #expect(try await connection.queryAll("SELECT COUNT(*) FROM #kept") == [[.int(0)]])
            #expect(try await connection.currentDatabase() == "msdb")
        } catch {
            failure = error
        }
        await connection.close()
        if let failure { throw failure }
    }

    /// A rename leaves the announced name behind while the connection stays
    /// in the same database.
    @Test(arguments: TestServer.sqlServerFamily)
    func aRenamedDatabaseIsStillTheCurrentOne(server: TestServer) async throws {
        let connection = try await openConnection(server)
        let old = "berry_old_" + UUID().uuidString.prefix(8).lowercased(), new = old + "_new"
        var failure: (any Error)?
        do {
            try await run("CREATE DATABASE \(old)", on: connection)
            try await run("USE \(old)", on: connection)
            try await run("ALTER DATABASE \(old) MODIFY NAME = \(new)", on: connection)
            #expect(try await connection.currentDatabase() == new)
            for try await _ in connection.execute("SELECT 1", in: new) {}
            #expect(await connection.isSameDatabase(new, new.uppercased()))
            #expect(await !connection.isSameDatabase(new, "master"))
        } catch {
            failure = error
        }
        try? await run("USE master", on: connection)
        for name in [old, new] { try? await run("DROP DATABASE IF EXISTS \(name)", on: connection) }
        await connection.close()
        if let failure { throw failure }
    }
}
