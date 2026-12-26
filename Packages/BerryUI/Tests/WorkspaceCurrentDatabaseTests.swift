import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A workspace connected to the first of two databases of its own, which
/// hold objects of the same names with different rows, and a second
/// connection that sets them up and reads what each holds.
@MainActor
private struct TwoDatabases {
    let workspace: WorkspaceViewModel
    let session: Session
    let observer: any DriverConnection
    /// The database of the workspace's profile.
    let first: String
    let second: String

    struct Approving: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    /// `setup` gives the statements that fill one database, told its name and
    /// the name its rows carry.
    static func with(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, setup: (_ database: String, _ row: String) -> [String],
        _ body: (TwoDatabases) async throws -> Void
    ) async throws {
        DriverRegistry.register(driver)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let first = "berry_first_\(suffix)", second = "berry_second_\(suffix)"
        let observer = try await driver.init().connect(ConnectionConfig(
            driver: driver.id, name: "observer", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let store = TemporaryStoreFile()
        var failure: (any Error)?
        do {
            for sql in setup(first, "first") + setup(second, "second") { try await run(sql, on: observer) }
            let workspace = try WorkspaceViewModel(storePath: store.path)
            // No schema graph and no statistics of it: they are read on a
            // connection of their own with a prepared statement, and
            // mysql-nio 1.10.0 stops a debug build that closes a connection
            // while one runs ("Statement not closed", `MySQLQueryCommand`).
            // Remove once a mysql-nio release no longer asserts there.
            workspace.intelligenceEntitled = false
            let password = server.password
            workspace.secretReader = { kind, _ in kind == .database ? password : nil }
            await workspace.connect(profile: ConnectionProfile(
                driverID: driver.id.rawValue, name: "two-databases", host: server.host, port: server.port,
                username: server.username, database: first
            ))
            do {
                let session = try #require(workspace.session, "\(workspace.errorMessage ?? "no session")")
                try await body(TwoDatabases(
                    workspace: workspace, session: session, observer: observer, first: first, second: second
                ))
            } catch {
                failure = error
            }
            workspace.disconnect()
            await workspace.closingGraphWork?.value
        } catch {
            failure = error
        }
        for database in [first, second] {
            let sql = driver.id == .sqlserver
                ? "IF DB_ID('\(database)') IS NOT NULL BEGIN ALTER DATABASE \(database) SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE \(database) END"
                : "DROP DATABASE IF EXISTS \(database)"
            _ = try? await run(sql, on: observer)
        }
        await observer.close()
        store.remove()
        if let failure { throw failure }
    }

    @discardableResult
    static func run(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// Runs `sql` in an editor tab, as the user would.
    @discardableResult
    func runInEditor(_ sql: String) async throws -> EditorDocument {
        let document = EditorDocument(title: "Run", text: sql)
        document.run(.all, on: session, presenter: Approving())
        try await until("the editor run ended") { !document.isRunning }
        for result in document.results { #expect(result.buffer.state == .complete, "\(result.sql)") }
        return document
    }

    /// Whether `message` is the refusal for the first database while the
    /// connection is in the second.
    func isRefusal(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.contains(DriverError.databaseChanged(expected: first, current: second).localizedDescription)
    }

    func object(_ kind: SchemaObjectKind, _ name: String) throws -> SchemaObject {
        try #require(workspace.objects.first { $0.kind == kind && $0.name == name })
    }

    /// The table's tab, opened and fully loaded.
    func open(_ object: SchemaObject) async throws -> TableTabState {
        workspace.select(object)
        guard case .table(let grid)? = workspace.activeTab else { throw ConformanceFailure("no table tab opened") }
        await grid.buffer.waitUntilFinished()
        try await until("the table's columns were read") { grid.detailLoaded }
        return grid
    }

    func until(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(150)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw ConformanceFailure("never happened: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Workspace after USE on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct WorkspaceAfterUseOnSQLServerTests {
    private func withDatabases(_ server: TestServer, _ body: (TwoDatabases) async throws -> Void) async throws {
        try await TwoDatabases.with(SQLServerDriver.self, server, setup: { database, row in
            [
                "CREATE DATABASE \(database)",
                "CREATE TABLE \(database).dbo.t (id INT NOT NULL CONSTRAINT pk_t PRIMARY KEY, name NVARCHAR(50) NULL)",
                "INSERT INTO \(database).dbo.t VALUES (1, '\(row)')",
                "EXEC \(database).sys.sp_executesql N'CREATE VIEW dbo.v AS SELECT 1 AS id'",
                "EXEC \(database).sys.sp_executesql N'CREATE PROCEDURE dbo.p AS SELECT 1'",
                "EXEC \(database).sys.sp_executesql N'CREATE FUNCTION dbo.f() RETURNS INT AS BEGIN RETURN 1 END'",
                "EXEC \(database).sys.sp_executesql N'CREATE TRIGGER dbo.g ON dbo.t AFTER DELETE AS SET NOCOUNT ON'",
            ]
        }, body)
    }

    private static let everyObject = ["f", "g", "p", "t", "v"]

    private func objects(in database: String, _ databases: TwoDatabases) async throws -> [String] {
        try await TwoDatabases.run(
            "SELECT name FROM \(database).sys.objects WHERE type IN ('U', 'V', 'P', 'FN', 'TR') ORDER BY name",
            on: databases.observer
        ).compactMap { $0.first?.displayString }
    }

    private func names(in database: String, _ databases: TwoDatabases) async throws -> [BerryValue] {
        try await TwoDatabases.run("SELECT name FROM \(database).dbo.t ORDER BY id", on: databases.observer)
            .compactMap(\.first)
    }

    /// The connection for plans is there before the first one is asked for,
    /// follows the editor, and keeps out of the user's databases meanwhile,
    /// which could not be dropped otherwise.
    @Test(arguments: TestServer.sqlServerFamily)
    func aPlanIsOfTheTableInTheCurrentDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let pool = databases.workspace.planRouter.plain
            try await databases.until("the plan connection opened") { await pool.cachedSessionCount == 1 }
            func inTheirWay() async throws -> [[BerryValue]] {
                try await TwoDatabases.run(
                    "SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE program_name = 'BerryDB plan'"
                        + " AND database_id IN (DB_ID('\(databases.first)'), DB_ID('\(databases.second)'))",
                    on: databases.observer
                )
            }
            for database in [databases.first, databases.second] {
                try await databases.runInEditor("USE \(database)")
                let document = EditorDocument(title: "Plan", text: "SELECT * FROM dbo.t")

                document.explain(on: databases.session, through: databases.workspace.planRouter)
                try await databases.until("the plan arrived") { !document.isRunning }

                let xml = document.results.first?.buffer.rows.first?.first?.displayString ?? ""
                #expect(xml.contains("Database=\"[\(database)]\""))
                #expect(try await inTheirWay() == [[.int(0)]])
                #expect(await pool.cachedSessionCount == 1)
            }
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func dropLeavesTheOtherDatabaseAlone(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let listed = databases.workspace.objects
            #expect(listed.map(\.name).sorted() == Self.everyObject)
            try await databases.runInEditor("USE \(databases.second)")

            let message = await DestructiveStatementRunner.drop(
                listed, on: databases.session, presenter: TwoDatabases.Approving()
            )

            #expect(databases.isRefusal(message), "\(message ?? "dropped")")
            #expect(try await objects(in: databases.second, databases) == Self.everyObject)
            #expect(try await objects(in: databases.first, databases) == Self.everyObject)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aTabOpenedBeforeUseEditsNothingInTheOtherDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let grid = try await databases.open(try databases.object(.table, "t"))
            #expect(grid.canEdit)
            try await databases.runInEditor("USE \(databases.second)")

            grid.stageEdit(row: 0, column: 1, text: "edited")
            await grid.save(on: databases.session)

            #expect(databases.isRefusal(grid.applyError), "\(grid.applyError ?? "saved")")
            #expect(grid.pendingCount == 1)
            #expect(try await names(in: databases.second, databases) == [.text("second")])
            #expect(try await names(in: databases.first, databases) == [.text("first")])
            #expect(try await TwoDatabases.run("SELECT @@TRANCOUNT", on: databases.session.connection) == [[.int(0)]])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func truncateEmptiesNothingInTheOtherDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let table = try databases.object(.table, "t")
            try await databases.runInEditor("USE \(databases.second)")

            databases.workspace.truncate(table)
            try await databases.until("the truncate ended") { databases.workspace.quickActionError != nil }

            #expect(databases.workspace.quickActionError?.contains(databases.second) == true)
            #expect(try await names(in: databases.second, databases) == [.text("second")])
            #expect(try await names(in: databases.first, databases) == [.text("first")])
        }
    }

    /// After a refusal the sidebar lists the database the connection is in,
    /// and the same actions then work there.
    @Test(arguments: TestServer.sqlServerFamily)
    func theListFollowsARefusal(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let workspace = databases.workspace
            let before = try databases.object(.table, "t")
            #expect(workspace.listedDatabase == databases.first)
            let first = try await databases.open(before)
            try await databases.runInEditor("USE \(databases.second)")

            first.reload(session: databases.session)
            try await databases.until("the list was read again") { workspace.listedDatabase == databases.second }
            guard case .failed(let message) = first.buffer.state else {
                Issue.record("the grid read the other database")
                return
            }
            #expect(message.contains(databases.first))
            #expect(message.contains(databases.second))

            let second = try await databases.open(try databases.object(.table, "t"))
            #expect(second.buffer.rows == [[.int(1), .text("second")]])
            #expect(workspace.tabs.count == 2)
            second.stageEdit(row: 0, column: 1, text: "edited")
            await second.save(on: databases.session)
            #expect(second.applyError == nil)
            #expect(try await names(in: databases.second, databases) == [.text("edited")])
            #expect(try await names(in: databases.first, databases) == [.text("first")])

            try await databases.runInEditor("USE \(databases.first)")
            first.reload(session: databases.session)
            await first.buffer.waitUntilFinished()
            #expect(first.buffer.rows == [[.int(1), .text("first")]])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func theListFollowsAnEditorRun(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            try await databases.runInEditor("USE \(databases.second)")
            databases.workspace.refreshAfterDatabaseChange()
            try await databases.until("the list was read again") {
                databases.workspace.listedDatabase == databases.second
            }
            let message = await DestructiveStatementRunner.drop(
                databases.workspace.objects, on: databases.session, presenter: TwoDatabases.Approving()
            )
            #expect(message == nil)
            #expect(try await objects(in: databases.second, databases) == [])
            #expect(try await objects(in: databases.first, databases) == Self.everyObject)
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aDesignMadeBeforeUseCreatesNothingInTheOtherDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let design = TableDesign(
                name: "designed", database: "dbo", columns: [ColumnDesign(name: "id", type: "INT")],
                catalog: databases.workspace.listedDatabase
            )
            try await databases.runInEditor("USE \(databases.second)")

            let error = await databases.workspace.applyTableDesign(design)
            #expect(databases.isRefusal(error), "\(error ?? "applied")")
            #expect(try await objects(in: databases.second, databases) == Self.everyObject)
            #expect(try await objects(in: databases.first, databases) == Self.everyObject)

            try await databases.runInEditor("USE \(databases.first)")
            #expect(await databases.workspace.applyTableDesign(design) == nil)
            #expect(try await objects(in: databases.second, databases) == Self.everyObject)
            #expect(try await objects(in: databases.first, databases) != Self.everyObject)
        }
    }

    /// The first name part was ignored, so the edit went to the current
    /// database's table.
    @Test(arguments: TestServer.sqlServerFamily)
    func rowsOfAnotherDatabaseReadByFullNameAreNotEditable(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let document = try await databases.runInEditor("SELECT * FROM \(databases.second).dbo.t")
            let result = try #require(document.results.first)
            await result.editing.resolve(
                sql: result.sql, buffer: result.buffer, objects: databases.workspace.objects,
                catalog: databases.workspace.catalog
            )
            #expect(result.buffer.rows == [[.int(1), .text("second")]])
            #expect(!result.editing.canEdit)
            #expect(!result.editing.canInsert)
        }
    }

    private func columnCount(in database: String, _ databases: TwoDatabases) async throws -> Int {
        try await TwoDatabases.run(
            "SELECT name FROM \(database).sys.columns WHERE object_id = OBJECT_ID('\(database).dbo.t')",
            on: databases.observer
        ).count
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anAlterDesignerOpenedBeforeUseAltersNothingInTheOtherDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let original = try #require(await databases.workspace.tableDesign(of: try databases.object(.table, "t")))
            try await databases.runInEditor("USE \(databases.second)")

            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT", isNullable: true, isPrimaryKey: false))
            let error = await databases.workspace.applyAlteration(original: original, edited: edited)
            #expect(databases.isRefusal(error), "\(error ?? "applied")")
            #expect(try await columnCount(in: databases.first, databases) == 2)
            #expect(try await columnCount(in: databases.second, databases) == 2)

            try await databases.runInEditor("USE \(databases.first)")
            #expect(await databases.workspace.applyAlteration(original: original, edited: edited) == nil)
            #expect(try await columnCount(in: databases.first, databases) == 3)
            #expect(try await columnCount(in: databases.second, databases) == 2)
        }
    }
}

@MainActor
@Suite("Workspace after USE on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct WorkspaceAfterUseOnMySQLTests {
    private func withDatabases(_ server: TestServer, _ body: (TwoDatabases) async throws -> Void) async throws {
        try await TwoDatabases.with(MySQLDriver.self, server, setup: { database, row in
            [
                "CREATE DATABASE \(database)",
                "CREATE TABLE \(database).t (id INT PRIMARY KEY, name VARCHAR(50))",
                "INSERT INTO \(database).t VALUES (1, '\(row)')",
            ]
        }, body)
    }

    private func names(in database: String, _ databases: TwoDatabases, table: String = "t") async throws -> [BerryValue] {
        try await TwoDatabases.run("SELECT name FROM \(database).\(table) ORDER BY id", on: databases.observer)
            .compactMap(\.first)
    }

    /// The result at `index`, resolved against the sidebar's list as
    /// the editor tab does.
    private func resolved(_ document: EditorDocument, at index: Int, _ databases: TwoDatabases) async throws -> EditorResult {
        let result = document.results[index]
        await result.editing.resolve(
            sql: result.sql, buffer: result.buffer, objects: databases.workspace.objects,
            catalog: databases.workspace.catalog
        )
        return result
    }

    /// The sidebar still lists the first database, so the bare name in the
    /// statement was matched with its table of the same name.
    @Test(arguments: TestServer.mysqlFamily)
    func rowsReadAfterUseAreNotEditedInTheListedDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let document = try await databases.runInEditor("USE \(databases.second); SELECT * FROM t")
            let result = try await resolved(document, at: 1, databases)
            #expect(result.buffer.rows == [[.int(1), .text("second")]])

            result.editing.stageEdit(row: 0, column: 1, text: "edited")
            #expect(result.editing.pendingCount == 0)
            result.editing.openReview(session: databases.session, rowLimit: QueryService.defaultAutoLimit)
            #expect(result.editing.staging.review == nil)
        }
    }

