import BerryCore
import BerryDataSourceKit
import BerryCredentials
import BerryDriverKit
import BerryDriverMongo
import BerryDriverQdrant
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// End-to-end at the `WorkspaceViewModel` level: connect → list collections →
/// open a collection tab → run a query → see results in the buffer → insert →
/// delete. Headless, mirrors `WorkspaceGraphTests`'
/// pattern for the SQL side. Runs against real `mongo:7`/`qdrant` containers
/// from `Tests/docker/compose.yml`, skipped cleanly when the env vars are unset.
private func tempStorePath() -> String {
    NSTemporaryDirectory() + "berry-ds-store-\(UUID().uuidString).sqlite"
}

@MainActor
// `.serialized`: this suite's tests all call `DataSourceRegistry.register(MongoDriver.self)`
// under the shared `.mongodb` `DriverID` slot — the same key `SavedQueriesViewModelTests`
// registers a fake driver under. Serializing each suite's own tests shrinks the window in
// which the two suites' registrations could interleave (Swift Testing parallelizes across
// suites by default); see `SavedQueriesViewModelTests`'s matching trait for the full note.
@Suite("Workspace Mongo data source", .enabled(if: TestServer.mongo != nil), .serialized)
struct WorkspaceMongoDataSourceTests {
    private var server: TestServer { TestServer.mongo! }

    @Test func connectListInsertQueryDeleteRoundTrip() async throws {
        DataSourceRegistry.register(MongoDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            // The test container speaks plain TCP.
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        #expect(vm.errorMessage == nil)
        #expect(vm.dataSourceSession?.kind == .document)

        let name = "berry_ui_conf_\(UUID().uuidString.prefix(8))"
        let shell = try openShell(vm)
        try await run("db.\(name).find({});", in: shell, vm)
        #expect(shell.results.last?.buffer.itemCount == 0)

        let insertError = await vm.applyDataSourceWrite(
            .insert(collection: name, document: .object([("seed", .bool(true))]))
        )
        #expect(insertError == nil)

        try await run("db.\(name).find({});", in: shell, vm)
        #expect(shell.results.last?.buffer.itemCount == 1)

        let inserted = try #require(shell.results.last?.buffer.items.first)
        let id = CollectionTabState.id(of: inserted, kind: .document)
        #expect(id != .null)

        let deleteError = await vm.applyDataSourceWrite(.delete(collection: name, id: id), presenter: nil)
        #expect(deleteError == nil)

        try await run("db.\(name).find({});", in: shell, vm)
        #expect(shell.results.last?.buffer.itemCount == 0)

        vm.disconnect()
        #expect(vm.dataSourceSession == nil)
    }

    /// The way of an edit in the app: the sheet's text, the collection tab,
    /// the write gate, the server, and the count of matched documents back.
    @Test func anEditedDocumentIsSavedAndAStaleOneIsRefused() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo", host: server.host, port: server.port,
            username: server.username, database: server.database, tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }
        await vm.connectDataSource(profile: profile)
        let session = try #require(vm.dataSourceSession)

        let name = "berry_ui_edit_\(UUID().uuidString.prefix(8))"
        let opened = try ExtendedJSON.parse(#"{"_id": 1, "name": "ann", "at": {"$date": "2026-01-31T09:30:00Z"}}"#)
        #expect(await vm.applyDataSourceWrite(.insert(collection: name, document: opened), presenter: nil) == nil)
        let state = CollectionTabState(
            ref: CollectionRef(name: name), kind: .document, connection: session.connection
        )
        func save(_ newName: String) async throws -> CollectionTabState.SaveResult? {
            let text = DocumentCellViewerSheet.text(of: opened, kind: .document)
                .replacingOccurrences(of: "ann", with: newName)
            let edited = try DocumentCellViewerSheet.parse(text, kind: .document, replacing: opened)
            return try await state.save(edited, opened: opened) { await vm.applyCollectionWrites($0, presenter: nil) }
        }
        let bob = try ExtendedJSON.parse(#"{"_id": 1, "name": "bob", "at": {"$date": "2026-01-31T09:30:00Z"}}"#)
        #expect(try await save("bob") == .saved)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.items == [bob])
        #expect(try await save("eve") == .changedMeanwhile(bob))
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.items.first?["name"] == .string("bob"))
        #expect(await vm.applyDataSourceWrite(.delete(collection: name, id: .int(1)), presenter: nil) == nil)
        #expect(try await save("eve") == .deletedMeanwhile)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 0)

        #expect(await vm.applyDataSourceWrite(.dropCollection(collection: name), presenter: nil) == nil)
        vm.disconnect()
    }

