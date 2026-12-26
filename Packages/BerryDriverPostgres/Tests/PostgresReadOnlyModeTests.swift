import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// A whole connection in read-only mode. Every statement comes through
/// `execute`, past the check the app makes before it sends one, so what is
/// refused here is refused by the server.
@Suite("Postgres connection in read-only mode", .serialized, .enabled(if: TestServer.postgres != nil))
struct PostgresReadOnlyModeTests {
    private static func open(readOnly: Bool) async throws -> PostgresDriverConnection {
        let server = TestServer.postgres!
        return try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "mode", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database, isReadOnly: readOnly
        ))
    }

    private func drain(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case let .rows(batch) = event { rows += batch }
        }
        return rows
    }

    @discardableResult
    private func run(_ sql: String, on connection: PostgresDriverConnection) async throws -> String? {
        try await drain(connection.execute(sql)).first?.first?.displayString
    }

    private func withTable(
        _ body: (_ table: String, _ main: PostgresDriverConnection, _ mode: PostgresDriverConnection) async throws -> Void
    ) async throws {
        let main = try await Self.open(readOnly: false)
        let mode = try await Self.open(readOnly: true)
        let table = "mode_" + UUID().uuidString.prefix(8).lowercased()
        try await run("CREATE TABLE \(table) (id int)", on: main)
        try await run(
            "CREATE FUNCTION \(table)_writer() RETURNS int LANGUAGE sql AS $$ INSERT INTO \(table) VALUES (9) RETURNING id $$", on: main
        )
        let result: Result<Void, any Error>
        do { result = .success(try await body(table, main, mode)) } catch { result = .failure(error) }
        #expect(try await run("SELECT count(*) FROM \(table)", on: main) == "0")
        await mode.close()
        try await run("DROP FUNCTION \(table)_writer()", on: main)
        try await run("DROP TABLE \(table)", on: main)
        await main.close()
        try result.get()
    }

    /// The first attempt at such a column is refused, which ends the read-only
    /// transaction around it; the second has one of its own.
    @Test func aColumnWithoutABinaryFormIsRead() async throws {
        try await withTable { table, main, mode in
            try await run(
                "CREATE TABLE \(table)_grants AS SELECT acldefault('r', relowner) AS grants FROM pg_class LIMIT 1", on: main
            )
            let result: Result<[[BerryValue]], any Error>
            do {
                result = .success(try await drain(mode.execute("SELECT * FROM \(table)_grants")))
            } catch { result = .failure(error) }
            try await run("DROP TABLE \(table)_grants", on: main)
            #expect(try result.get().count == 1)
            await expectRefusal("INSERT INTO \(table) VALUES (1)", on: mode)
            #expect(try await run("SELECT 1", on: mode) == "1")
        }
    }

    private func expectRefusal(_ sql: String, on connection: PostgresDriverConnection) async {
        do {
            try await run(sql, on: connection)
            Issue.record("the server ran \(sql)")
        } catch DriverError.queryFailed(_, _, let fields) {
            // read_only_sql_transaction
            // (https://www.postgresql.org/docs/current/errcodes-appendix.html).
            #expect(fields?.code == "25006", "\(sql)")
        } catch {
            Issue.record("\(sql): \(error)")
        }
    }

    @Test func theServerRefusesAWriteAlsoInsideAFunction() async throws {
        try await withTable { table, _, mode in
            for sql in ["INSERT INTO \(table) VALUES (1)", "SELECT \(table)_writer()", "CREATE TABLE \(table)_b (id int)"] {
                await expectRefusal(sql, on: mode)
            }
            let read = try await run("SELECT 7", on: mode)
            #expect(read == "7")
            // A plan alone writes nothing.
            let plan = try await run("EXPLAIN DELETE FROM \(table)", on: mode)
            #expect(plan?.contains("Delete") == true)
        }
    }

    @Test func aTransactionTheUserOpensIsReadOnly() async throws {
        try await withTable { table, _, mode in
            for begin in ["BEGIN", "START TRANSACTION ISOLATION LEVEL REPEATABLE READ"] {
                try await run(begin, on: mode)
                let first = try await run("SELECT txid_current_snapshot()::text", on: mode)
                #expect(first != nil)
                await expectRefusal("SELECT \(table)_writer()", on: mode)
                try await run("ROLLBACK", on: mode)
            }
            try await run("BEGIN", on: mode)
            #expect(try await run("SHOW transaction_read_only", on: mode) == "on")
            // The app does not send this; the server refuses it as well.
            await #expect(throws: DriverError.self) { try await run("SET TRANSACTION READ WRITE", on: mode) }
            try await run("ROLLBACK", on: mode)
            try await run("BEGIN", on: mode)
            try await run("COMMIT AND CHAIN", on: mode)
            await expectRefusal("INSERT INTO \(table) VALUES (1)", on: mode)
            try await run("ROLLBACK", on: mode)
            await expectRefusal("INSERT INTO \(table) VALUES (1)", on: mode)
        }
    }

    /// Changing the database opens another connection to the server.
    @Test func theModeIsBackAfterAReconnect() async throws {
        try await withTable { table, _, mode in
            try await run("BEGIN", on: mode)
            try await mode.setDatabase("postgres")
            await expectRefusal("CREATE TABLE \(table)_c (id int)", on: mode)
            try await mode.setDatabase(try #require(TestServer.postgres?.database))
            await expectRefusal("SELECT \(table)_writer()", on: mode)
        }
    }

    @Test func aSettingOfTheSessionStays() async throws {
        try await withTable { _, _, mode in
            try await run("SET search_path = pg_catalog", on: mode)
            #expect(try await run("SHOW search_path", on: mode) == "pg_catalog")
        }
    }
}
