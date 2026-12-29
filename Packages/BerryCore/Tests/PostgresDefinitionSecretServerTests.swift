import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// PostgreSQL shows an expression in its own form, with casts and parentheses
/// that nobody wrote.
@Suite("Passwords in definitions of PostgreSQL", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresDefinitionSecretServerTests {
    /// Runs `body` with the name of a new schema and a way to read one value.
    private func withSchema(
        on server: TestServer, _ body: (_ schema: String, _ text: (String) async throws -> String?) async throws -> Void
    ) async throws {
        let connection = try await PostgresDriver().connect(ConnectionConfig(
            driver: .postgres, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let schema = "berry_secret_\(UUID().uuidString.prefix(8).lowercased())"
        func text(_ sql: String) async throws -> String? {
            var found: String?
            for try await event in connection.execute(sql) {
                if case .rows(let rows) = event, case .text(let value)? = rows.first?.first { found = value }
            }
            return found
        }
        var failure: (any Error)?
        do {
            _ = try await text("CREATE SCHEMA \(schema)")
            try await body(schema, text)
        } catch { failure = error }
        _ = try? await text("DROP SCHEMA IF EXISTS \(schema) CASCADE")
        await connection.close()
        if let failure { throw failure }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aPasswordInPiecesIsMasked(server: TestServer) async throws {
        try await withSchema(on: server) { schema, text in
            for sql in [
                "CREATE VIEW \(schema).three AS SELECT 'host=db' || ' password=' || 'zqhunter' AS dsn, 'zqkept' AS note",
                "CREATE VIEW \(schema).four AS SELECT 'host=db password=' || 'zqhun' || ('zqter' || 'zqlast') AS dsn, 'zqkept' AS note",
                "CREATE VIEW \(schema).called AS SELECT concat('host=db' || ' password=', 'zqhunter') AS dsn, 'zqkept' AS note",
                """
                CREATE TABLE \(schema).t (dsn varchar(80), note text,
                    CONSTRAINT other CHECK (dsn <> 'host=db' || ' password=' || 'zqhunter' AND note <> 'zqkept'))
                """,
            ] { _ = try await text(sql) }
            var definitions: [String] = []
            for view in ["three", "four", "called"] {
                definitions.append(try #require(try await text("SELECT pg_get_viewdef('\(schema).\(view)'::regclass)")))
            }
            definitions.append(try #require(try await text(
                "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'other' AND conrelid = '\(schema).t'::regclass"
            )))
            let parts = ["zqhunter", "zqhun", "zqter", "zqlast"]
            for definition in definitions {
                #expect(parts.contains { definition.contains($0) }, "\(definition)")
                for driver in [DriverID.postgres, nil] {
                    let shown = SQLSecretRedactor.redact(definition, driver: driver)
                    #expect(!parts.contains { shown.contains($0) }, "\(definition)")
                    #expect(shown.contains("host=db") && shown.contains("zqkept"), "\(shown)")
                }
            }
        }
    }

    /// The server writes a default with a cast, a setting with TO, and the
    /// condition of a trigger with parentheses.
    @Test(arguments: TestServer.postgresFamily)
    func aSecretInARoutineIsMasked(server: TestServer) async throws {
        try await withSchema(on: server) { schema, text in
            for sql in [
                "CREATE TABLE \(schema).t (api_key text, note text)",
                """
                CREATE FUNCTION \(schema).stamp(p_token text DEFAULT 'zqhunter', p_note text DEFAULT 'zqkept') RETURNS text
                LANGUAGE plpgsql SET app.api_key = 'zqhunter' AS $f$
                DECLARE v_secret varchar(20) := 'zqhunter';
                BEGIN
                    IF p_token <> 'zqhunter' THEN RETURN 'zqkept'; END IF;
                    RETURN v_secret;
                END $f$
                """,
                "CREATE FUNCTION \(schema).noted() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'",
                """
                CREATE TRIGGER noted BEFORE INSERT ON \(schema).t FOR EACH ROW
                WHEN (NEW.api_key = 'zqhunter' AND NEW.note <> 'zqkept') EXECUTE PROCEDURE \(schema).noted()
                """,
            ] { _ = try await text(sql) }
            for query in [
                "SELECT pg_get_functiondef('\(schema).stamp'::regproc)",
                "SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname = 'noted' AND tgrelid = '\(schema).t'::regclass",
            ] {
                let read = try await text(query)
                let definition = try #require(read)
                #expect(definition.contains("zqhunter"), "\(definition)")
                let shown = [
                    SQLSecretRedactor.redact(definition, driver: .postgres), SQLSecretRedactor.redact(definition, driver: nil),
                    SQLSecretRedactor.redact(routine: definition, driver: .postgres),
                ]
                for text in shown { #expect(text?.contains("zqhunter") == false && text?.contains("zqkept") == true, "\(text ?? "nil")") }
            }
        }
    }
}
