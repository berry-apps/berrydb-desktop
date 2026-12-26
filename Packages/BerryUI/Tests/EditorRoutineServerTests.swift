import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A script with a routine runs from the editor on a real server: creating
/// the routine runs nothing of its body, and calling it runs all of it.
@MainActor
private struct EditorOnServer {
    private struct Approving: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    let session: Session
    /// `(id)`, with the rows 1, 2 and 3.
    let table: String
    let routine: String

    static func with(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, _ body: (EditorOnServer) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: "editor", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let editor = EditorOnServer(session: session, table: "berry_editor_\(suffix)", routine: "berry_routine_\(suffix)")
        // Held until the routine and the table are dropped.
        var failure: (any Error)?
        do {
            try await editor.rows("CREATE TABLE \(editor.table) (id INT)")
            try await editor.rows("INSERT INTO \(editor.table) VALUES (1), (2), (3)")
            try await body(editor)
        } catch {
            failure = error
        }
        _ = try? await editor.rows("DROP PROCEDURE \(editor.routine)")
        _ = try? await editor.rows("DROP TABLE \(editor.table)")
        await manager.close(session.id)
        if let failure { throw failure }
    }

    @discardableResult
    private func rows(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    var count: Int {
        get async throws { try await rows("SELECT id FROM \(table)").count }
    }

    func run(_ text: String) async throws -> [EditorResult] {
        let document = EditorDocument(title: "Script", text: text)
        document.run(.all, on: session, presenter: Approving())
        try await until { await !document.isRunning }
        // The reason why a script was refused arrives after the run has ended.
        for result in document.results { await result.buffer.waitUntilFinished() }
        return document.results
    }
}

@MainActor
private func failures(_ results: [EditorResult]) -> [String] {
    results.compactMap { result in
        if case .failed(let message) = result.buffer.state { return message }
        return nil
    }
}

@MainActor
@Suite("Editor routines on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct EditorRoutineMySQLTests {
    @Test(arguments: TestServer.mysqlFamily)
    func creatingAProcedureRunsNothingOfItsBody(server: TestServer) async throws {
        try await EditorOnServer.with(MySQLDriver.self, server) { editor in
            let created = try await editor.run("""
                DELIMITER //
                CREATE PROCEDURE \(editor.routine)()
                BEGIN
                  DELETE FROM \(editor.table) WHERE id = 1;
                  DELETE FROM \(editor.table) WHERE id = 2;
                END //
                DELIMITER ;
                SELECT 1;
                """)
            #expect(failures(created).isEmpty)
            #expect(created.count == 2)
            #expect(try await editor.count == 3)
            #expect(try await failures(editor.run("CALL \(editor.routine)()")).isEmpty)
            #expect(try await editor.count == 1)
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aBodyWithoutAnEndRunsNothing(server: TestServer) async throws {
        try await EditorOnServer.with(MySQLDriver.self, server) { editor in
            let results = try await editor.run("""
                DELETE FROM \(editor.table) WHERE id = 3;
                CREATE PROCEDURE \(editor.routine)() BEGIN SELECT 1; DELETE FROM \(editor.table); END;
                """)
            #expect(failures(results).count == 1)
            #expect(try await editor.count == 3)
        }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Editor routines on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct EditorRoutineSQLServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func creatingAProcedureRunsNothingOfItsBody(server: TestServer) async throws {
        try await EditorOnServer.with(SQLServerDriver.self, server) { editor in
            let created = try await editor.run("""
                DROP PROCEDURE IF EXISTS \(editor.routine);
                CREATE PROCEDURE \(editor.routine) AS
                DELETE FROM \(editor.table) WHERE id = 1;
                DELETE FROM \(editor.table) WHERE id = 2;
                GO
                SELECT 1;
                """)
            #expect(failures(created).isEmpty)
            #expect(created.count == 3)
            #expect(try await editor.count == 3)
            #expect(try await failures(editor.run("EXEC \(editor.routine)\ngo")).isEmpty)
            #expect(try await editor.count == 1)
        }
    }

    /// The variable is gone in a batch of its own, and the block is one
    /// statement.
    @Test(arguments: TestServer.sqlServerFamily)
    func statementsThatNeedEachOtherRunInOneBatch(server: TestServer) async throws {
        try await EditorOnServer.with(SQLServerDriver.self, server) { editor in
            let results = try await editor.run("""
                DECLARE @id int = 1;
                DELETE FROM \(editor.table) WHERE id = @id;
                IF 1 = 0 BEGIN DELETE FROM \(editor.table); DELETE FROM \(editor.table); END;
                SELECT id FROM \(editor.table);
                """)
            #expect(failures(results).isEmpty)
            #expect(results.count == 3)
            #expect(results.last?.buffer.rowCount == 2)
        }
    }
}