    /// The sidebar's own statements carry the database, so they keep working
    /// on the listed one, and the rows become editable once theirs is listed.
    @Test(arguments: TestServer.mysqlFamily)
    func theSidebarReachesItsObjectsAndFollows(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            let workspace = databases.workspace
            let first = try await databases.open(try databases.object(.table, "t"))
            let document = try await databases.runInEditor("USE \(databases.second); SELECT * FROM t")

            first.reload(session: databases.session)
            await first.buffer.waitUntilFinished()
            #expect(first.buffer.rows == [[.int(1), .text("first")]])
            first.stageEdit(row: 0, column: 1, text: "edited")
            await first.save(on: databases.session)
            #expect(first.applyError == nil)
            #expect(try await names(in: databases.first, databases) == [.text("edited")])
            #expect(try await names(in: databases.second, databases) == [.text("second")])

            workspace.refreshAfterDatabaseChange()
            try await databases.until("the list was read again") { workspace.listedDatabase == databases.second }
            let result = try await resolved(document, at: 1, databases)
            #expect(result.editing.canEdit)
            #expect(result.editing.requiredDatabase == databases.second)
        }
    }

    /// A new table's statement names no database, so it would land in
    /// whichever one the connection is in by then.
    @Test(arguments: TestServer.mysqlFamily)
    func aDesignMadeBeforeUseCreatesNothingInTheOtherDatabase(server: TestServer) async throws {
        try await withDatabases(server) { databases in
            func created() async throws -> [[BerryValue]] {
                try await TwoDatabases.run(
                    "SELECT table_schema FROM information_schema.tables WHERE table_name = 'designed'"
                        + " AND table_schema IN ('\(databases.first)', '\(databases.second)')",
                    on: databases.observer
                )
            }
            let design = TableDesign(
                name: "designed", columns: [ColumnDesign(name: "id", type: "INT")],
                catalog: databases.workspace.listedDatabase
            )
            try await databases.runInEditor("USE \(databases.second)")

            let error = await databases.workspace.applyTableDesign(design)
            #expect(databases.isRefusal(error), "\(error ?? "applied")")
            #expect(try await created() == [])

            try await databases.runInEditor("USE \(databases.first)")
            #expect(await databases.workspace.applyTableDesign(design) == nil)
            #expect(try await created() == [[.text(databases.first)]])
        }
    }
}
