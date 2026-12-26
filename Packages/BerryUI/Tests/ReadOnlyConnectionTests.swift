import AppKit
import BerryAI
import BerryCredentials
import BerryDataSourceKit
import BerryDriverKit
import BerryDriverSQLite
import BerryKeyValueKit
import BerryLicense
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Read-only connection on the screens")
struct ReadOnlyConnectionTests {
    private static let mode = ConnectionProtection(confirmation: .never, isReadOnly: true)
    private static let setup = ["CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", "INSERT INTO t VALUES (1, 'one')"]

    // MARK: Grid

    @Test func aTableCanBeReadAndNotEdited() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: Self.mode) { fixture in
            let grid = try await fixture.openTable()
            #expect(grid.buffer.rowCount == 1)
            #expect(!grid.canEdit)
            #expect(!grid.canInsert)
        }
    }

    @Test func aResultCanBeReadAndSaysWhyItCannotBeEdited() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: Self.mode) { fixture in
            let result = await fixture.openResult("SELECT * FROM t")
            await result.buffer.waitUntilFinished()
            #expect(result.buffer.rowCount == 1)
            #expect(!result.state.canEdit)
            #expect(!result.state.canInsert)
            #expect(result.state.readOnlyReason == ReadOnlyText.reason)
        }
    }

    /// The edits were staged before the mode was turned on.
    @Test func stagedEditsAreNotApplied() async throws {
        try await SQLiteGridFixture.with(Self.setup, protection: ConnectionProtection(confirmation: .never)) { fixture in
            let grid = try await fixture.openTable()
            grid.stageEdit(row: 0, column: 1, text: "changed")
            grid.openReview(session: fixture.session)
            let review = try #require(grid.staging.review)
            fixture.session.tightenProtection(by: Self.mode)
            await review.commit()?.value
            #expect(review.error != nil)
            #expect(grid.pendingCount == 1)
            #expect(try await fixture.behindTheGrid("SELECT name FROM t") == [[.text("one")]])
        }
    }

    // MARK: Other stores

    @Test(arguments: [DataSourceKind.document, .vector, .search])
    func noWriteReachesAStore(kind: DataSourceKind) async throws {
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, protection: Self.mode, kind: kind)
        let presenter = GateTestPrompter(.approve)
        _ = await DataSourceWriteGate.apply(
            [.insert(collection: "c", document: .object([("name", .string("ann"))])), .deleteByFilter(collection: "c", filter: .null, multi: true)],
            on: session, presenter: presenter
        )
        let errors = [
            await DataSourceWriteGate.applyCreateCollection(CollectionRef(name: "c"), options: .null, on: session, presenter: presenter),
            await DataSourceWriteGate.applyCreateUser(username: "ann", password: "pw", roles: [], on: session, presenter: presenter),
            await DataSourceWriteGate.applyDropUser(username: "ann", on: session, presenter: presenter),
        ]
        #expect(errors.allSatisfy { $0 != nil })
        #expect(await DataSourceWriteGate.authorizeBundle(
            named: "backup.json", documents: 1, replacing: ["c"], on: session, presenter: presenter
        ) == nil)
        #expect(presenter.prompts.isEmpty)
        #expect(await connection.writes.isEmpty)
        #expect(await connection.createdCollections.isEmpty)
        #expect(await connection.createdUsers.isEmpty)
        #expect(await connection.droppedUsers.isEmpty)
    }

    /// A stage that is not known runs elsewhere and is refused here.
    @Test func onlyAPipelineThatIsKnownToReadRuns() async throws {
        func pipeline(_ stage: String) -> DataSourceQuery {
            .mongoAggregate(collection: "c", pipeline: [.object([("$match", .object([]))]), .object([(stage, .string("x"))])])
        }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, protection: Self.mode)
        let find = DataSourceQuery.mongoFind(collection: "c", filter: .null, projection: nil, limit: nil)
        for query in [find, pipeline("$count")] {
            #expect(await DataSourceWriteGate.stream(query, on: session, presenter: nil) != nil)
        }
        #expect(connection.queries == 2)
        for stage in ["$out", "$merge", "$frobnicate"] {
            #expect(await DataSourceWriteGate.stream(pipeline(stage), on: session, presenter: GateTestPrompter(.approve)) == nil)
        }
        #expect(connection.queries == 2)
        let writable = GateTestSessions.dataSource(connection)
        #expect(await DataSourceWriteGate.stream(pipeline("$frobnicate"), on: writable, presenter: nil) != nil)
    }

    @Test func noWriteReachesRedis() async throws {
        let connection = GateTestKeyValueConnection()
        let session = GateTestSessions.keyValue(connection, protection: Self.mode)
        let presenter = GateTestPrompter(.approve)
        for change in [.create(key: "k", value: "v", ttl: nil), .delete(key: "k"), .expire(key: "k", ttl: 5)] as [KeyValueChangeSet] {
            #expect(await KeyValueWriteGate.apply(change, on: session, presenter: presenter) != nil)
        }
        #expect(presenter.prompts.isEmpty)
        #expect(await connection.writes.isEmpty)
    }

    @Test func theConsoleRunsOnlyWhatReads() async {
        let server = FakeKeyChannels(), presenter = GateTestPrompter(.approve)
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), protection: Self.mode)
        let console = KeyConsoleModel(database: 0, access: server.access(on: session, prompter: presenter))
        server.answer("GET k", .status("QUEUED"))
        server.answer("EXEC", .list([.null]))
        console.input = "SELECT 2\nMULTI\nGET k\nEXEC"
        console.run()
        await console.waitUntilDone()
        #expect(server.sent == ["SELECT 2", "MULTI", "GET k", "EXEC"])
        for line in ["SET k v", "FROB k", "FLUSHALL", "GET k\nDEL k", "SLOWLOG RESET"] {
            console.input = line
            console.run()
            await console.waitUntilDone()
            #expect(console.problem != nil)
            #expect(console.input == line)
        }
        #expect(server.sent.count == 4)
        #expect(presenter.prompts.isEmpty)
    }

    /// EXEC makes the writes, also those queued before the mode was turned on.
    @Test func aQueuedWriteIsNotCarriedOut() async {
        let server = FakeKeyChannels(), presenter = GateTestPrompter(.approve)
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), protection: ConnectionProtection(confirmation: .never))
        let console = KeyConsoleModel(database: 0, access: server.access(on: session, prompter: presenter))
        server.answer("DEL k", .status("QUEUED"))
        console.input = "MULTI\nDEL k"
        console.run()
        await console.waitUntilDone()
        session.tightenProtection(by: Self.mode)
        console.input = "EXEC"
        console.run()
        await console.waitUntilDone()
        #expect(console.problem != nil)
        #expect(server.sent == ["MULTI", "DEL k"])
        #expect(console.isInTransaction)
        console.input = "DISCARD"
        console.run()
        await console.waitUntilDone()
        #expect(server.sent.last == "DISCARD")
        #expect(!console.isInTransaction)
        #expect(server.opened == [0])
    }

    /// The mode is turned on between the approval and the last line.
    @Test func anApprovedTransactionIsNotCarriedOutEither() async throws {
        let server = FakeKeyChannels()
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), protection: ConnectionProtection(confirmation: .never))
        let state = KeyConsoleState(database: 0)
        let lines: [[KeyValueBytes]] = [["MULTI"], ["DEL", "k"], ["EXEC"]]
        let steps = try state.steps(for: lines.map { KeyValueCommand($0) })
        let channel = try server.open(0)
        let approval = try #require(await KeyValueWriteGate.authorize(steps, on: session, presenter: nil))
        for step in steps.dropLast() {
            _ = try await KeyValueWriteGate.send(step, through: channel, of: session, authorization: approval)
        }
        session.tightenProtection(by: Self.mode)
        await #expect(throws: WriteNotApprovedError.self) {
            _ = try await KeyValueWriteGate.send(steps[2], through: channel, of: session, authorization: approval)
        }
        #expect(server.sent == ["MULTI", "DEL k"])
    }

    @Test func theServerViewIsReadAndNotCleared() async {
        let server = FakeKeyChannels(), presenter = GateTestPrompter(.approve)
        let session = GateTestSessions.keyValue(GateTestKeyValueConnection(), protection: Self.mode)
        let model = KeyServerModel(database: 0, access: server.access(on: session, prompter: presenter))
        await model.read()
        #expect(model.problem == nil)
        #expect(server.sent.contains("INFO"))
        await model.clearSlowCommands()
        #expect(!server.sent.contains("SLOWLOG RESET"))
        #expect(presenter.prompts.isEmpty)
    }

    // MARK: Assistant

    private func assistant(_ session: DataSourceSession) throws -> AIPanelController {
        let client = LicenseClient(baseURL: URL(string: "https://example.invalid")!)
        let controller = AIPanelController(
            license: LicenseManager(client: client), backendURL: URL(string: "https://example.invalid")!,
            store: try BerryStore(path: ":memory:")
        )
        controller.useOfflineAccount()
        controller.loadSettings = { _ in nil }
        controller.saveSettings = { _, _ in }
        controller.bind(session: nil, dataSourceSession: session, catalog: nil, objects: [], profileID: nil)
        return controller
    }

    @Test func theAssistantShowsNoCardForAWrite() async throws {
        let connection = GateTestDataSourceConnection()
        let controller = try assistant(GateTestSessions.dataSource(connection, protection: Self.mode))
        let executor = try #require(controller.executor)
        for sql in [#"db.c.insertOne({name: "ann"})"#, #"db.c.aggregate([{$out: "d"}])"#] {
            let outcome = await executor.execute(AIToolCall(id: "1", name: "run_sql", args: ["sql": sql]))
            #expect(outcome.status == "error")
            #expect(outcome.resultJSON?.contains("read-only mode") == true)
        }
        #expect(controller.pendingApproval == nil)
        #expect(await connection.writes.isEmpty)
        #expect(connection.queries == 0)
        let schema = await executor.execute(AIToolCall(id: "2", name: "get_schema", args: [:]))
        #expect(schema.resultJSON?.contains("read-only mode") == true)
    }

    // MARK: Editor

    private func profile(_ label: EnvironmentLabel? = nil, isReadOnly: Bool) -> ConnectionProfile {
        var profile = ConnectionProfile(driverID: "postgres", name: "Shop")
        profile.environment = label
        profile.isReadOnly = isReadOnly
        return profile
    }

    @Test func turningTheModeOffAsksAndTurningItOnDoesNot() throws {
        let off = try #require(ProtectionQuestion(saved: profile(isReadOnly: true), changed: profile(isReadOnly: false)))
        guard case .loosens(let losses) = off else {
            Issue.record("\(off)")
            return
        }
        #expect(losses.count == 1)
        #expect(off.message.contains(L("In a window that is connected, this counts from the next connect.")))
        #expect(ProtectionQuestion(saved: profile(isReadOnly: false), changed: profile(isReadOnly: true)) == nil)
        let both = try #require(ProtectionQuestion(saved: profile(.production, isReadOnly: true), changed: profile(isReadOnly: false)))
        guard case .loosens(let all) = both else { return }
        #expect(all.count == 6)
    }

    /// Turned on it counts at once, turned off from the next connect.
    @Test func theModeOfAnOpenConnection() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = TemporaryStoreFile(), database = TemporaryStoreFile()
        defer { file.remove(); database.remove() }
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let workspace = try WorkspaceViewModel(storePath: file.path)
        var saved = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: database.path)
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        await workspace.connect(profile: saved)
        #expect(!workspace.isReadOnlySession)
        #expect(!workspace.readOnlyAwaitsReconnect)
        saved.isReadOnly = true
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        #expect(workspace.isReadOnlySession)
        #expect(workspace.readOnlyAwaitsReconnect)
        saved.isReadOnly = false
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        #expect(workspace.isReadOnlySession)
        // A reconnect would take the mode away.
        #expect(!workspace.readOnlyAwaitsReconnect)
        await workspace.connect(profile: saved)
        #expect(!workspace.isReadOnlySession)
        saved.isReadOnly = true
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        await workspace.connect(profile: saved)
        #expect(workspace.session?.config.isReadOnly == true)
        #expect(!workspace.readOnlyAwaitsReconnect)
        workspace.duplicate(profile: saved)
        #expect(workspace.profiles.map(\.isReadOnly) == [true, true])
        workspace.disconnect()
    }
}

