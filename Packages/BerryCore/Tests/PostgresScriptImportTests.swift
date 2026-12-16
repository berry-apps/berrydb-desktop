import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing
@testable import BerryCore

/// Runs a plain pg_dump script through the path the import sheets use:
/// `SQLStreamReader` statements executed one by one on the session's
/// connection.
@Suite("PostgreSQL script import")
struct PostgresScriptImportTests {
    @Test(.enabled(if: TestServer.postgres != nil))
    func pgDumpInsertsOutputImports() async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = TestServer.postgres!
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
            try await Self.importAndCheck(into: schema, on: session)
        } catch {
            failure = error
        }
        _ = try? await Self.rows("DROP SCHEMA IF EXISTS \(schema) CASCADE", on: session)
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
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false, dangerPreconfirmed: true) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
