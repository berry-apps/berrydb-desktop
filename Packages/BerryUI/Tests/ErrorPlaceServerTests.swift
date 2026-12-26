import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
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
    /// The statement and the place in it that the editor marks.
    let marks: [String]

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
        marks = marked(in: document)
        var found: [String] = []
        if let place = document.failurePlace {
            found = [place.column.map { "\(place.line):\($0)" } ?? "\(place.line)", place.marked]
            if let addition = place.addition { found.append(addition) }
        }
        place = found
    }
}

/// Statements that fail with a value in them, and what the assistant would
/// get of them and of the server's words. `table` creates `people` with a
/// number and a unique name.
@MainActor
private func expectNoValueSent(_ driver: any DatabaseDriver.Type, _ server: TestServer, table: String, name: String = "people") async throws {
    // MySQL has no `int` to cast to, and MariaDB takes it and reads a text as 0.
    let type = driver.id == .mysql ? "nothing" : "int"
    for statement in [
        "INSERT INTO people VALUES ('O'Zqann', 'x')", "INSERT INTO people VALUES ('Zqann', 'x')",
        "INSERT INTO people VALUES (1, 'Zqann'), (2, 'Zqann')", "SELECT * FROM people WHERE name = Zqann",
        "SELECT * FROM people WHERE name = 'the Zqann' Zqlee'", "SELECT id FROM people WHERE nmae = 'Zqann'",
        "INSERT INTO people VALUES (1, \"Zqann\", 5)", "SELECT CAST('Zqann ''n'' Zqlee' AS int) FROM people WHERE nmae = 0xDEADBEEF",
        "SELECT CAST('Zqann, (Zqlee)' AS \(type)) + CAST(\"Zqann\" AS \(type))",
    ] {
        let statement = statement.replacingOccurrences(of: "people", with: name)
        let failure = try await ErrorOnServer(driver, server, table + statement).failure
        let question = ErrorQuestion(
            statement: statement, language: .sql(driver.id), engine: "", failure: failure, names: [name, "id", "name"]
        )
        let text = try #require(await question.content(.fix)?.text)
        #expect(!["zqann", "zqlee", "deadbeef"].contains(where: text.lowercased().contains), "\(failure)\n\(text)")
        #expect(failure.code.map { text.contains("Code: \($0)") } ?? true, "\(text)")
    }
}

/// How a statement that waits on the server ends.
private enum Ending: CaseIterable { case stop, lostConnection }

/// What is marked after `wait` was ended. `id` reads the number of the
/// connection, `running` has a row while the one with it waits, and `kill`
/// ends that one.
@MainActor
private func expectNoMark(
    _ driver: any DatabaseDriver.Type, _ server: TestServer, _ ending: Ending, id: String, wait: String,
    running: @escaping @Sendable (String) -> String, kill: (String) -> String
) async throws {
    DriverRegistry.register(driver)
    let manager = ConnectionManager()
    func open() async throws -> Session {
        try await manager.open(ConnectionConfig(
            driver: driver.id, name: "end", host: server.host, port: server.port, username: server.username,
            password: server.password, database: server.database
        ))
    }
    let session = try await open(), other = try await open()
    let document = EditorDocument(title: "End", text: "SELECT \(id);\n\(wait)")
    document.run(.all, on: session)
    try? await until { await document.results.count == 2 }
    let number = document.results.first?.buffer.rows.first?.first?.displayString ?? "", observer = other.connection
    let query = running(number)
    try await until { (try? await rows(query, on: observer))?.isEmpty == false }
    switch ending {
    case .stop: document.cancel()
    case .lostConnection:
        let killer = EditorDocument(title: "Kill", text: kill(number))
        killer.run(.all, on: other, presenter: GateTestPrompter(.approve))
        try? await until { await !killer.isRunning }
        #expect(killer.results.map(\.buffer.state) == [.complete], "\(kill(number)): \(String(describing: killer.failedResult?.failure))")
    }
    try? await until { await !document.isRunning }
    for session in [session, other] { await manager.close(session.id) }
    switch ending {
    case .stop: #expect(document.results.last?.buffer.state == .cancelled)
    case .lostConnection: #expect(document.failedResult?.failure?.isConnectionLost == true, "\(String(describing: document.failedResult?.failure))")
    }
    #expect(marked(in: document).isEmpty)
}

