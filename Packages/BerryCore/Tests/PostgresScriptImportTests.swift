import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryCore

/// Runs scripts the way the import sheet does: `SQLStreamReader` statements
/// executed one by one on the session's connection, and inside a
/// `TransactionScope` when the script is wrapped.
@Suite("PostgreSQL script import")
struct PostgresScriptImportTests {
    @Test(.enabled(if: TestServer.postgres != nil))
    func pgDumpInsertsOutputImports() async throws {
        try await Self.withSchemaName { schema, session in
            try await Self.importAndCheck(into: schema, on: session)
        }
    }

    /// Without a savepoint around each statement PostgreSQL refuses every
    /// statement after the first failure, so the count of failures would be
    /// the rest of the script.
    @Test(.enabled(if: TestServer.postgres != nil))
    func postgresContinueOnErrorReportsEveryFailureAndRollsBack() async throws {
        try await Self.withSchemaName { schema, session in
            let script = """
            CREATE SCHEMA \(schema);
            CREATE TABLE \(schema).t (id integer PRIMARY KEY);
            INSERT INTO \(schema).t VALUES (1);
            INSERT INTO \(schema).t VALUES (1);
            INSERT INTO \(schema).t VALUES (2);
            INSERT INTO \(schema).missing VALUES (3);
            INSERT INTO \(schema).t VALUES (4);
            """
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pg_wrap_\(UUID().uuidString).sql")
            try Data(script.utf8).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }

            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)
            let outcome = try await TransactionScope.run(on: session, options: options) { runner in
                for try await statement in SQLStreamReader.statements(from: url, syntax: .postgres) {
                    try await runner.run(statement.sql, line: statement.lineNumber)
                }
                // The rows a statement could see before the rollback.
                return (try await Self.rows("SELECT id FROM \(schema).t ORDER BY id", on: session), .rollback)
            }

            #expect(outcome.failures.map(\.line) == [4, 6])
            #expect(outcome.failureCount == 2)
            #expect(outcome.succeeded == 5)
            #expect(outcome.isAtomic)
            #expect(outcome.kept == 0)
            #expect(outcome.value == [[.int(1)], [.int(2)], [.int(4)]])
            #expect(try await Self.rows("SELECT to_regnamespace('\(schema)')::text", on: session) == [[.null]])
        }
    }

    /// PostgreSQL answers COMMIT with a rollback and no error once a
    /// statement has failed. The driver makes an error of that answer, and
    /// the scope, which knows of the failure, does not send the COMMIT.
    @Test(.enabled(if: TestServer.postgres != nil))
    func postgresCommitAfterFailedStatementIsReported() async throws {
        try await Self.withSchemaName { schema, session in
            _ = try await Self.rows("CREATE SCHEMA \(schema)", on: session)
            _ = try await Self.rows("CREATE TABLE \(schema).t (id integer PRIMARY KEY)", on: session)

            for sql in ["BEGIN", "INSERT INTO \(schema).t VALUES (1)"] { _ = try await Self.rows(sql, on: session) }
            await #expect(throws: DriverError.self) {
                try await Self.rows("INSERT INTO \(schema).missing VALUES (1)", on: session)
            }
            let error = try await #require(throws: DriverError.self) { try await Self.rows("COMMIT", on: session) }
            #expect(error.localizedDescription == DriverError.commitRolledBack.localizedDescription)
            #expect(try await Self.rows("SELECT id FROM \(schema).t", on: session) == [])

            await #expect(throws: TransactionRolledBackOnCommit.self) {
                try await TransactionScope.run(on: session) { runner in
                    try await runner.run("INSERT INTO \(schema).t VALUES (1)")
                    _ = try? await runner.run("INSERT INTO \(schema).missing VALUES (1)")
                    return (0, .commit)
                }
            }
            #expect(try await Self.rows("SELECT id FROM \(schema).t", on: session) == [])
        }
    }

    /// Runs `body` with a session and the name of a schema of its own, which
    /// `body` creates.
    private static func withSchemaName(_ body: (String, Session) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let schema = "berrydb_import_\(UUID().uuidString.prefix(8).lowercased())"
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: .postgres, name: "import", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        // Dropped before returning: a deferred Task would not run before the
        // test process exits.
        var failure: (any Error)?
        do {
            try await body(schema, session)
        } catch {
            failure = error
        }
        _ = try? await rows("ROLLBACK", on: session)
        _ = try? await rows("DROP SCHEMA IF EXISTS \(schema) CASCADE", on: session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    private static func importAndCheck(into schema: String, on session: Session) async throws {
        // The shape pg_dump 18.7 writes with --inserts, with the schema
        // renamed: \restrict and \unrestrict around the dump, comments before
        // each statement, and a value ending in a backslash.
        let script = #"""
        --
        -- PostgreSQL database dump
        --

        \restrict WljKzLEpobZeO2aKH4hau07Okb7aDFd8gVka248PlmZ1jcslVQfiAvArqByKZ7x

        -- Dumped from database version 18.7

        SET statement_timeout = 0;
        SET client_encoding = 'UTF8';
        SET standard_conforming_strings = on;
        SELECT pg_catalog.set_config('search_path', '', false);
        SET check_function_bodies = false;

        CREATE SCHEMA \#(schema);

        --
        -- Name: t; Type: TABLE; Schema: \#(schema); Owner: postgres
        --

        CREATE TABLE \#(schema).t (
            a integer,
            b text
        );

        --
        -- Data for Name: t; Type: TABLE DATA; Schema: \#(schema); Owner: postgres
        --

        INSERT INTO \#(schema).t VALUES (1, 'it''s; here');
        INSERT INTO \#(schema).t VALUES (2, 'C:\');


        --
        -- PostgreSQL database dump complete
        --

        \unrestrict WljKzLEpobZeO2aKH4hau07Okb7aDFd8gVka248PlmZ1jcslVQfiAvArqByKZ7x

        """#
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pg_import_\(UUID().uuidString).sql")
        try Data(script.utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        for try await statement in SQLStreamReader.statements(from: url, syntax: .postgres, chunkSize: 7) {
            _ = try await rows(statement.sql, on: session)
        }

        #expect(try await rows("SELECT a, b FROM \(schema).t ORDER BY a", on: session) == [
            [.int(1), .text("it's; here")],
            [.int(2), .text(#"C:\"#)],
        ])
    }

    private static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
