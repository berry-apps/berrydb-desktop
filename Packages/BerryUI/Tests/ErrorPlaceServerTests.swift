import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// The errors real servers send, read as an editor tab shows them.
@MainActor
private struct ErrorOnServer {
    let failure: QueryFailure
    /// The line and column, the word marked there and what the app added
    /// behind it.
    let place: [String]

    /// Runs `script`, or only `part` of it, on a connection of its own.
    init(_ driver: any DatabaseDriver.Type, _ server: TestServer, _ script: String, selecting part: String? = nil) async throws {
        DriverRegistry.register(driver)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver.id, name: "error", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
        let document = EditorDocument(title: "Error", text: script)
        document.run(part.map { .current(selection: (script as NSString).range(of: $0)) } ?? .all, on: session)
        let isDone: Bool = await (try? until { await !document.isRunning }) != nil
        await manager.close(session.id)
        try #require(isDone)
        failure = try #require(document.failedResult?.failure)
        place = document.failurePlace.map { ["\($0.line):\($0.column)", $0.marked] + [$0.addition].compactMap(\.self) } ?? []
    }
}

@MainActor
@Suite("Errors of PostgreSQL in an editor tab", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresErrorPlaceServerTests {
    private static let table = "CREATE TEMP TABLE people (id int PRIMARY KEY, name text);\n"

    @Test(arguments: TestServer.postgresFamily)
    func theWordIsFoundInTheTextOfTheEditor(server: TestServer) async throws {
        let column = try await ErrorOnServer(PostgresDriver.self, server, Self.table + "SELECT 'Hà Nội 😀', 1;\n\nSELECT 'é😀',\n  p.nmae\nFROM people p; SELECT 3")
        #expect(column.place == ["5:3", "p.nmae"])
        #expect(column.failure.code == "42703")
        #expect(column.failure.fields?.hint?.contains("name") == true)
        #expect(try await ErrorOnServer(PostgresDriver.self, server, "SELECT 1; SELECT * FROM custmers").place == ["1:25", "custmers"])
        #expect(try await ErrorOnServer(PostgresDriver.self, server, "SELECT 1 +* 2").place == ["1:10", "+*"])
    }

    @Test(arguments: TestServer.postgresFamily)
    func aSelectionKeepsThePlaceInTheText(server: TestServer) async throws {
        let error = try await ErrorOnServer(
            PostgresDriver.self, server, "SELECT 'é';\nSELECT 1; SELECT nmae, 2", selecting: "SELECT nmae"
        )
        #expect(error.place == ["2:18", "nmae"])
    }

    /// The limit is behind a statement that ends too early, and behind one
    /// that has a limit of its own the app does not know.
    @Test(arguments: TestServer.postgresFamily)
    func theRowLimitIsNotTheUsersWord(server: TestServer) async throws {
        let unfinished = try await ErrorOnServer(PostgresDriver.self, server, "SELECT 1;\nSELECT * FROM pg_class WHERE")
        #expect(unfinished.place == ["2:24", "WHERE", "LIMIT 1000"])
        let limited = try await ErrorOnServer(PostgresDriver.self, server, "SELECT * FROM pg_class FETCH FIRST 5 ROWS ONLY")
        #expect(limited.place == ["1:43", "ONLY", "LIMIT 1000"])
    }

    /// The place is in the function then, and not in the statement.
    @Test(arguments: TestServer.postgresFamily)
    func anErrorInsideAFunctionHasNoPlace(server: TestServer) async throws {
        let error = try await ErrorOnServer(PostgresDriver.self, server, """
            CREATE FUNCTION pg_temp.f() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN (SELECT nmae FROM pg_class); END $$;
            SELECT pg_temp.f()
            """)
        #expect(error.failure.fields?.internalQuery?.contains("nmae") == true)
        #expect(error.place.isEmpty)
    }
}