/// For a person to look at.
@MainActor
@Suite("Read-only pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct ReadOnlyPictures {
    @Test func theEditor() async throws {
        for driver in [DriverID.postgres, .mysql, .sqlserver] {
            var profile = ConnectionProfile(driverID: driver.rawValue, name: "Shop", host: "db.example")
            profile.environment = .production
            profile.isReadOnly = true
            let sheet = ConnectionSheet(
                profile: profile, availableDrivers: [driver],
                onTest: { _, _ in ConnectionTestReport(steps: [], errorMessage: nil) }, onSave: { _, _ in true }, tab: .advanced
            )
            try await ViewSnapshot.write("read-only-editor-\(driver.rawValue)", size: CGSize(width: 540, height: 900), sheet)
        }
    }

    @Test func theReconnectNotice() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = TemporaryStoreFile(), database = TemporaryStoreFile()
        defer { file.remove(); database.remove() }
        FileManager.default.createFile(atPath: database.path, contents: nil)
        let workspace = try WorkspaceViewModel(storePath: file.path)
        var saved = ConnectionProfile(driverID: "sqlite", name: "Shop", filePath: database.path)
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        await workspace.connect(profile: saved)
        saved.isReadOnly = true
        workspace.save(profile: saved, secrets: ConnectionSecrets())
        for width in [420, 900] {
            try await ViewSnapshot.write(
                "read-only-reconnect-\(width)", size: CGSize(width: width, height: 60),
                ReadOnlyReconnectNotice(viewModel: workspace).frame(maxHeight: .infinity, alignment: .top)
            )
        }
        workspace.disconnect()
    }

    @Test func theWindowStrip() async throws {
        for width in [220, 420] {
            try await ViewSnapshot.write(
                "read-only-strip-\(width)", size: CGSize(width: width, height: 40),
                ConnectionStrip(name: "orders-replica-eu-west-1 · orders")
                    .environment(\.connectionEnvironment, .production).environment(\.isReadOnlyConnection, true)
            )
        }
    }
}