@MainActor
@Suite("Errors of PostgreSQL in an editor tab", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresErrorPlaceServerTests {
    @Test(arguments: TestServer.postgresFamily)
    func noValueIsSentToTheAssistant(server: TestServer) async throws {
        try await expectNoValueSent(PostgresDriver.self, server, table: "CREATE TEMP TABLE people (id int, name varchar(40) UNIQUE);\n")
    }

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

    /// The limit is behind a statement that ends too early.
    @Test(arguments: TestServer.postgresFamily)
    func theRowLimitIsNotTheUsersWord(server: TestServer) async throws {
        let unfinished = try await ErrorOnServer(PostgresDriver.self, server, "SELECT 1;\nSELECT * FROM pg_class WHERE")
        #expect(unfinished.place == ["2:24", "WHERE", "LIMIT 1000"])
    }

    /// `aclitem` has no binary form, and neither has an array of it. The driver
    /// reads them as text, except where the server refused a function's result
    /// in an open transaction, which has ended then. The cast the advice names
    /// returns the rows, so the error is the division's.
    @Test(arguments: TestServer.postgresFamily)
    func aColumnThatHasToBeCastSaysHow(server: TestServer) async throws {
        func failure(_ script: String) async throws -> QueryFailure { try await ErrorOnServer(PostgresDriver.self, server, script).failure }
        let hidden = "CREATE TEMP VIEW rights AS SELECT makeaclitem(10, 10, 'SELECT', false) AS one;\n"
        #expect(try await failure("\(hidden) SELECT * FROM rights; SELECT 1 / 0").code == "22012")
        let error = try await failure("\(hidden) BEGIN; SELECT * FROM rights")
        #expect(error.advice?.contains("relacl::text[]") == true, "\(error)")
        #expect(try await failure("SELECT relacl::text[] FROM pg_class; SELECT 1 / 0").code == "22012")
        let missing = try await failure("SELECT no_such_function(1)")
        #expect(missing.code == "42883" && missing.advice == nil)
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
        #expect(error.marks == ["SELECT pg_temp.f()"])
    }

    @Test(arguments: TestServer.postgresFamily)
    func theEditorMarksThePlace(server: TestServer) async throws {
        let third = "SELECT 'Hà Nội 😀',\n  p.nmae\nFROM people p"
        let script = Self.table + "SELECT 'é😀';\n\(third);\nSELECT 4;\nSELECT 5"
        #expect(try await ErrorOnServer(PostgresDriver.self, server, script).marks == [third, "p.nmae"])
        let part = try await ErrorOnServer(PostgresDriver.self, server, "SELECT 'é😀';\nSELECT 1; SELECT nmae, 2", selecting: "SELECT nmae")
        #expect(part.marks == ["SELECT nmae", "nmae"])
        let limited = try await ErrorOnServer(PostgresDriver.self, server, "SELECT 'é😀';\nSELECT * FROM pg_class WHERE")
        #expect(limited.marks == ["SELECT * FROM pg_class WHERE", "WHERE"])
        let divided = try await ErrorOnServer(PostgresDriver.self, server, "SELECT 1; SELECT 1 / 0")
        #expect(divided.marks == ["SELECT 1 / 0"])
        let late = try await ErrorOnServer(PostgresDriver.self, server, "SET statement_timeout = 50; SELECT pg_sleep(30)")
        #expect(late.failure.code == "57014" && late.marks.isEmpty)
    }

    @Test(arguments: TestServer.postgresFamily, Ending.allCases)
    fileprivate func aStoppedStatementAndALostConnectionAreNotMarked(server: TestServer, ending: Ending) async throws {
        try await expectNoMark(
            PostgresDriver.self, server, ending, id: "pg_backend_pid()", wait: "SELECT pg_sleep(30)",
            running: { "SELECT pid FROM pg_stat_activity WHERE pid = \($0) AND state = 'active' AND query LIKE '%pg_sleep%'" }
        ) { "SELECT pg_terminate_backend(\($0))" }
    }
}

@MainActor
@Suite("Errors of MySQL and MariaDB in an editor tab", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLErrorPlaceServerTests {
    @Test(arguments: TestServer.mysqlFamily)
    func noValueIsSentToTheAssistant(server: TestServer) async throws {
        try await expectNoValueSent(MySQLDriver.self, server, table: "CREATE TEMPORARY TABLE people (id int, name varchar(40) UNIQUE);\n")
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theNumberAndTheWordAreShown(server: TestServer) async throws {
        func error(_ script: String) async throws -> ErrorOnServer { try await ErrorOnServer(MySQLDriver.self, server, script) }
        let table = "CREATE TEMPORARY TABLE people (id int PRIMARY KEY, name text);\n"

        let syntax = try await error("SELECT 'Hà Nội';\n\nSELECT 'é',\n 'it''s'\nFORM information_schema.tables WHERE table_name = 'x'")
        #expect(syntax.place == ["5:1", "FORM"] || syntax.place == ["5:6", "information_schema.tables"], "\(syntax.place)")
        #expect(syntax.failure.code == "1064" && syntax.failure.fields?.sqlState == "42000")
        #expect(!syntax.failure.message.contains("MySQL error"))
        #expect(try await error("SELECT * FROM information_schema.tables WHERE").place == ["1:41", "WHERE", "LIMIT 1000"])

        let column = try await error(table + "SELECT id,\n  nmae FROM people")
        #expect(column.place == ["3:3", "nmae"] && column.failure.code == "1054", "\(column.place)")
        let missing = try await error("SELECT 1; SELECT * FROM custmers")
        #expect(missing.place == ["1:25", "custmers"] && missing.failure.code == "1146", "\(missing.place)")

        let made = "berry_made_\(UUID().uuidString.prefix(8))"
        let inside = try await error("""
            DELIMITER //
            CREATE PROCEDURE \(made)() BEGIN SET @s = 'SELECT 1 +'; PREPARE q FROM @s; END//
            DELIMITER ;
            CALL \(made)();
            """)
        #expect(inside.place.isEmpty && inside.failure.code == "1064", "\(inside.place) \(inside.failure)")
        #expect(inside.marks == ["CALL \(made)()"], "\(inside.marks)")
        _ = try? await error("DROP PROCEDURE \(made); SELECT * FROM custmers")

        let duplicate = try await error(table + "INSERT INTO people VALUES (1, 'a'), (1, 'b')")
        #expect(duplicate.place.isEmpty && duplicate.failure.code == "1062" && duplicate.failure.fields?.sqlState == "23000")
        #expect(duplicate.marks == ["INSERT INTO people VALUES (1, 'a'), (1, 'b')"])
    }

    @Test(arguments: TestServer.mysqlFamily)
    func theEditorMarksThePlaceOrTheLine(server: TestServer) async throws {
        let word = try await ErrorOnServer(MySQLDriver.self, server, "SELECT 'é😀'; SELECT 'Hà Nội 😀',\n  id FROM custmers; SELECT 3")
        #expect(word.marks == ["SELECT 'Hà Nội 😀',\n  id FROM custmers", "custmers"], "\(word.marks)")
        // The server quotes 80 characters, which stand here twice.
        let same = "(1 1 + 2222222222 + 3333333333 + 4444444444 + 5555555555 + 6666666666 + 7777777777 + 8888888888)"
        let line = try await ErrorOnServer(MySQLDriver.self, server, "SELECT 'é😀'; SELECT 0,\n  \(same), \(same),\n  3; SELECT 3")
        #expect(line.place == ["2", ""], "\(line.place) \(line.failure.message)")
        #expect(line.marks == ["SELECT 0,\n  \(same), \(same),\n  3", "\(same), \(same),"], "\(line.marks)")
    }

    /// Not a lost connection: when one ends during a prepared statement,
    /// mysql-nio 1.10.0 stops a debug build ("Statement not closed",
    /// `MySQLQueryCommand`). Add it once a release no longer asserts there.
    /// `MySQLLostConnectionLiveTests` has the error it gives.
    @Test(arguments: TestServer.mysqlFamily, [Ending.stop])
    fileprivate func aStoppedStatementAndALostConnectionAreNotMarked(server: TestServer, ending: Ending) async throws {
        try await expectNoMark(
            MySQLDriver.self, server, ending, id: "CONNECTION_ID()", wait: "SELECT SLEEP(30)",
            running: { "SELECT ID FROM information_schema.PROCESSLIST WHERE ID = \($0) AND INFO LIKE '%SLEEP%'" }
        ) { "KILL \($0)" }
    }
}

@MainActor
@Suite("Errors of SQL Server in an editor tab", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerErrorPlaceServerTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func noValueIsSentToTheAssistant(server: TestServer) async throws {
        try await expectNoValueSent(
            SQLServerDriver.self, server, table: "CREATE TABLE #people (id int, name varchar(40) UNIQUE);\n", name: "#people"
        )
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theNumberAndTheWordAreShown(server: TestServer) async throws {
        func error(_ script: String) async throws -> ErrorOnServer { try await ErrorOnServer(SQLServerDriver.self, server, script) }

        let column = try await error("SELECT N'Hà Nội';\n\nSELECT name,\n  nmae\nFROM sys.objects")
        #expect(column.place == ["4:3", "nmae"], "\(column.place)")
        let fields = try #require(column.failure.fields)
        #expect(column.failure.code == "207" && fields.severity == 16 && fields.state == 1 && fields.procedure == nil)

        let missing = try await error("SELECT 1; SELECT * FROM custmers")
        #expect(missing.place == ["1:25", "custmers"] && missing.failure.code == "208", "\(missing.place)")
        let syntax = try await error("SELECT 1\nFROM sys.objects\nWHERE )")
        #expect(syntax.place == ["3:7", ")"] && syntax.failure.code == "102", "\(syntax.place)")
        let unfinished = try await error("SELECT * FROM sys.objects WHERE")
        #expect(unfinished.place.prefix(2) == ["1:27", "WHERE"] && unfinished.place.last?.hasPrefix("ORDER BY") == true, "\(unfinished.place)")
        for (script, place) in [
            ("SELECT name, order FROM sys.objects", ["1:14", "order"]),
            ("SELECT name FROM sys.objects WHERE order = 5", ["1:36", "order"]),
            ("SELECT 1 AS offset ORDER BY", ["1:26", "BY", "OFFSET 0 ROWS FETCH NEXT 1000 ROWS ONLY"]),
        ] {
            let word = try await error(script)
            #expect(word.place == place, "\(word.place) \(word.failure.message)")
        }
        let divided = try await error("SELECT 1;\n\nSELECT 1 / 0")
        #expect(divided.place == ["3", ""] && divided.failure.code == "8134", "\(divided.place)")
        let line = try await error("SELECT N'é😀'; SELECT 1,\n  1 / 0\nFROM sys.objects; SELECT 3")
        #expect(line.marks.first == "SELECT 1,\n  1 / 0\nFROM sys.objects", "\(line.marks)")
        // The server names the line the statement starts on or the one of
        // the division.
        #expect(line.marks.last == "SELECT 1," || line.marks.last == "1 / 0", "\(line.marks)")
        #expect(column.marks == ["SELECT name,\n  nmae\nFROM sys.objects", "nmae"])

        // The line is one of the text that runs, and no procedure is named.
        for script in ["SELECT 1;\n\nEXEC (N'SELECT 1 / 0')", "EXEC sp_executesql N'\n\nSELECT nmae FROM sys.objects'"] {
            let inner = try await error(script)
            #expect(inner.place.isEmpty && inner.failure.fields?.procedure == nil, "\(inner.place) \(inner.failure)")
            #expect(inner.marks.count == 1 && inner.marks.first?.hasPrefix("EXEC") == true, "\(inner.marks)")
        }
    }

    @Test(arguments: TestServer.sqlServerFamily, Ending.allCases)
    fileprivate func aStoppedStatementAndALostConnectionAreNotMarked(server: TestServer, ending: Ending) async throws {
        try await expectNoMark(
            SQLServerDriver.self, server, ending, id: "@@SPID", wait: "WAITFOR DELAY '00:00:30'",
            running: { "SELECT session_id FROM sys.dm_exec_requests WHERE session_id = \($0) AND wait_type = 'WAITFOR'" }
        ) { "KILL \($0)" }
    }

    /// The reason comes before "See previous errors", and an error in a
    /// procedure names it.
    @Test(arguments: TestServer.sqlServerFamily)
    func theReasonIsShown(server: TestServer) async throws {
        let key = try await ErrorOnServer(
            SQLServerDriver.self, server, "CREATE TABLE berry_error_child (id int REFERENCES berry_error_missing (id))"
        )
        #expect(key.failure.code == "1767")
        #expect(key.failure.message.contains("berry_error_missing"))

        let inside = try await ErrorOnServer(SQLServerDriver.self, server, "EXEC sp_rename 'berry_error_missing', 'x'")
        #expect(inside.failure.fields?.procedure == "sp_rename")
        #expect((inside.failure.fields?.procedureLine ?? 0) > 0)
        #expect(inside.place.isEmpty)
    }
}
