import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("MySQL connection that cannot be made read-only")
struct MySQLReadOnlyModeSetupTests {
    /// The stub takes the statement that sets the mode, and does not say
    /// that it is on.
    @Test func theConnectionIsNotOpened() async throws {
        let stub = try await MySQLStatementStubServer()
        let config = ConnectionConfig(
            driver: .mysql, name: "mode", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable, isReadOnly: true
        )
        let opening = Task { _ = try await MySQLDriverConnection(config: config) }
        // The stub keeps the read running until it is told to end them all.
        try await stub.wait { observed in observed.executed.contains { $0.contains("transaction_read_only") } }
        try await stub.stop()
        let error = await #expect(throws: DriverError.self) { try await opening.value }
        guard case .readOnlyUnavailable? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }
}

/// Which statements get a read-only transaction of their own.
@Suite("MySQL statements in read-only mode")
struct MySQLReadOnlyTransactionTests {
    @Test(arguments: [
        "SELECT 1", "SET @a = f()", "set @a = (SELECT f())", "SET autocommit = 1, @a = f()", "SET @a = db . f ()", "SHOW TABLES",
        "EXPLAIN SELECT 1", "USE shop",
    ])
    func whatCanCallAFunctionGetsOne(sql: String) {
        #expect(MySQLDriverConnection.takesReadOnlyTransaction(sql))
    }

    /// SET TRANSACTION fails inside one, and the others open or end one.
    @Test(arguments: [
        "SET TRANSACTION ISOLATION LEVEL READ COMMITTED", "SET SESSION TRANSACTION READ ONLY", "SET @a = 1", "SET NAMES utf8mb4",
        "SET autocommit = 0", "BEGIN", "START TRANSACTION", "COMMIT", "ROLLBACK",
    ])
    func whatIsAboutTransactionsGetsNone(sql: String) {
        #expect(!MySQLDriverConnection.takesReadOnlyTransaction(sql))
    }
}

/// Runs without a server.
@Suite("MySQL end of a transaction of BerryDB")
struct MySQLReadOnlyEndingTests {
    /// The plain word is for a server that refuses the longer form, and only
    /// for one: after a success nothing is sent twice.
    @Test(arguments: [
        (false, ["COMMIT AND NO CHAIN NO RELEASE"]), (true, ["COMMIT AND NO CHAIN NO RELEASE", "COMMIT"]),
    ])
    func aReadEndsItsTransaction(isRefused: Bool, endings: [String]) async throws {
        let stub = try await MySQLStatementStubServer(refusesLongEndings: isRefused)
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "ending", host: "127.0.0.1", port: stub.port,
            username: "berry", password: "secret", database: "berry", tlsMode: .disable
        ))
        for try await _ in connection.executeReadOnly("SELECT 'short'", timeout: .seconds(600)) {}
        await connection.close()
        #expect(try await stub.observed().endings == endings)
        try await stub.stop()
    }
}

