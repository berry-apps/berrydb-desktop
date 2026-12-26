import BerryDataSourceKit
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryDriverMongo
@testable import BerryUI

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Database workspace switching", .serialized)
struct DatabaseWorkspaceTests {
    @Test func workspaceIdentitySurvivesRestorationAndSeparatesDatabases() throws {
        let profileID = UUID()
        let source = DatabaseWorkspaceTarget(profileID: profileID, database: "source")
        let target = DatabaseWorkspaceTarget(profileID: profileID, database: "target")
        let other = DatabaseWorkspaceTarget(profileID: UUID(), database: source.database)
        let decoded = try JSONDecoder().decode(DatabaseWorkspaceTarget.self, from: JSONEncoder().encode(source))

        #expect(decoded == source)
        #expect(Set([source, target, other]).count == 3)
        // A second window for the same database is a window of its own.
        #expect(DatabaseWorkspaceTarget(profileID: profileID, database: "source") != source)
    }

    @Test func onlyAnExplicitOpenAuthorizesOneInitialConnection() throws {
        let target = DatabaseWorkspaceTarget(profileID: UUID(), database: "target")
        let restored = try JSONDecoder().decode(DatabaseWorkspaceTarget.self, from: JSONEncoder().encode(target))

        #expect(!restored.consumeInitialConnectionAuthorization())
        target.authorizeInitialConnection()
        #expect(target.consumeInitialConnectionAuthorization())
        #expect(!restored.consumeInitialConnectionAuthorization())
    }

    @Test(.enabled(if: !TestServer.postgresFamily.isEmpty), arguments: TestServer.postgresFamily)
    func postgresKeepsQueriesInTheirWorkspace(server: TestServer) async throws {
        try await exerciseSwitch(PostgresDriver.self, server, sql: "SELECT current_database()", deleteFromTarget: false)
    }

    @Test(.enabled(if: !TestServer.mysqlFamily.isEmpty), arguments: TestServer.mysqlFamily)
    func mysqlKeepsQueriesInTheirWorkspace(server: TestServer) async throws {
        try await exerciseSwitch(MySQLDriver.self, server, sql: "SELECT DATABASE()", deleteFromTarget: true)
    }

    @Test(.enabled(if: !TestServer.sqlServerFamily.isEmpty), arguments: TestServer.sqlServerFamily)
    func sqlServerKeepsQueriesInTheirWorkspace(server: TestServer) async throws {
        try await exerciseSwitch(SQLServerDriver.self, server, sql: "SELECT DB_NAME()", deleteFromTarget: true)
    }

