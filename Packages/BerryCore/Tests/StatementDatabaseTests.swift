import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Database of a statement in the history")
struct StatementDatabaseTests {
    @Test func aStatementThatMovedTheConnectionRanInNoOneDatabase() {
        func ran(_ before: StatementDatabase, _ after: StatementDatabase, _ reported: String? = nil) -> StatementDatabase {
            .ofStatement(before: before, after: after, reported: reported)
        }
        #expect(ran(.named("a"), .named("a")) == .named("a"))
        #expect(ran(.named("a"), .named("b")) == .unknown)
        // In doubt only since it ran, or only until the driver read it again.
        #expect(ran(.named("a"), .unknown) == .named("a"))
        #expect(ran(.unknown, .named("b"), "b") == .named("b"))
        #expect(ran(.unknown, .unknown) == .unknown)
        #expect(ran(.unknown, .none) == .unknown)
        #expect(ran(.none, .none) == .none)
    }

    private func makeSession(_ connection: RecordedConnection, driver: DriverID = .mysql, database: String? = "shop") -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: false,
            config: ConnectionConfig(driver: driver, name: "recorded", username: "ada", database: database),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    /// The database of the connection's profile is no substitute for one the
    /// server did not report.
    @Test func whatTheServerDoesNotReportIsLeftOut() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.rows("SELECT", columns: ["n"], rows: [[.int(1)]])])
        let session = makeSession(connection)
        let recorded = try await RecordedHistory.statements(of: session) {
            for (name, sql) in [("other", "SELECT 2"), (nil, "SELECT 3")] {
                connection.announceDatabase(name)
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
            }
        }
        #expect(recorded.map(\.database) == ["other", nil])
        #expect(connection.calls.allSatisfy { $0.sql?.hasPrefix("SELECT ") == true })
    }

    @Test func aWriteQuestionNamesWhereTheConnectionIs() {
        let connection = RecordedConnection(matching: .contains, replies: [])
        for driver in [DriverID.mysql, .sqlserver] {
            let session = makeSession(connection, driver: driver)
            connection.announceDatabase("other")
            #expect(WriteTarget(session: session).databaseName == "other")
            // The database that the connection was opened on is no answer.
            connection.announceDatabase(nil)
            #expect(WriteTarget(session: session).databaseName == nil)
            #expect(WriteTarget(session: session).isDatabaseUnknown)
            #expect(WriteTarget(session: session).confirmationName == "recorded")
            let bound = WriteTarget(session: session.requiring(database: "bound"))
            #expect(bound.databaseName == "bound" && !bound.isDatabaseUnknown)
        }
        // No statement moves this one.
        let postgres = WriteTarget(session: makeSession(connection, driver: .postgres))
        #expect(postgres.databaseName == "shop" && !postgres.isDatabaseUnknown)
    }

    @Test(arguments: [DriverID.mysql, .sqlserver])
    func aWriteQuestionFollowsTheUSEOfItsOwnRun(driver: DriverID) {
        let connection = RecordedConnection(matching: .contains, replies: [])
        connection.announceDatabase("shop")
        let session = makeSession(connection, driver: driver)
        func database(_ statements: String...) -> StatementDatabase {
            let target = WriteTarget(session: session, running: statements)
            #expect(!target.isDatabaseUnknown || target.databaseName == nil)
            return target.isDatabaseUnknown ? .unknown : target.databaseName.map(StatementDatabase.named) ?? StatementDatabase.none
        }
        let delete = "DELETE FROM orders"
        let quoted = driver == .mysql ? "`old ``shop`" : "[old `shop]"
        #expect(database(delete) == .named("shop"))
        #expect(database("USE archive", delete) == .named("archive"))
        #expect(database("SELECT 1", "use \(quoted);", delete, delete) == .named("old `shop"))
        #expect(database("USE a", "USE b", delete) == .named("b"))
        #expect(database(delete, "USE archive") == .named("shop"))
        #expect(database(delete, "USE archive", delete) == .unknown)
        // Whether the rest of a text runs after its USE failed is not known here.
        #expect(database("USE archive; \(delete)") == .unknown)
        #expect(database("USE archive\n\(delete)", delete) == .unknown)
        // The word alone moves nothing.
        #expect(database("DELETE FROM orders WHERE note = 'USE archive'") == .named("shop"))
        #expect(database("SELECT * FROM t OPTION (USE HINT ('x'))", delete) == .named("shop"))

        connection.announceDatabase(nil)
        #expect(database("USE archive", delete) == .named("archive"))
        #expect(database(delete, "USE archive") == .unknown)
    }

    /// What some servers run and others skip is not certain either.
    @Test func aUSEInAnExecutableCommentIsNotCertain() {
        #expect(StatementDatabase.changesDatabase("/*!40000 USE archive */", driver: .mysql))
        let connection = RecordedConnection(matching: .contains, replies: [])
        connection.announceDatabase("shop")
        let target = WriteTarget(session: makeSession(connection), running: ["/*!40000 USE archive */", "DELETE FROM orders"])
        #expect(target.isDatabaseUnknown)
    }

    /// A script can go on after a statement that failed.
    @Test(arguments: [
        (DriverID.mysql, "INSERT INTO t VALUES (1);\n", false), (DriverID.mysql, "USE archive;\nDELETE FROM t;\n", true),
        (DriverID.sqlserver, "USE archive\nGO\nDELETE FROM t\nGO\n", true), (DriverID.postgres, "\\connect archive\nDELETE FROM t;\n", true),
        (DriverID.postgres, "\\copy t FROM 'a.csv'\nDELETE FROM t;\n", false),
    ])
    func aScriptThatChangesTheDatabaseNamesNone(driver: DriverID, script: String, isUnknown: Bool) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-use-\(UUID().uuidString).sql")
        try script.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let connection = RecordedConnection(matching: .contains, replies: [])
        connection.announceDatabase("shop")
        let session = Session(
            id: UUID(), profileID: nil, isProduction: true,
            config: ConnectionConfig(driver: driver, name: "recorded", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: MySQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        let prompter = RecordingPrompter(.decline)
        _ = await QueryService.authorizeScript(named: "a.sql", byteCount: nil, file: url, on: session, presenter: prompter)
        let prompt = try #require(prompter.prompts.first)
        #expect(prompt.target.isDatabaseUnknown == isUnknown)
        #expect(prompt.target.databaseName == (isUnknown ? nil : "shop"))
        #expect(prompt.expectedTypedName == (isUnknown ? "recorded" : "shop"))
    }
}