    /// A connection lost on the first attempt leaves it open whether the
    /// document arrived, so the person saves again.
    @Test func aNewDocumentSavedTwiceIsInsertedOnce() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo", host: server.host, port: server.port,
            username: server.username, database: server.database, tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }
        await vm.connectDataSource(profile: profile)
        let session = try #require(vm.dataSourceSession)

        let name = "berry_ui_twice_\(UUID().uuidString.prefix(8))"
        let state = CollectionTabState(
            ref: CollectionRef(name: name), kind: .document, connection: session.connection
        )
        func save() async throws -> CollectionTabState.SaveResult? {
            try await state.save(.object([("name", .string("ann"))]), opened: nil) {
                await vm.applyCollectionWrites($0, presenter: nil)
            }
        }
        #expect(try await save() == .saved)
        guard case .refused(let reason)? = try await save() else {
            Issue.record("the document was inserted twice")
            return
        }
        #expect(reason.contains("has already saved this document"))
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 1)
        state.documentSheetClosed()
        #expect(try await save() == .saved)

        #expect(await vm.applyDataSourceWrite(.dropCollection(collection: name), presenter: nil) == nil)
        vm.disconnect()
    }

    /// The gap this covers: a fresh Mongo connection can start with zero
    /// collections and — unlike SQL's "New Table…" — there was previously no
    /// explicit UI action to create one (Mongo's implicit
    /// creation-via-insert covers it only once you already have a tab open on
 /// a name). `createCollection` is the explicit
    /// fix: runs the `create` admin command up front, `refreshCollections()`
    /// picks it up, then the usual insert/query flow works exactly as above.
    /// Leaves the created (now non-empty, then re-emptied) collection behind
    /// — same accepted test debris as `connectListInsertQueryDeleteRoundTrip`
    /// above (Mongo has no `drop` exposed anywhere in scope for this task).
    @Test func createCollectionThenInsertQueryRoundTrip() async throws {
        DataSourceRegistry.register(MongoDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        #expect(vm.errorMessage == nil)

        let name = "berry_ui_create_\(UUID().uuidString.prefix(8))"
        #expect(!vm.collections.contains { $0.name == name })

        let createError = await vm.createCollection(CollectionRef(name: name), options: .object([]))
        #expect(createError == nil)
        #expect(vm.collections.contains { $0.name == name })

        let shell = try openShell(vm)
        try await run("db.\(name).find({});", in: shell, vm)
        #expect(shell.results.last?.buffer.itemCount == 0)

        let insertError = await vm.applyDataSourceWrite(
            .insert(collection: name, document: .object([("seed", .bool(true))]))
        )
        #expect(insertError == nil)

        try await run("db.\(name).find({});", in: shell, vm)
        #expect(shell.results.last?.buffer.itemCount == 1)

        let inserted = try #require(shell.results.last?.buffer.items.first)
        let id = CollectionTabState.id(of: inserted, kind: .document)
        let deleteError = await vm.applyDataSourceWrite(.delete(collection: name, id: id), presenter: nil)
        #expect(deleteError == nil)

        vm.disconnect()
        #expect(vm.dataSourceSession == nil)
    }

    /// A shell tab's `db.<collection>.aggregate([...])` resolves to
    /// `.mongoAggregate` (`MongoShellResolver`). `MongoShellParserTests` and
    /// `MongoShellResolverTests` cover the parsing and the resolving; this
    /// runs the pipeline on a real `mongod`.
    @Test func aggregationPipelineFiltersAndSorts() async throws {
        DataSourceRegistry.register(MongoDriver.self)

        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        #expect(vm.errorMessage == nil)

        let name = "berry_ui_agg_\(UUID().uuidString.prefix(8))"
        let shell = try openShell(vm)

        for (active, price) in [(true, 10), (true, 20), (false, 30)] {
            let insertError = await vm.applyDataSourceWrite(
                .insert(collection: name, document: .object([
                    ("active", .bool(active)), ("price", .int(Int64(price))),
                ]))
            )
            #expect(insertError == nil)
        }

        try await run("db.\(name).aggregate([{ $match: { active: true } }, { $sort: { price: 1 } }]);", in: shell, vm)

        let aggregated = try #require(shell.results.last)
        #expect(aggregated.buffer.itemCount == 2)
        #expect(aggregated.buffer.items.map { $0["price"] ?? .null } == [.int(10), .int(20)])

        // Cleanup via `find({})` (match all) — the pipeline's own $match
        // intentionally excludes one of the three inserted documents, so a
        // plain find is needed to see (and delete) all of them.
        try await run("db.\(name).find({});", in: shell, vm)
        for doc in shell.results.last?.buffer.items ?? [] {
            _ = await vm.applyDataSourceWrite(.delete(collection: name, id: CollectionTabState.id(of: doc, kind: .document)), presenter: nil)
        }

        vm.disconnect()
        #expect(vm.dataSourceSession == nil)
    }

    /// Regression: opening a query from history on a Mongo connection must land
    /// in a runnable Mongo shell tab, not a SQL editor tab (which has no session
    /// to execute against, so past queries silently failed to run).
    @Test func openQueryFromHistoryOnMongoOpensRunnableShellTab() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        #expect(vm.dataSourceSession?.kind == .document)

        vm.openQueryFromHistory("db.users.find({});")
        let shell = try #require(mongoShellTabState(vm), "history must open a Mongo shell tab, not a SQL editor")
        #expect(shell.text == "db.users.find({});")

        vm.disconnect()
    }

    /// Dropping a user asks for the user's name first: a declined
    /// confirmation leaves the user on the server, and so does a wrong
    /// name. Runs on the container's `admin` database, where its root user
    /// may create and drop users.
    @Test func droppingAUserAsksFirstAndADeclinedConfirmationKeepsTheUser() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        #expect(vm.dataSourceSession?.kind == .document)

        let username = "berry_ui_gate_user_\(UUID().uuidString.prefix(8))"
        let createError = await vm.createDataSourceUser(
            username: username, password: "correct-horse-battery", roles: ["read"], presenter: nil
        )
        #expect(createError == nil)
        #expect(try await vm.loadDataSourceUsers().contains { $0.username == username })

        let declined = GateTestPrompter(.decline)
        #expect(await vm.dropDataSourceUser(username: username, presenter: declined) != nil)
        #expect(declined.levels == [.typedConfirm(objectName: username, reason: .dropAccount)])
        #expect(try await vm.loadDataSourceUsers().contains { $0.username == username })

        #expect(await vm.dropDataSourceUser(username: username, presenter: GateTestPrompter(.type("someone-else"))) != nil)
        #expect(try await vm.loadDataSourceUsers().contains { $0.username == username })

        #expect(await vm.dropDataSourceUser(username: username, presenter: GateTestPrompter(.approve)) == nil)
        #expect(try await vm.loadDataSourceUsers().contains { $0.username == username } == false)

        vm.disconnect()
    }

    /// The way through the app: the Processes tab lists the find of another
    /// client, a declined question leaves it running, and an approved one
    /// ends it.
    @Test func theProcessesTabStopsAnOperationOfAnotherClient() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo", host: server.host, port: server.port,
            username: server.username, database: server.database, tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }
        await vm.connectDataSource(profile: profile)
        #expect(vm.processListSupported)
        let name = "berry_ui_operations_\(UUID().uuidString.prefix(8))"
        let other = try #require(await vm.dataSourceSession?.openAnother?())
        for _ in 0..<2 { _ = try await other.write(.insert(collection: name, document: .object([("seed", .bool(true))]))) }
        // Longer than the test may take, and over once it is stopped.
        let find = Task {
            let code = "function() { for (var i = 0; i < 6000; i++) sleep(100); return false }"
            let filter = BerryDocument.object([("$where", .string(code))])
            for try await _ in other.query(.mongoFind(collection: name, filter: filter, projection: nil, limit: nil)) {}
        }

        vm.openTool(.processes)
        let model = try #require(vm.processes)
        model.appear()
        var found: SessionSnapshot?
        for _ in 0..<2_000 where found == nil {
            await model.waitForLoad()
            if case .failed(let message) = model.state { throw ConformanceFailure(message) }
            found = model.sessions.first { $0.operation?.collection == name }
            if found == nil {
                try await Task.sleep(for: .milliseconds(50))
                model.reload()
            }
        }
        let listed = try #require(found), listing = try #require(model.listing)
        #expect(model.canSend(.cancelStatement, to: listed))
        let declined = GateTestPrompter(.decline)
        #expect(try await vm.stopOperation(listed, listedIn: listing, presenter: declined) == .declined)
        #expect(declined.levels.count == 1)
        #expect(try await vm.stopOperation(listed, listedIn: listing, presenter: GateTestPrompter(.approve)) == .sent)
        await #expect(throws: DataSourceError.self) { try await within(hangLimit) { try await find.value } }

        #expect(await vm.applyDataSourceWrite(.dropCollection(collection: name), presenter: nil) == nil)
        await other.close()
        vm.disconnect()
        #expect(vm.processes == nil && !vm.processListSupported)
    }

    /// On a profile labelled production an insert is confirmed first: a
    /// declined confirmation leaves the collection as it was.
    @Test func insertOnAProductionProfileAsksFirst() async throws {
        DataSourceRegistry.register(MongoDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "mongodb", name: "test-mongo-production", envColor: "production",
            host: server.host, port: server.port,
            username: server.username, database: server.database,
            tlsMode: TLSMode.disable.rawValue
        )
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        defer { KeychainService.deleteSecrets(profileID: profile.id) }

        await vm.connectDataSource(profile: profile)
        let session = try #require(vm.dataSourceSession)
        #expect(session.isProduction)

        let name = "berry_ui_gate_\(UUID().uuidString.prefix(8))"
        let insert = DataSourceChangeSet.insert(collection: name, document: .object([("seed", .bool(true))]))
        func count() async throws -> Int {
            var items = 0
            for try await event in session.connection.query(
                .mongoFind(collection: name, filter: .object([]), projection: nil, limit: nil)
            ) {
                if case .items(let docs) = event { items += docs.count }
            }
            return items
        }

        let declined = GateTestPrompter(.decline)
        #expect(await vm.applyDataSourceWrite(insert, presenter: declined) == nil)
        #expect(declined.levels == [.confirm(.writeOnProduction)])
        #expect(try await count() == 0)

        let approved = GateTestPrompter(.approve)
        #expect(await vm.applyDataSourceWrite(insert, presenter: approved) == nil)
        #expect(approved.prompts.count == 1)
        #expect(try await count() == 1)

        // Dropping the collection asks for its name.
        let drop = GateTestPrompter(.approve)
        #expect(await vm.applyDataSourceWrite(.dropCollection(collection: name), presenter: drop) == nil)
        #expect(drop.levels == [.typedConfirm(objectName: name, reason: .dropOnProduction)])
        #expect(try await count() == 0)

        vm.disconnect()
    }

    /// The shell tab that New Query opens on a MongoDB connection. Opening a
    /// collection gives a collection tab, for every kind of data source.
    private func openShell(_ vm: WorkspaceViewModel) throws -> MongoShellTabState {
        vm.newQueryTab()
        return try #require(mongoShellTabState(vm), "New Query opened no Mongo shell tab")
    }

    /// Runs `text` the way Run does in the app (`WorkspaceView`), writes
    /// through the workspace's gate included, and waits for the end. A
    /// statement that failed shows no documents either, so the end is
    /// checked: without that, a count of 0 would pass for a failure.
    private func run(
        _ text: String, in shell: MongoShellTabState, _ vm: WorkspaceViewModel,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let session = try #require(vm.dataSourceSession, sourceLocation: sourceLocation)
        shell.text = text
        shell.run(session: session, applyWrites: { await vm.applyDataSourceWrites($0) })
        while shell.isRunning { await Task.yield() }
        #expect(shell.results.last?.buffer.state == .complete, sourceLocation: sourceLocation)
    }

    /// A shell tab's id holds a UUID made when it opens, so the tab is found
    /// as the active one.
    private func mongoShellTabState(_ vm: WorkspaceViewModel) -> MongoShellTabState? {
        guard let activeTabID = vm.activeTabID, case .mongoShell(let state)? = vm.tab(for: activeTabID) else { return nil }
        return state
    }
}

