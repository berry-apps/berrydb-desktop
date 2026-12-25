import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Scripts that create objects, on real servers: the templates, and one
/// script run from the editor and as a file.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Scripts with routines on servers", .serialized)
struct RoutineScriptServerTests {
    private struct Approving: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    nonisolated static let servers = [TestServer.postgres, .mysql, .mariadb, .sqlServer].compactMap { $0 }

    private static func driver(of server: TestServer) -> any DatabaseDriver.Type {
        switch server.label {
        case TestServer.postgres?.label: PostgresDriver.self
        case TestServer.sqlServer?.label: SQLServerDriver.self
        default: MySQLDriver.self
        }
    }

    /// `body` gets a table `(id)` and a prefix for the names of what it
    /// creates.
    private func withTable(on server: TestServer, _ body: (Session, _ table: String) async throws -> Void) async throws {
        let driver = Self.driver(of: server)
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: "scripts", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        let table = "berry_script_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do {
            try await rows("CREATE TABLE \(table) (id INT)", on: session)
            try await body(session, table)
        } catch {
            failure = error
        }
        for sql in [
            "DROP VIEW \(table)_view", "DROP TABLE \(table)", "DROP PROCEDURE \(table)_procedure",
            "DROP FUNCTION \(table)_function", "DROP FUNCTION \(table)_trigger_function",
        ] {
            _ = try? await rows(sql, on: session)
        }
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func run(_ text: String, on session: Session) async throws {
        let document = EditorDocument(title: "Script", text: text)
        document.run(.all, on: session, presenter: Approving())
        try await until { await !document.isRunning }
        for result in document.results {
            await result.buffer.waitUntilFinished()
            #expect(result.buffer.state == .complete, "\(result.sql)")
        }
        #expect(document.notRunCount == 0)
    }

    @Test(arguments: servers)
    func everyTemplateRuns(server: TestServer) async throws {
        try await withTable(on: server) { session, table in
            for kind in [SchemaObjectKind.view, .function, .procedure, .trigger] {
                let template = try #require(ObjectTemplate.sql(for: kind, driver: session.config.driver))
                try await run(
                    template.replacingOccurrences(of: "table_name", with: table).replacingOccurrences(of: "new_", with: table + "_"),
                    on: session
                )
            }
            // What was created works.
            try await rows("INSERT INTO \(table) VALUES (1)", on: session)
            #expect(try await rows("SELECT * FROM \(table)_view", on: session).count == 1)
            let call = session.config.driver == .sqlserver ? "EXEC dbo.\(table)_procedure" : "CALL \(table)_procedure()"
            try await rows(call, on: session)
            let schema = session.config.driver == .sqlserver ? "dbo." : ""
            #expect(try await rows("SELECT \(schema)\(table)_function()", on: session) == [[.int(0)]])
        }
    }

    /// Creates a procedure with several statements in its body and calls it.
    private func script(_ table: String, _ driver: DriverID) -> String {
        let body = "INSERT INTO \(table) VALUES (1); INSERT INTO \(table) VALUES (2);"
        switch driver {
        case .postgres:
            return """
            CREATE PROCEDURE \(table)_procedure() LANGUAGE plpgsql AS $$ BEGIN \(body) END $$;
            CALL \(table)_procedure();
            CALL \(table)_procedure();
            """
        case .sqlserver:
            return """
            CREATE PROCEDURE \(table)_procedure AS
            \(body)
            GO
            EXEC \(table)_procedure
            GO 2
            """
        default:
            return """
            DELIMITER //
            CREATE PROCEDURE \(table)_procedure() BEGIN \(body) END //
            DELIMITER ;
            CALL \(table)_procedure();
            CALL \(table)_procedure();
            """
        }
    }

    @Test(arguments: servers, [true, false])
    func aScriptDoesTheSameFromTheEditorAndAsAFile(server: TestServer, isFile: Bool) async throws {
        try await withTable(on: server) { session, table in
            let script = script(table, session.config.driver)
            if isFile {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(table).sql")
                try Data(script.utf8).write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let report = try await SQLScriptRunner.run(file, on: session, options: .init(), presenter: Approving())
                #expect(report.isComplete)
                #expect(report.succeeded == 3)
            } else {
                try await run(script, on: session)
            }
            #expect(try await rows("SELECT id FROM \(table)", on: session).count == 4)
        }
    }
}