private let statementDatabaseServers: [TestServer] = TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Every engine on which `USE` moves the connection, and PostgreSQL, which
/// stays in one database. Serialized: the databases have fixed names, and
/// FreeTDS DB-Library's message handlers are process-global.
@Suite("Database of a statement on servers", .serialized, .enabled(if: !statementDatabaseServers.isEmpty))
struct StatementDatabaseServerTests {
    private func open(_ server: TestServer, _ driver: DriverID, database: String?) async throws -> (ConnectionManager, Session) {
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        return (manager, try await manager.open(ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: database
        ), profileID: UUID()))
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
    }

    @Test(arguments: statementDatabaseServers)
    func aStatementAfterUSECarriesTheOtherDatabase(server: TestServer) async throws {
        let isMySQL = TestServer.mysqlFamily.contains { $0.label == server.label }
        let home = isMySQL ? server.database : "master"
        let (manager, session) = try await open(server, isMySQL ? .mysql : .sqlserver, database: home)
        let other = "bd_history_other"
        #expect(session.openedIn == home.map(StatementDatabase.named))
        do {
            try await run("DROP DATABASE IF EXISTS \(other)", on: session)
            try await run("CREATE DATABASE \(other)", on: session)
            let recorded = try await RecordedHistory.statements(of: session) {
                try await run("SELECT 2", on: session)
                try await run("USE \(other)", on: session)
                try await run("SELECT 3", on: session)
                try await run("CREATE TABLE t (id INT)", on: session)
                _ = try? await run("SELECT nothing FROM missing", on: session)
                try await run("USE \(home!)", on: session)
            }
            #expect(recorded.map(\.database) == [home, nil, other, other, other, nil])
        } catch {
            try? await run("DROP DATABASE IF EXISTS \(other)", on: session)
            await manager.close(session.id)
            throw error
        }
        try await run("DROP DATABASE IF EXISTS \(other)", on: session)
        await manager.close(session.id)
    }

    @Test(arguments: [TestServer.postgres].compactMap(\.self))
    func postgresShowsTheDatabaseOfTheConnection(server: TestServer) async throws {
        let (manager, session) = try await open(server, .postgres, database: server.database)
        let recorded = try await RecordedHistory.statements(of: session) { try await run("SELECT 2", on: session) }
        #expect(recorded.map(\.database) == [server.database])
        await manager.close(session.id)
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aConnectionWithoutADatabaseIsKnownToHaveNone(server: TestServer) async throws {
        let (manager, session) = try await open(server, .mysql, database: nil)
        #expect(session.openedIn == .none)
        let run = StatementRun()
        for try await _ in QueryService.execute("SELECT 2", on: session, autoLimit: nil, run: run) {}
        #expect(run.database.withLock { $0 } == .none)
        await manager.close(session.id)
    }
}