@MainActor
@Suite("Workspace Qdrant data source", .enabled(if: QdrantTestServer.qdrant != nil))
struct WorkspaceQdrantDataSourceTests {
    private var server: QdrantTestServer { QdrantTestServer.qdrant! }

    /// Qdrant collection DELETION still has no driver-level surface (out of
 /// scope for this task) — teardown still goes
    /// directly over the base REST API, same as `QdrantConformanceTests`.
    /// Creation no longer needs this workaround: `connectListInsertQueryDeleteRoundTrip`
    /// below creates its throwaway collection through `WorkspaceViewModel.createCollection`
    /// (the real gap this task closes — a fresh Qdrant connection used to have
    /// no in-app way to create a first collection at all).
    private func deleteCollection(_ name: String) async {
        var req = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/collections/\(name)")!)
        req.httpMethod = "DELETE"
        _ = try? await URLSession.shared.data(for: req)
    }

    @Test func connectListInsertQueryDeleteRoundTrip() async throws {
        DataSourceRegistry.register(QdrantDriver.self)

        let name = "berry_ui_conf_\(UUID().uuidString.prefix(8))"
        // `defer` can't `await`, and a fire-and-forget `Task` inside `defer`
        // races the test process exit (observed leaving debris behind on the
        // shared Qdrant container) — so cleanup is awaited explicitly on both
        // the success and failure paths instead.
        do {
            try await connectListInsertQueryDelete(name: name)
        } catch {
            await deleteCollection(name)
            throw error
        }
        await deleteCollection(name)
    }

