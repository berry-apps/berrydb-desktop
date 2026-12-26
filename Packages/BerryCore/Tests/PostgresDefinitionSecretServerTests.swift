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
    @Test(arguments: TestServer.postgresFamily)
    func aPasswordInPiecesIsMasked(server: TestServer) async throws {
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
            for sql in [
                "CREATE SCHEMA \(schema)",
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
        } catch { failure = error }
        _ = try? await text("DROP SCHEMA IF EXISTS \(schema) CASCADE")
        await connection.close()
        if let failure { throw failure }
    }
}
