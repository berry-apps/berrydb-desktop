import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("MySQL statements that can change the database")
struct MySQLDatabaseChangeTests {
    @Test(arguments: [
        "BEGIN", " begin ; ", "BEGIN WORK", "TRUNCATE TABLE t", "DESCRIBE t", "desc t", "ANALYZE TABLE t",
        "DROP TABLE IF EXISTS t", "drop  view v", "DROP TEMPORARY TABLE t", "SET NAMES utf8mb4", "SET autocommit = 0",
        "CREATE TABLE t (id INT)", "CREATE DATABASE shop",
    ])
    func keepsIt(statement: String) {
        #expect(!MySQLDriverConnection.mayChangeDatabase(statement))
    }

    /// Among them the forms that hide another statement.
    @Test(arguments: [
        "USE shop", "DROP DATABASE shop", "drop schema shop", "DROP /* x */ DATABASE shop", "/* x */ USE shop",
        "BEGIN NOT ATOMIC DROP DATABASE shop; END", "BEGIN /* x */ NOT ATOMIC DROP DATABASE shop; END",
        "SET STATEMENT max_statement_time = 1 FOR DROP DATABASE shop", "CALL p()", "EXECUTE s",
        "CREATE OR REPLACE DATABASE shop", "CREATE /*! OR REPLACE */ DATABASE shop", "EXECUTE IMMEDIATE 'USE shop'",
    ])
    func mayChangeIt(statement: String) {
        #expect(MySQLDriverConnection.mayChangeDatabase(statement))
    }
}

@Suite("MySQL current database", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCurrentDatabaseTests {
    /// Runs `body` on a connection to the first of two databases that exist
    /// for this test alone.
    private func withDatabases(
        _ server: TestServer, _ body: (MySQLDriverConnection, _ first: String, _ second: String) async throws -> Void
    ) async throws {
        func connect(_ database: String?) async throws -> MySQLDriverConnection {
            try await MySQLDriverConnection(config: ConnectionConfig(
                driver: .mysql, name: "current-database", host: server.host, port: server.port,
                username: server.username, password: server.password, database: database
            ))
        }
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let first = "berry_first_\(suffix)", second = "berry_second_\(suffix)"
        let setup = try await connect(server.database)
        var failure: (any Error)?
        do {
            for name in [first, second] {
                try await run("CREATE DATABASE \(name)", on: setup)
                try await run("CREATE TABLE \(name).t (id INT PRIMARY KEY)", on: setup)
            }
            let connection = try await connect(first)
            do { try await body(connection, first, second) } catch { failure = error }
            await connection.close()
        } catch {
            failure = error
        }
        for name in [first, second] { _ = try? await run("DROP DATABASE IF EXISTS \(name)", on: setup) }
        await setup.close()
        if let failure { throw failure }
    }

    @discardableResult
    private func run(_ sql: String, in database: String? = nil, on connection: MySQLDriverConnection) async throws -> String? {
        var read: String?
        for try await event in database.map({ connection.execute(sql, in: $0) }) ?? connection.execute(sql) {
            if case .complete(let stats) = event { read = stats.database }
        }
        return read
    }

    /// `t` is empty, so no column definition says which database it is in.
    @Test(arguments: TestServer.mysqlFamily)
    func aResultSaysWhereItWasRead(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            #expect(try await run("SELECT * FROM t", on: connection) == first)
            try await run("USE \(second)", on: connection)
            #expect(try await run("SELECT * FROM t", on: connection) == second)
            #expect(try await run("-- a note\nSELECT * FROM t", on: connection) == second)
            try await run("/*!50000 USE \(first) */", on: connection)
            #expect(try await run("SELECT * FROM t", on: connection) == first)
            _ = try? await run("USE berry_no_such_database", on: connection)
            #expect(try await run("SELECT * FROM t", on: connection) == first)
            try await connection.setDatabase(second)
            #expect(try await run("SELECT * FROM t", on: connection) == second)
            try await run("DROP DATABASE \(second)", on: connection)
            #expect(try await run("SELECT 1", on: connection) == nil)
            #expect(try await connection.currentDatabase() == nil)
        }
    }

    /// Read without asking the connection, so it must be known as soon as the
    /// statement ends, and not be given while it is in doubt.
    @Test(arguments: TestServer.mysqlFamily)
    func theDatabaseIsAnnouncedAfterEachStatement(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            #expect(connection.announcedDatabase == first)
            try await run("USE \(second)", on: connection)
            #expect(connection.announcedDatabase == second)
            try await run("SET NAMES utf8mb4", on: connection)
            #expect(connection.announcedDatabase == second)
            for statement in [
                "BEGIN", "COMMIT", "CREATE TABLE kept (id INT)", "TRUNCATE TABLE kept", "DESCRIBE kept", "DROP TABLE kept",
            ] {
                try await run(statement, on: connection)
                #expect(connection.announcedDatabase == second, "\(statement)")
            }
            _ = try? await run("USE berry_no_such_database", on: connection)
            #expect(connection.announcedDatabase == nil)
            try await run("SELECT 1", on: connection)
            #expect(connection.announcedDatabase == second)
            try await connection.setDatabase(first)
            #expect(connection.announcedDatabase == first)
            try await run("DROP DATABASE \(first)", on: connection)
            #expect(connection.announcedDatabase == nil)
            await connection.close()
            #expect(connection.announcedDatabase == nil)
        }
    }

    /// The driver does not take the database for known after either.
    @Test(arguments: [TestServer.mariadb].compactMap(\.self))
    func mariaDBChangesTheDatabaseInTwoMoreWays(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            try await run("EXECUTE IMMEDIATE 'USE \(second)'", on: connection)
            #expect(connection.announcedDatabase == nil)
            try await run("SELECT 1", on: connection)
            #expect(connection.announcedDatabase == second)
            try await run("CREATE OR REPLACE DATABASE \(second)", on: connection)
            #expect(connection.announcedDatabase == nil)
            try await run("SELECT 1", on: connection)
            #expect(connection.announcedDatabase == nil)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aBoundStatementRunsOnlyInItsDatabase(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            try await run("INSERT INTO t VALUES (1)", in: first, on: connection)
            try await run("USE \(second)", on: connection)
            await #expect {
                try await run("INSERT INTO t VALUES (2)", in: first, on: connection)
            } throws: { error in
                guard case .databaseChanged(first, second)? = error as? DriverError else { return false }
                return true
            }
            #expect(try await connection.queryAll("SELECT COUNT(*) FROM \(first).t") == [[.int(1)]])
            #expect(try await connection.queryAll("SELECT COUNT(*) FROM \(second).t") == [[.int(0)]])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aListReadsItsDatabaseWhereverTheConnectionIs(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            try await run("CREATE TABLE only_first (id INT)", on: connection)
            try await run("USE \(second)", on: connection)
            let objects = try await connection.introspector(in: first).objects(in: nil)
            #expect(Set(objects.map(\.name)) == ["t", "only_first"])
            #expect(objects.allSatisfy { $0.database == first })
        }
    }

    /// The servers of the test run compare names with case.
    @Test(arguments: TestServer.mysqlFamily)
    func namesThatDifferInCaseAreComparedAsTheServerDoes(server: TestServer) async throws {
        try await withDatabases(server) { connection, first, second in
            let ignoresCase = try await connection.queryAll("SELECT @@lower_case_table_names") != [[.int(0)]]
            #expect(await connection.isSameDatabase(first, first.uppercased()) == ignoresCase)
            #expect(await connection.isSameDatabase(first, first))
            #expect(await !connection.isSameDatabase(first, second))
        }
    }
}