    /// With another distance the same search gives other results, and with
    /// cosine Qdrant also stores the vectors scaled to length 1.
    @Test func aRestoredCollectionComparesVectorsAsBefore() async throws {
        let name = "berry_ui_bundle_\(UUID().uuidString.prefix(8))"
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let result: Result<Void, any Error>
        do { result = .success(try await backUpAndRestore(name, bundle)) } catch { result = .failure(error) }
        await deleteCollection(name)
        try? FileManager.default.removeItem(at: bundle)
        try result.get()
    }

    private func backUpAndRestore(_ name: String, _ bundle: URL) async throws {
        let connection = try await QdrantDriver().connect(ConnectionConfig(
            driver: .qdrant, name: "test-qdrant", host: server.host, port: server.port, tlsMode: .disable
        ))
        let session = DataSourceSession(
            profileID: nil, isProduction: false, connection: connection, kind: .vector,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: "Qdrant", displayName: "test"
        )
        let ref = CollectionRef(name: name)
        try await connection.createCollection(
            ref, options: .object([("vectorSize", .int(2)), ("distance", .string("Dot"))])
        )
        let point = BerryDocument.object([("id", .int(1)), ("vector", .vector([3, 4]))])
        _ = try await connection.write(.insert(collection: name, document: point))

        try await DataSourceBackupService.backup(session: session, collections: [name], to: bundle, createdAt: "")
        await deleteCollection(name)
        let restored = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
        // The whole result, so that a document that was not restored is
        // reported with its reason.
        #expect(restored == DataSourceBackupService.RestoreResult(collections: 1, documents: 1))
        #expect(try await connection.introspector.inferredSchema(of: ref, sampleSize: 1)["_vector.distance"] == "Dot")
        await connection.close()
    }