    /// MongoDB has a database as long as it has a
    /// collection, and the account stays that of the saved connection.
    @Test(.enabled(if: !TestServer.mongoFamily.isEmpty), arguments: TestServer.mongoFamily)
    func mongoOpensADatabaseOfTheServer(server: TestServer) async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let destination = Self.newName()
        let writer = try MongoWireClient(config: config(.mongodb, server))
        try await writer.connect()
        let row = BerryDocument.object([("_id", .int(1))])
        _ = try await writer.insert(database: destination, collection: "orders", document: row)
        var failure: (any Error)?
        do {
            try await withWindows(2, .mongodb, server) { profile, windows in
                let source = windows[0], target = windows[1]
                await source.connect(profile: profile)
                #expect(source.hasDatabaseList, "\(source.errorMessage ?? "no session")")
                let listed = try await source.databasesOfServer()
                #expect(listed.contains(where: { $0.name == destination && !$0.isSystem }))
                #expect(listed.contains(where: { $0.name == "admin" && $0.isSystem }))

                let selection = DatabaseWorkspaceTarget(profileID: profile.id, database: destination)
                await target.connectDatabaseWorkspace(selection)
                #expect(target.shownDatabaseName == destination && target.collections.map(\.name) == ["orders"])
                #expect(WorkspaceViewModel.workspace(on: selection) === target)

                _ = try await writer.runCommand(.object([("dropDatabase", .int(1))]), database: destination)
                try await target.refreshCollections()
                try await until { await target.lostDatabase == destination }
            }
        } catch {
            failure = error
        }
        _ = try? await writer.runCommand(.object([("dropDatabase", .int(1))]), database: destination)
        await writer.close()
        if let failure { throw failure }
    }

    private static func removal(of name: String, on driver: DriverID) -> String {
        switch driver {
        case .sqlserver:
            "IF DB_ID('\(name)') IS NOT NULL BEGIN ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE \(name) END"
        case .postgres: "DROP DATABASE IF EXISTS \(name) WITH (FORCE)"
        default: "DROP DATABASE IF EXISTS \(name)"
        }
    }

    private static func newName() -> String { "berry_window_\(UUID().uuidString.prefix(8).lowercased())" }

    private func config(_ driver: DriverID, _ server: TestServer) -> ConnectionConfig {
        ConnectionConfig(
            driver: driver, name: "observer", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database,
            tlsMode: driver == .sqlserver ? .prefer : .disable
        )
    }

    /// Runs `body` with a saved production connection to `server` and as many
    /// windows on its store, none of them connected.
    private func withWindows(
        _ count: Int, _ driver: DriverID, _ server: TestServer,
        _ body: (ConnectionProfile, [WorkspaceViewModel]) async throws -> Void
    ) async throws {
        let file = TemporaryStoreFile()
        let profile = ConnectionProfile(
            driverID: driver.rawValue, name: "Switch test", envColor: "production",
            host: server.host, port: server.port, username: server.username, database: server.database,
            tlsMode: config(driver, server).tlsMode.rawValue, historyEnabled: false
        )
        try BerryStore(path: file.path).save(profile)
        let password = server.password
        var windows: [WorkspaceViewModel] = []
        var failure: (any Error)?
        do {
            for _ in 0..<count {
                let window = try WorkspaceViewModel(storePath: file.path)
                // Without the schema graph: see `TwoDatabases`.
                window.intelligenceEntitled = false
                window.secretReader = { kind, _ in kind == .database ? password : nil }
                windows.append(window)
            }
            try await body(profile, windows)
        } catch {
            failure = error
        }
        for window in windows {
            window.disconnect()
            window.closeWorkspace()
            await window.closingGraphWork?.value
        }
        file.remove()
        if let failure { throw failure }
    }

    private func run(_ sql: String, on connection: any DriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    /// Windows for two databases of a real server. The test makes and removes
    /// the second one.
    private func exerciseSwitch(
        _ driver: any DatabaseDriver.Type, _ server: TestServer, sql: String, deleteFromTarget: Bool
    ) async throws {
        DriverRegistry.register(driver)
        let destination = Self.newName()
        let observer = try await driver.init().connect(config(driver.id, server))
        var failure: (any Error)?
        do {
            try await run("CREATE DATABASE \(destination)", on: observer)
            try await withWindows(3, driver.id, server) { profile, windows in
                try await exerciseSwitch(
                    of: profile, to: destination, sql: sql, deleteFromTarget: deleteFromTarget,
                    source: windows[0], target: windows[1], reopened: windows[2]
                )
            }
        } catch {
            failure = error
        }
        _ = try? await run(Self.removal(of: destination, on: driver.id), on: observer)
        await observer.close()
        if let failure { throw failure }
    }

    private func exerciseSwitch(
        of profile: ConnectionProfile, to destination: String, sql: String, deleteFromTarget: Bool,
        source: WorkspaceViewModel, target: WorkspaceViewModel, reopened: WorkspaceViewModel
    ) async throws {
        let store = try #require(source.store)

        await source.connect(profile: profile)
        let sourceSession = try #require(source.session)
        let sourceDatabase = try #require(source.shownDatabaseName)
        let listed = try await source.databasesOfServer()
        #expect(listed.contains(where: { $0.name == destination && !$0.isSystem }))
        source.newEditorTab(text: sql, title: "Source query")
        guard case .editor(let original) = source.activeTab else {
            Issue.record("Expected the original SQL tab")
            return
        }
        source.persistEditor(original)
        source.saveSavedQuery(name: "From source", sql: "SELECT 1", folder: nil, global: false)

        let selection = DatabaseWorkspaceTarget(profileID: profile.id, database: destination)
        await target.connectDatabaseWorkspace(selection)
        let targetSession = try #require(target.session)
        #expect(targetSession.id != sourceSession.id)
        #expect(target.isProductionSession)
        #expect(!targetSession.recordHistory)
        #expect(target.shownDatabaseName == destination)
        #expect(target.otherDatabase == destination && target.schemaProfileID == nil)
        #expect(target.tabs.isEmpty)
        let sourceQueries = target.loadSavedQueries()
        #expect(sourceQueries.map(\.name) == ["From source"])
        #expect(WorkspaceViewModel.workspace(on: selection) === target)
        #expect(try store.allProfiles().map(\.database) == [profile.database])

        target.newEditorTab(text: sql, title: "Target query")
        guard case .editor(let selected) = target.activeTab else {
            Issue.record("Expected a SQL tab for the target database")
            return
        }
        target.persistEditor(selected)
        target.runFocusedEditor(all: true)
        source.runFocusedEditor(all: true)
        try await assertDatabase(destination, in: selected)
        try await assertDatabase(sourceDatabase, in: original)

        target.saveSavedQuery(name: "From target", sql: sql, folder: nil, global: false)
        let sharedQuery = try #require(source.loadSavedQueries().first { $0.name == "From target" })
        #expect(sharedQuery.profileID == profile.id)
        selected.text = "SELECT 2"
        let updated = target.updateLinkedSavedQuery()
        #expect(updated)
        target.renameSavedQuery(id: sharedQuery.id, to: "Shared query")
        let updatedSharedQuery = source.loadSavedQueries().first { $0.id == sharedQuery.id }
        #expect(updatedSharedQuery?.name == "Shared query")
        #expect(updatedSharedQuery?.sql == "SELECT 2")

        let detached = source.detachedTarget(source.detachTab("editor:\(original.id.uuidString)"))
        #expect(WorkspaceViewModel.workspace(for: detached) === source)

        await reopened.connectDatabaseWorkspace(selection)
        // The text is still open in the other window.
        #expect(reopened.shownDatabaseName == destination && reopened.tabs.isEmpty)

        let missing = DatabaseWorkspaceTarget(profileID: profile.id, database: "missing_\(UUID().uuidString)")
        await reopened.connectDatabaseWorkspace(missing)
        #expect(reopened.errorMessage != nil)
        #expect(source.session?.id == sourceSession.id)
        #expect(target.session?.id == targetSession.id)
        original.run(.all, on: sourceSession)
        try await assertDatabase(sourceDatabase, in: original)

        if deleteFromTarget {
            target.delete(profile: profile)
        } else {
            target.detachTab("editor:\(selected.id.uuidString)")
            target.closeWorkspace()
            source.delete(profile: profile)
        }
        let disconnected = source.session == nil && target.session == nil
        #expect(disconnected)
        await reopened.connectDatabaseWorkspace(selection)
        let reopenedAfterDeletion = reopened.session != nil
        #expect(!reopenedAfterDeletion)
        #expect(try store.allProfiles().isEmpty)
    }

    private func assertDatabase(_ database: String, in document: EditorDocument) async throws {
        try await until { await !document.isRunning }
        #expect(document.results.last?.buffer.rows == [[.text(database)]])
    }
}