/// A whole connection in read-only mode. Every statement comes through
/// `execute`, past the check the app makes before it sends one, so what is
/// refused here is refused by the server.
@Suite("MySQL connection in read-only mode", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLReadOnlyModeTests {
    private static func open(_ server: TestServer, readOnly: Bool) async throws -> MySQLDriverConnection {
        try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "mode", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database, isReadOnly: readOnly
        ))
    }

    @discardableResult
    private func run(_ sql: String, on connection: MySQLDriverConnection) async throws -> String? {
        var first: String?
        for try await event in connection.execute(sql) {
            if case let .rows(rows) = event, first == nil { first = rows.first?.first?.displayString }
        }
        return first
    }

    private func withTable(
        on server: TestServer, _ body: (_ table: String, _ mode: MySQLDriverConnection) async throws -> Void
    ) async throws {
        let main = try await Self.open(server, readOnly: false)
        let mode = try await Self.open(server, readOnly: true)
        let table = "mode_" + UUID().uuidString.prefix(8).lowercased()
        try await run("CREATE TABLE \(table) (id INT)", on: main)
        try await run(
            "CREATE FUNCTION \(table)_writer() RETURNS INT DETERMINISTIC MODIFIES SQL DATA "
                + "BEGIN INSERT INTO \(table) VALUES (9); RETURN 1; END", on: main
        )
        try await run(
            "CREATE FUNCTION \(table)_flip() RETURNS INT DETERMINISTIC MODIFIES SQL DATA "
                + "BEGIN SET SESSION TRANSACTION READ WRITE; INSERT INTO \(table) VALUES (9); RETURN 1; END", on: main
        )
        let result: Result<Void, any Error>
        do { result = .success(try await body(table, mode)) } catch { result = .failure(error) }
        #expect(try await run("SELECT COUNT(*) FROM \(table)", on: main) == "0")
        await mode.close()
        for name in ["writer", "flip"] { try await run("DROP FUNCTION \(table)_\(name)", on: main) }
        try await run("DROP TABLE \(table)", on: main)
        await main.close()
        try result.get()
    }

    private func expectRefusal(_ sql: String, on connection: MySQLDriverConnection) async {
        do {
            try await run(sql, on: connection)
            Issue.record("the server ran \(sql)")
        } catch DriverError.queryFailed(let message, let code, _) {
            // ER_CANT_EXECUTE_IN_READ_ONLY_TRANSACTION
            // (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html).
            #expect(code == 1792 || message.contains("READ ONLY transaction"), "\(sql): \(message)")
        } catch {
            Issue.record("\(sql): \(error)")
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theServerRefusesAWriteAlsoInsideAFunction(server: TestServer) async throws {
        try await withTable(on: server) { table, mode in
            for sql in [
                "INSERT INTO \(table) VALUES (1)", "SELECT \(table)_writer()", "SELECT \(table)_flip()",
                "SET @a = \(table)_writer()", "SET @a = \(table)_flip()", "SET autocommit = 1, @a = \(table)_flip()",
            ] {
                await expectRefusal(sql, on: mode)
            }
            // The function that turned the mode off changed only the session.
            await expectRefusal("SELECT \(table)_writer()", on: mode)
            try await run("SET @a = CONCAT('b', 'c')", on: mode)
            #expect(try await run("SELECT @a", on: mode) == "bc")
            let read = try await run("SELECT 7", on: mode)
            #expect(read == "7")
            let plan = try await run("EXPLAIN SELECT * FROM \(table)", on: mode)
            #expect(plan != nil)
            // Even the plan of a write is refused (observed on MySQL 8.4.13 and
            // MariaDB 11.8.10).
            await expectRefusal("EXPLAIN DELETE FROM \(table)", on: mode)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aTransactionTheUserOpensIsReadOnly(server: TestServer) async throws {
        try await withTable(on: server) { table, mode in
            for begin in ["BEGIN", "START TRANSACTION WITH CONSISTENT SNAPSHOT"] {
                try await run(begin, on: mode)
                await expectRefusal("SELECT \(table)_writer()", on: mode)
                await expectRefusal("INSERT INTO \(table) VALUES (1)", on: mode)
                try await run("COMMIT AND CHAIN", on: mode)
                await expectRefusal("INSERT INTO \(table) VALUES (1)", on: mode)
                try await run("ROLLBACK", on: mode)
            }
            try await run("SET autocommit = 0", on: mode)
            await expectRefusal("SELECT \(table)_writer()", on: mode)
            await expectRefusal("SET autocommit = 1, @a = \(table)_writer()", on: mode)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theModeIsThereInAnotherDatabase(server: TestServer) async throws {
        let home = try #require(server.database)
        try await withTable(on: server) { table, mode in
            try await mode.setDatabase("information_schema")
            await expectRefusal("INSERT INTO `\(home)`.\(table) VALUES (1)", on: mode)
            #expect(try await run("SELECT COUNT(*) FROM `\(home)`.\(table)", on: mode) == "0")
        }
    }
}