    private func connectListInsertQueryDelete(name: String) async throws {
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "qdrant", name: "test-qdrant", host: server.host, port: server.port,
            // The test container serves plain HTTP — see the Mongo suite's
            // comment above for why tlsMode must be explicit here.
            tlsMode: TLSMode.disable.rawValue
        )

        await vm.connectDataSource(profile: profile)
        #expect(vm.errorMessage == nil)
        let session = try #require(vm.dataSourceSession)
        #expect(session.kind == .vector)
        #expect(!vm.collections.contains { $0.name == name })

        // The gap this covers: Qdrant has NO implicit creation-on-insert the
 // way Mongo does, so before `createCollection`
 // there was no in-app way to get from zero collections to one.
        let createError = await vm.createCollection(
            CollectionRef(name: name),
            options: .object([("vectorSize", .int(4)), ("distance", .string("Cosine"))])
        )
        #expect(createError == nil)
        #expect(vm.collections.contains { $0.name == name })

        let ref = CollectionRef(name: name)
        vm.openCollection(ref)
        let state = try #require(tabState(vm, id: "collection:\(ref.id)"))
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 0)

        let document = BerryDocument.object([
            ("vector", .vector([1, 0, 0, 0])),
            ("payload", .object([("label", .string("hello"))])),
        ])
        let insertError = await vm.applyDataSourceWrite(.insert(collection: name, document: document))
        #expect(insertError == nil)

        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 1)

        let id = CollectionTabState.id(of: state.buffer.items[0], kind: .vector)
        #expect(id != .null)

        let deleteError = await vm.applyDataSourceWrite(.delete(collection: name, id: id), presenter: nil)
        #expect(deleteError == nil)

        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 0)

        vm.disconnect()
        #expect(vm.dataSourceSession == nil)
    }

 /// Score-threshold and payload-filter wiring
    /// query UI): both were always `nil` from `CollectionTabState.run()`
    /// before this task — this exercises both real `.qdrantSearch` params
    /// end-to-end against a real Qdrant, not just the pure branching already
    /// covered by `CollectionTabStateTests`.
    @Test func searchWithScoreThresholdAndPayloadFilter() async throws {
        DataSourceRegistry.register(QdrantDriver.self)

        let name = "berry_ui_score_\(UUID().uuidString.prefix(8))"
        do {
            try await searchWithScoreThresholdAndPayloadFilter(name: name)
        } catch {
            await deleteCollection(name)
            throw error
        }
        await deleteCollection(name)
    }

    private func searchWithScoreThresholdAndPayloadFilter(name: String) async throws {
        let vm = try WorkspaceViewModel(storePath: tempStorePath())
        let profile = ConnectionProfile(
            driverID: "qdrant", name: "test-qdrant", host: server.host, port: server.port,
            tlsMode: TLSMode.disable.rawValue
        )

        await vm.connectDataSource(profile: profile)
        #expect(vm.errorMessage == nil)

        let createError = await vm.createCollection(
            CollectionRef(name: name),
            options: .object([("vectorSize", .int(4)), ("distance", .string("Cosine"))])
        )
        #expect(createError == nil)

        let ref = CollectionRef(name: name)
        vm.openCollection(ref)
        let state = try #require(tabState(vm, id: "collection:\(ref.id)"))
        await state.buffer.waitUntilFinished()

        // `close` scores ~1.0 against the query vector (identical axis);
        // `far` is orthogonal, scoring ~0.0 — the threshold/filter below
        // should each exclude `far` on their own.
        let close = BerryDocument.object([
            ("vector", .vector([1, 0, 0, 0])),
            ("payload", .object([("category", .string("docs"))])),
        ])
        let far = BerryDocument.object([
            ("vector", .vector([0, 1, 0, 0])),
            ("payload", .object([("category", .string("other"))])),
        ])
        #expect(await vm.applyDataSourceWrite(.insert(collection: name, document: close)) == nil)
        #expect(await vm.applyDataSourceWrite(.insert(collection: name, document: far)) == nil)

        state.vectorText = "[1, 0, 0, 0]"
        state.topK = 10
        state.scoreThresholdText = "0.5"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 1)
        #expect(state.buffer.items[0]["payload"]?["category"] == .string("docs"))

        // Same query, threshold cleared, payload filter narrowing instead —
        // exercises the other new param down the same `.qdrantSearch` path.
        state.scoreThresholdText = ""
        state.payloadFilterText = "{\"must\": [{\"key\": \"category\", \"match\": {\"value\": \"docs\"}}]}"
        state.run()
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.itemCount == 1)
        #expect(state.buffer.items[0]["payload"]?["category"] == .string("docs"))

        vm.disconnect()
        #expect(vm.dataSourceSession == nil)
    }

    private func tabState(_ vm: WorkspaceViewModel, id: String) -> CollectionTabState? {
        guard case .collection(let state)? = vm.tab(for: id) else { return nil }
        return state
    }
}
