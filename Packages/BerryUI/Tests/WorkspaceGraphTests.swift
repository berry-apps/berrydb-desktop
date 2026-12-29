import BerryAI
@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
@testable import BerryStore
import Foundation
import SQLite3
import Testing

@testable import BerryUI

/// Harvest-on-refresh + live `graph_query` wiring,
/// end-to-end through the workspace against an in-process SQLite schema.
/// Serialized: every test calls `DriverRegistry.register(SQLiteDriver.self)`
/// (shared global state) — running them concurrently is a pre-existing race
/// that got more likely to manifest once a 6th test joined this suite.
@MainActor
@Suite("Workspace DSG harvest + graph_query", .serialized)
struct WorkspaceGraphTests {
    private func tempPath(_ tag: String) -> String {
        NSTemporaryDirectory() + "berry-\(tag)-\(UUID().uuidString).sqlite"
    }

    private func exec(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private func decode(_ outcome: ToolOutcome) -> [String: Any] {
        guard let json = outcome.resultJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return [:] }
        return object
    }

    private func makeSQLiteDB() -> String {
        DriverRegistry.register(SQLiteDriver.self)
        let path = tempPath("db")
        FileManager.default.createFile(atPath: path, contents: nil)
        return path
    }

    @Test func harvestOnRefreshPopulatesDSGAndGraphQueryAnswers() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)

        try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)", on: session)
        try await exec("""
            CREATE TABLE orders (
                id INTEGER PRIMARY KEY,
                customer_id INTEGER REFERENCES customers(id)
            )
            """, on: session)

        // Refresh picks up the new tables; harvest runs off the UI path, so drive
        // it deterministically here.
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        // The live graph_query tool loads the persisted DSG and answers blast
        // radius — proving harvest persisted and the tool reads it back.
        let executor = try #require(vm.graphExecutor(profileID: profile.id))
        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "graph_query", args: ["op": "blast_radius", "node": "customers"]
        ))
        #expect(outcome.status == "ok")
        #expect(Set(decode(outcome)["impacted"] as? [String] ?? []).contains("orders"))

        vm.disconnect()
    }

    @Test func aRefreshThatIsWaitedForEndsAfterThePassAndItsRules() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.connect(profile: ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB()))
        defer { vm.disconnect() }
        let session = try #require(vm.session)
        // The pass that connecting starts is over with this one.
        await vm.refreshSchemaAndWait()
        let rules = vm.rulesRevision
        #expect(vm.objects.isEmpty && vm.schemaStatus.objectCount == 0)

        try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL)", on: session)
        await vm.refreshSchemaAndWait()
        #expect(vm.objects.map(\.name) == ["customers"])
        #expect(vm.schemaStatus.objectCount == 1 && vm.schemaStatus.checkedAt != nil)
        #expect(vm.rulesRevision > rules)

        // The one that is not waited for does the same work.
        let reads = vm.rulesRevision
        try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, total INTEGER NOT NULL)", on: session)
        vm.refreshSchema()
        #expect(vm.objects.count == 1)
        let deadline = ContinuousClock.now + .seconds(240)
        while vm.rulesRevision <= reads || vm.schemaStatus.objectCount < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(vm.objects.count == 2 && vm.schemaStatus.objectCount == 2 && vm.rulesRevision > reads)
    }

    @Test func aRefreshWithoutAConnectionEndsAtOnce() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.refreshSchemaAndWait()
        #expect(vm.objects.isEmpty && vm.schemaStatus.situation == .notConnected && vm.rulesRevision == 0)
    }

    @Test func analyzeInsightsFlagsSchemaProblemsAfterHarvest() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        // No primary key and every column nullable → two structural insights.
        try await exec("CREATE TABLE logs (msg TEXT, note TEXT)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        let insights = await vm.analyzeInsights().insights
        #expect(insights.contains { $0.id == "schema.missing_pk.logs" })
        #expect(insights.contains { $0.id == "schema.all_nullable.logs" })

        // Reveal selects the object in the sidebar.
        vm.reveal(SchemaObjectKey(database: nil, name: "logs", kind: "table"))
        #expect(vm.selectedObjectID != nil)

        vm.disconnect()
    }

    @Test func analyzeInsightsEmptyWithoutHarvest() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let empty = await vm.analyzeInsights().insights
        #expect(empty.isEmpty)
    }

 /// `preview_migration` tool bridge: a
    /// real end-to-end pass through live introspection + the harvested graph
    /// + `MigrationPreviewAnalyzer` — proven via the analyzer's own
    /// "hidden FK" rule (MigrationPreviewAnalyzerTests.swift), which only
    /// fires when the proposed column is correctly combined with the
    /// table's real existing columns and cross-referenced against another
    /// real harvested table (`customers`), not evaluated in isolation.
    @Test func previewNewColumnFlagsAHiddenForeignKeyIntroducedByTheColumn() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY)", on: session)
        try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        let insights = try #require(await vm.previewNewColumn(
            table: "orders", column: ColumnDesign(name: "customer_id", type: "INTEGER")
        ))
        #expect(insights.contains { $0.id == "schema.hidden_fk.orders.customer_id" })

        vm.disconnect()
    }

    @Test func previewNewColumnReturnsNilForATableNotInTheHarvestedSchema() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE logs (msg TEXT, note TEXT)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        let insights = await vm.previewNewColumn(
            table: "does_not_exist", column: ColumnDesign(name: "extra", type: "TEXT")
        )
        #expect(insights == nil)

        vm.disconnect()
    }

    @Test func dismissingAnInsightHidesItFromLaterAnalyses() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE logs (msg TEXT, note TEXT)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        let before = await vm.analyzeInsights().insights
        #expect(before.contains { $0.id == "schema.missing_pk.logs" })

        vm.recordInsightDismissed("schema.missing_pk.logs")

        let after = await vm.analyzeInsights().insights
        #expect(!after.contains { $0.id == "schema.missing_pk.logs" })
        // A different, non-dismissed insight on the same table still shows.
        #expect(after.contains { $0.id == "schema.all_nullable.logs" })

        vm.disconnect()
    }

    /// A table `logs` without a primary key in each of `schemas`, as a harvest
    /// stores it. SQLite, which these tests connect to, lists no schemas.
    private func storeLogs(
        in schemas: [String], indexes: [SchemaDefinition.Index] = [], of profileID: UUID, to store: BerryStore
    ) throws {
        let definition = SchemaDefinition(
            columns: [.init(name: "msg", type: "text", nullable: true, defaultValue: nil, primaryKey: false)], indexes: indexes
        )
        let listing = try store.applySchemaListing(
            profileID: profileID,
            objects: schemas.map { SchemaListedObject(database: $0, name: "logs", kind: "table", fingerprint: nil) },
            relations: nil, now: Date()
        )
        let details = try schemas.map {
            SchemaDetailWrite(
                database: $0, name: "logs", kind: "table", fingerprint: nil,
                definitionHash: definition.hash, definition: try definition.json()
            )
        }
        _ = try store.applySchemaDetails(profileID: profileID, details: details, now: Date(), changeID: listing.changeID)
    }

    /// An earlier version stored a dismissal without the schema. It holds as
    /// long as one table can be meant.
    @Test func aDismissalWithoutTheSchemaHoldsForOneTableOnly() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await connectedWorkspace(profile)
        let store = try #require(vm.store)
        func findings(ofLogsIn schemas: [String]) async throws -> [String] {
            try storeLogs(in: schemas, of: profile.id, to: store)
            return await vm.analyzeInsights().insights.map(\.id)
        }
        #expect(try await findings(ofLogsIn: ["shop"]) == ["schema.missing_pk.shop.logs"])

        vm.recordInsightDismissed("schema.missing_pk.logs")
        #expect(try await findings(ofLogsIn: ["shop"]).isEmpty)
        let both = ["schema.missing_pk.archive.logs", "schema.missing_pk.shop.logs"]
        #expect(try await findings(ofLogsIn: ["archive", "shop"]) == both)

        // The other one stays, though it is the only one left to be shown.
        vm.recordInsightDismissed("schema.missing_pk.shop.logs")
        #expect(try await findings(ofLogsIn: ["archive", "shop"]) == ["schema.missing_pk.archive.logs"])

        vm.disconnect()
    }

    /// The statement is written by the dialect of the connection.
    @Test func anUnusedIndexIsSuggestedToBeDroppedByItsQualifiedName() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await connectedWorkspace(profile)
        let store = try #require(vm.store)
        try storeLogs(
            in: ["Sales"], indexes: [.init(name: "Logs_idx", unique: false, columns: ["msg"])], of: profile.id, to: store
        )
        try store.save(profile)
        // Without a scan for 30 days.
        for time in [Date() - 30 * 86_400, Date()] {
            try store.replaceSchemaStats(profileID: profile.id, place: profile.placeFingerprint(database: profile.database), rows: [
                SchemaStatsRecord(
                    profileID: profile.id, database: "Sales", name: "logs", rows: 1,
                    indexStats: #"{"Logs_idx":{"countsSince":1700000000,"idxScan":0,"oid":7}}"#, updatedAt: time
                ),
            ], countedAt: time)
        }

        let unused = await vm.analyzeInsights().insights.first { $0.id == "index.unused.Sales.Logs_idx" }
        #expect(unused?.suggestedSQL == #"DROP INDEX "Sales"."Logs_idx";"#)

        vm.disconnect()
    }

    @Test func graphOverviewReportsDependenciesAndBlastRadius() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)", on: session)
        try await exec("""
            CREATE TABLE orders (
                id INTEGER PRIMARY KEY,
                customer_id INTEGER REFERENCES customers(id)
            )
            """, on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        #expect(Set(await vm.graphObjects().map(\.name)) == ["customers", "orders"])
        // orders → customers (FK out); customers ← orders (blast radius).
        #expect(await vm.graphOverview(of: "table:.orders")?.dependsOn.map(\.object.name) == ["customers"])
        #expect(await vm.graphOverview(of: "table:.customers")?.blastRadius.map(\.name) == ["orders"])
        #expect(await vm.graphOverview(of: "table:.customers")?.dependents.map(\.object.name) == ["orders"])

        vm.disconnect()
    }

 /// quantified impact complements
    /// `graphOverview`'s pure topology with real, recently-executed queries
    /// that touch the affected tables.
    @Test func simulateImpactFindsBlastRadiusAndMatchingRecentQueries() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)", on: session)
        try await exec("""
            CREATE TABLE orders (
                id INTEGER PRIMARY KEY,
                customer_id INTEGER REFERENCES customers(id)
            )
            """, on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        // A SELECT against `orders`, recorded through the history sink of this
        // view model's own store rather than `QueryService.historySink`. That
        // sink is process-wide, and every `WorkspaceViewModel` replaces it
        // when it is created. Tests in other suites create view models in
        // parallel, so on CI the statement sometimes landed in another test's
        // store and this report counted no call.
        StoreHistorySink(store: try #require(vm.store)).record(ExecutedStatement(
            profileID: session.profileID, sql: "SELECT * FROM orders", startedAt: Date(), duration: .milliseconds(1),
            status: .success, rowCount: 0, errorMessage: nil
        ))

        let report = try #require(await vm.simulateImpact("customers"))

        #expect(report.affectedTables.sorted() == ["customers", "orders"])
        #expect(report.affectedQueries.contains { $0.sql.contains("orders") })
        #expect(report.totalCallCount == 1)

        vm.disconnect()
    }

    @Test func simulateImpactReturnsNilWithoutAnyHarvestedGraph() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        #expect(await vm.simulateImpact("customers") == nil)
    }

    // MARK: Save for Replay

    /// A workspace whose session connection is a real SQLite connection that
    /// records the statements it is given.
    private func recordedWorkspace() async throws -> (WorkspaceViewModel, Session, StatementRecordingConnection) {
        let path = makeSQLiteDB()
        DriverRegistry.register(StatementRecordingDriver.self)
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.connect(profile: ConnectionProfile(
            driverID: StatementRecordingDriver.id.rawValue, name: "recorded", filePath: path
        ))
        let session = try #require(vm.session, "connect failed: \(vm.errorMessage ?? "no error message")")
        let recorded = try #require(session.connection as? StatementRecordingConnection)
        return (vm, session, recorded)
    }

    private func replaySnapshots(of sql: String, in vm: WorkspaceViewModel) throws -> [QueryReplaySnapshotRecord] {
        try #require(vm.store).queryReplaySnapshots(
            profileID: try #require(vm.activeProfileID), queryHash: QueryReplayRecord.hash(of: sql)
        )
    }

    private func balance(on session: Session) async throws -> BerryValue? {
        var value: BerryValue?
        for try await event in session.connection.execute("SELECT balance FROM replay_accounts WHERE id = 1") {
            if case .rows(let rows) = event { value = rows.first?.first }
        }
        return value
    }

    /// Saving a finished `UPDATE … WHERE` keeps what its run measured and the
    /// plan of the statement, made on another connection: the session's
    /// connection is given nothing, the row keeps the value the run left, and
    /// history gains no entry.
    @Test func saveForReplaySendsNothingToSessionConnection() async throws {
        let (vm, session, recorded) = try await recordedWorkspace()
        let store = try #require(vm.store)
        let profileID = try #require(vm.activeProfileID)
        try await exec("CREATE TABLE replay_accounts (id INTEGER PRIMARY KEY, balance INTEGER)", on: session)
        try await exec("INSERT INTO replay_accounts VALUES (1, 100)", on: session)
        let sql = "UPDATE replay_accounts SET balance = balance + 10 WHERE id = 1"

        // `QueryService.historySink` is process-wide and every view model a
        // suite creates replaces it, so it is pointed at this store again
        // right before the run. A run recorded elsewhere can only make the
        // history comparison below pass; the statements the connection
        // recorded are what decides this test.
        QueryService.historySink = StoreHistorySink(store: store)
        let document = EditorDocument(title: "Replay", text: sql)
        document.run(.all, on: session)
        while document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        let result = try #require(document.results.last)
        #expect(result.offersSaveForReplay)
        #expect(try await balance(on: session) == .int(110))
        let historyBefore = try store.history(for: .profile(profileID)).count

        let outcome = await vm.saveQueryReplay(sql: result.sql, durationMS: 37, origin: result.origin, database: .none)

        #expect(outcome == .saved(comparison: nil, plan: .estimated))
        // Statements carrying the saved statement's own expression, so a
        // schema read running in the background is not counted.
        #expect(recorded.statements.filter { $0.contains("balance + 10") } == [sql])
        #expect(try await balance(on: session) == .int(110))
        #expect(try store.history(for: .profile(profileID)).count == historyBefore)

        vm.disconnect()
    }

    /// SQLite's plan is a forecast, also of a read.
    @Test func saveForReplayStoresTheMeasuredTimeAndAnEstimatedPlan() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: session)
        let sql = "SELECT * FROM orders"

        let outcome = await vm.saveQueryReplay(sql: sql, durationMS: 420.5, origin: .run, database: .none)

        #expect(outcome == .saved(comparison: nil, plan: .estimated))
        let stored = try replaySnapshots(of: sql, in: vm)
        #expect(stored.map(\.durationMS) == [420.5])
        #expect(stored.first?.keptPlan?.contains("SCAN orders") == true)
        #expect(stored.map(\.planKind) == [.estimated])
        #expect(stored.map(\.sql) == [sql])

        vm.disconnect()
    }

    /// The first save has nothing to compare against; the second reports
    /// the change from the first. The table does not exist, so neither has a
    /// plan.
    @Test func saveForReplayComparesAgainstThePreviousSnapshot() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await connectedWorkspace(profile)
        let sql = "SELECT * FROM orders"

        let firstSave = await vm.saveQueryReplay(sql: sql, durationMS: 420, origin: .run, database: .none)
        guard case .saved(nil, .unavailable) = firstSave else {
            Issue.record("the first save reported \(firstSave)")
            return
        }

        let secondSave = await vm.saveQueryReplay(sql: sql, durationMS: 63, origin: .run, database: .none)
        guard case .saved(let saved?, .unavailable) = secondSave else {
            Issue.record("the second save reported \(secondSave)")
            return
        }
        #expect(saved.earlier.durationMS == 420)
        #expect(saved.later.durationMS == 63)
        #expect(saved.improved)
        #expect(saved.deltaMS == -357)
        #expect(saved.plans == .missing)
        #expect(try replaySnapshots(of: sql, in: vm).count == 2)

        vm.disconnect()
    }

    /// The store refuses the insert, through a trigger added on a second
    /// connection to the store's file: the save reports the store's error
    /// and the button gets no check mark.
    @Test func saveForReplayReportsFailedSave() async throws {
        let storePath = tempPath("store")
        let vm = try WorkspaceViewModel(storePath: storePath)
        await vm.connect(profile: ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB()))
        _ = try #require(vm.session)
        try refuseReplayInserts(inStoreAt: storePath)
        let sql = "SELECT 1"

        let outcome = await vm.saveQueryReplay(sql: sql, durationMS: 10, origin: .run, database: .none)

        guard case .failed(let message) = outcome else {
            Issue.record("the refused save reported \(outcome)")
            return
        }
        #expect(message.contains("replay storage refused"))
        #expect(!ReplaySaveFeedback(outcome).showsCheckmark)
        #expect(try replaySnapshots(of: sql, in: vm).isEmpty)

        vm.disconnect()
    }

    private func refuseReplayInserts(inStoreAt path: String) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(path, &database) == SQLITE_OK)
        sqlite3_busy_timeout(database, 5000)
        let trigger = """
            CREATE TRIGGER refuse_replay BEFORE INSERT ON query_replay
            BEGIN SELECT RAISE(ABORT, 'replay storage refused'); END
            """
        try #require(sqlite3_exec(database, trigger, nil, nil, nil) == SQLITE_OK)
    }

    @Test func saveForReplayReportsNotSavedWithoutProfile() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))

        let outcome = await vm.saveQueryReplay(sql: "SELECT 1", durationMS: 10, origin: .run, database: .none)

        #expect(outcome == .notSaved(.noProfile))
        #expect(!ReplaySaveFeedback(outcome).showsCheckmark)
    }

    @Test func saveForReplayReportsNotSavedWithoutTheLicensedFeature() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await connectedWorkspace(profile)
        vm.intelligenceEntitled = false
        let sql = "SELECT 1"

        let outcome = await vm.saveQueryReplay(sql: sql, durationMS: 10, origin: .run, database: .none)

        #expect(outcome == .notSaved(.featureUnavailable))
        #expect(try replaySnapshots(of: sql, in: vm).isEmpty)

        vm.disconnect()
    }

    /// A result loaded from an artifact's stored rows was not run here: its
    /// time is zero and its statement was never approved on this connection.
    @Test func saveForReplayReportsNotSavedForASnapshotResult() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await connectedWorkspace(profile)
        let sql = "SELECT 1"

        let outcome = await vm.saveQueryReplay(sql: sql, durationMS: 0, origin: .snapshot, database: .none)

        #expect(outcome == .notSaved(.snapshotResult))
        #expect(try replaySnapshots(of: sql, in: vm).isEmpty)

        vm.disconnect()
    }

    /// A view model whose store did not open cannot be built here without
    /// opening the app's own store, so the missing store is given to the
    /// function the view model calls.
    @Test func saveForReplayReportsNotSavedWithoutAStore() async {
        let side = RecordedConnection(matching: .contains)
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side)

        let outcome = await WorkspaceViewModel.saveQueryReplay(
            sql: "SELECT 1", durationMS: 10, origin: .run, rowLimit: nil, database: .none, entitled: true,
            session: plans.session, router: plans.router, profileID: UUID(), store: nil
        )

        #expect(outcome == .notSaved(.noStore))
        // A save that stores nothing asks for no plan.
        #expect(side.calls.isEmpty)
        await plans.router.closeAll()
    }

    // MARK: The plan of a saved run

    private static let onePlan = RecordedConnection.Reply.rows(
        "EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(#"[{"Plan": {"Node Type": "Seq Scan", "Relation Name": "t"}}]"#)]]
    )

    /// Asked for once a plan is there, to keep it with the plan.
    private static let version = "SHOW server_version"

    /// Saves `sql` as a run of a PostgreSQL session whose plans are made on
    /// `side`, and returns the outcome and what the store then holds. The
    /// session's own connection must be sent nothing.
    private func savedRun(
        of sql: String, durationMS: Double = 12, rowLimit: Int? = nil, isProduction: Bool = false,
        side: RecordedConnection, within planBound: Duration = .seconds(600)
    ) async throws -> (outcome: ReplaySaveOutcome, stored: [QueryReplaySnapshotRecord]) {
        let main = RecordedConnection(matching: .contains)
        let plans = SplitPlans(main: main, side: side, isProduction: isProduction)
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()

        let outcome = await WorkspaceViewModel.saveQueryReplay(
            sql: sql, durationMS: durationMS, origin: .run, rowLimit: rowLimit, database: .none, entitled: true,
            session: plans.session, router: plans.router, profileID: profileID, store: store, planBound: planBound
        )

        #expect(main.calls.isEmpty)
        #expect(main.transactionStateProbes == 0)
        await plans.router.closeAll()
        let masked = SQLSecretRedactor.redact(sql, driver: .postgres)
        return (outcome, try store.queryReplaySnapshots(profileID: profileID, queryHash: QueryReplayRecord.hash(of: masked)))
    }

    /// Read from the plan that was stored.
    private func firstTable(of stored: [QueryReplaySnapshotRecord]) throws -> String? {
        let plan = try KeptPlan(stored: #require(stored.first?.keptPlan))
        return try plan.read().graph.steps.first?.object?.name
    }

    private func reasonForNoPlan(_ outcome: ReplaySaveOutcome) -> String? {
        guard case .saved(nil, .unavailable(let reason)) = outcome else { return nil }
        return reason
    }

    @Test func saveForReplayUsesEstimatedPlanForWrite() async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan])

        let (outcome, stored) = try await savedRun(of: "UPDATE t SET a = 1 WHERE id = 1", rowLimit: 500, side: side)

        #expect(outcome == .saved(comparison: nil, plan: .estimated))
        #expect(side.statements == ["EXPLAIN (VERBOSE, FORMAT JSON) UPDATE t SET a = 1 WHERE id = 1", Self.version])
        #expect(try firstTable(of: stored) == "t")
        #expect(stored.map(\.planKind) == [.estimated])
    }

    /// The plan is of the text that ran, with its row limit. The snapshot is
    /// filed under the text the user wrote, as before.
    @Test func saveForReplayUsesActualPlanForReadOnReadOnlyConnection() async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan])

        let (outcome, stored) = try await savedRun(of: "SELECT * FROM t", rowLimit: 500, side: side)

        #expect(outcome == .saved(comparison: nil, plan: .actual))
        #expect(side.calls.map(\.entryPoint) == [.prepareReadOnly, .executeReadOnly, .executeReadOnly])
        #expect(side.statements == ["EXPLAIN (ANALYZE, VERBOSE, BUFFERS, SETTINGS, FORMAT JSON) SELECT * FROM t LIMIT 500", Self.version])
        #expect(stored.map(\.sql) == ["SELECT * FROM t"])
        #expect(stored.map(\.planKind) == [.actual])
        #expect(try firstTable(of: stored) == "t")
    }

    @Test func saveForReplayUsesEstimatedPlanOnProduction() async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan])

        let (outcome, stored) = try await savedRun(of: "SELECT * FROM t", isProduction: true, side: side)

        #expect(outcome == .saved(comparison: nil, plan: .estimated))
        #expect(side.statements == ["EXPLAIN (VERBOSE, FORMAT JSON) SELECT * FROM t", Self.version])
        #expect(stored.map(\.planKind) == [.estimated])
    }

    /// Measuring runs the read again.
    @Test(arguments: [(10_000.0, ReplayPlanStatus.actual), (10_000.5, .estimated)])
    func saveForReplayDoesNotMeasureALongRun(durationMS: Double, plan: ReplayPlanStatus) async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan])

        let (outcome, _) = try await savedRun(of: "SELECT * FROM t", durationMS: durationMS, side: side)

        #expect(outcome == .saved(comparison: nil, plan: plan))
        #expect(side.statements.count == 2 && side.statements.last == Self.version)
    }

    @Test func saveForReplayStoresTheRunWhenThePlanFails() async throws {
        let refusal = DriverError.queryFailed(message: "permission denied for table t", code: nil)
        let side = RecordedConnection(matching: .contains, replies: [.fails("EXPLAIN", with: refusal)])

        let (outcome, stored) = try await savedRun(of: "SELECT * FROM t", side: side)

        #expect(reasonForNoPlan(outcome)?.contains("permission denied for table t") == true)
        #expect(ReplaySaveFeedback(outcome).showsCheckmark)
        #expect(stored.map(\.durationMS) == [12])
        #expect(stored.map(\.keptPlan) == [nil])
        #expect(stored.map(\.planKind) == [nil])
    }

    /// The plan is never answered, and the save goes on without it.
    @Test func saveForReplayStoresTheRunWhenThePlanTakesTooLong() async throws {
        let held = HeldStatement("EXPLAIN")
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan], hold: held.hold)

        let (outcome, stored) = try await within(hangLimit) {
            try await self.savedRun(of: "SELECT * FROM t", side: side, within: .milliseconds(200))
        }

        #expect(reasonForNoPlan(outcome) == L("the plan took too long"))
        #expect(stored.map(\.durationMS) == [12])
        #expect(stored.map(\.planKind) == [nil])
        // The cancelled measurement is not followed by another request.
        #expect(side.statements.count <= 1)
    }

    @Test func saveForReplayStoresNoPlanForAStatementWithAPassword() async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.onePlan])

        let (outcome, stored) = try await savedRun(of: "ALTER ROLE app PASSWORD 'hunter2'", side: side)

        #expect(reasonForNoPlan(outcome) == L("the statement holds a password"))
        #expect(side.calls.isEmpty)
        #expect(stored.map(\.sql) == ["ALTER ROLE app PASSWORD '\(SQLSecretRedactor.mask)'"])
        #expect(stored.map(\.keptPlan) == [nil])
    }

    /// Cut short, a plan could not be read.
    @Test func saveForReplayStoresNoPlanThatIsTooLarge() async throws {
        let text = String(repeating: "x", count: KeptPlan.largest)
        let side = RecordedConnection(
            matching: .contains, replies: [.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.text(text)]])]
        )

        let (outcome, stored) = try await savedRun(of: "SELECT * FROM t", side: side)

        #expect(reasonForNoPlan(outcome) == L("the plan is too large to keep"))
        #expect(stored.map(\.keptPlan) == [nil])
        #expect(stored.map(\.planKind) == [nil])
    }

    @Test func saveForReplayStoresNoPlanThatIsEmpty() async throws {
        let (outcome, stored) = try await savedRun(
            of: "SELECT * FROM t", side: RecordedConnection(matching: .contains)
        )

        #expect(reasonForNoPlan(outcome) == L("the server sent no plan"))
        #expect(stored.map(\.planKind) == [nil])
    }

    // MARK: Plan probes and the session they are for

    /// Runs `sql` through `QueryService`, the path that tells
    /// `SessionStateTracker` a transaction was opened or closed; `exec`
    /// bypasses it.
    private func runTracked(_ sql: String, on session: Session) async throws {
        for try await _ in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {}
    }

    /// A harvested table without a primary key, which the offline analyzers
    /// report, and a recent SELECT on it that only a plan probe reports as a
    /// full scan. The statement is written to this view model's own store:
    /// `QueryService.historySink` is process-wide and replaced by every view
    /// model other suites create.
    private func workspaceWithLogsWorkload(
        _ profile: ConnectionProfile
    ) async throws -> (WorkspaceViewModel, Session) {
        let (vm, session) = try await connectedWorkspace(profile)
        try await exec("CREATE TABLE logs (msg TEXT, note TEXT)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()
        try recordLogsWorkload(in: vm, profileID: profile.id)
        return (vm, session)
    }

    private func recordLogsWorkload(in vm: WorkspaceViewModel, profileID: UUID) throws {
        StoreHistorySink(store: try #require(vm.store)).record(ExecutedStatement(
            profileID: profileID, sql: "SELECT * FROM logs WHERE msg = 'a'", startedAt: Date(),
            duration: .milliseconds(1), status: .success, rowCount: 0, errorMessage: nil
        ))
    }

    /// A time at which a digest is due whatever the refresh at connect
    /// stored in the background, which runs with the real clock.
    private func dueLater() -> Date { Date().addingTimeInterval(21 * 3600) }

    private func isSame(_ stored: Date?, as expected: Date) -> Bool {
        stored.map { abs($0.timeIntervalSince(expected)) < 1 } ?? false
    }

    @Test func analyzeInsightsKeepsOfflineInsightsWhenProbesSkipped() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await workspaceWithLogsWorkload(profile)

        try await runTracked("BEGIN", on: session)
        let inside = await vm.analyzeInsights()
        #expect(inside.workloadSkipped == .sessionHoldsHiddenState)
        #expect(inside.insights.contains { $0.id == "schema.missing_pk.logs" })
        #expect(!inside.insights.contains { $0.id == "query.full_scan.logs" })

        try await runTracked("COMMIT", on: session)
        let after = await vm.analyzeInsights()
        #expect(after.workloadSkipped == nil)
        #expect(after.insights.contains { $0.id == "query.full_scan.logs" })

        vm.disconnect()
    }

    /// The plans are made on a connection of the workspace's plan router, so
    /// they neither wait for the user's statements nor run in their
    /// transaction.
    @Test func insightsLeaveTheSessionsConnectionAlone() async throws {
        let (vm, session, recorded) = try await recordedWorkspace()
        try await exec("CREATE TABLE logs (msg TEXT, note TEXT)", on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()
        try recordLogsWorkload(in: vm, profileID: try #require(session.profileID))

        let report = await vm.analyzeInsights()

        #expect(report.workloadSkipped == nil)
        #expect(report.insights.contains { $0.id == "query.full_scan.logs" })
        #expect(!recorded.statements.contains { $0.hasPrefix("EXPLAIN") })

        vm.disconnect()
    }

    @Test func dailyReviewSendsNoProbeInsideOpenTransaction() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await workspaceWithLogsWorkload(profile)
        let store = try #require(vm.store)
        let due = dueLater()

        try await runTracked("BEGIN", on: session)
        await vm.maybeGenerateDailyReview(now: due)
        // A digest stored now would hold back the full one for 20 hours.
        #expect(!isSame(try store.latestDailyReview(profileID: profile.id)?.generatedAt, as: due))

        try await runTracked("COMMIT", on: session)
        await vm.maybeGenerateDailyReview(now: due)
        let record = try #require(try store.latestDailyReview(profileID: profile.id))
        #expect(isSame(record.generatedAt, as: due))
        let summary = try #require(DailyReviewBuilder.decode(record.summaryJSON))
        #expect(summary.workloadSkipped == nil)

        vm.disconnect()
    }

    @Test func dailyReviewSendsNoProbeOnProductionProfile() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, _) = try await workspaceWithLogsWorkload(profile)
        let store = try #require(vm.store)
        // The same profile, relabelled: production profiles are never
        // harvested, so the graph comes from before the label changed.
        var production = profile
        production.envColor = "production"
        await vm.connect(profile: production)
        #expect(vm.session?.isProduction == true)
        let due = dueLater()

        await vm.maybeGenerateDailyReview(now: due)

        let record = try #require(try store.latestDailyReview(profileID: profile.id))
        #expect(isSame(record.generatedAt, as: due))
        let summary = try #require(DailyReviewBuilder.decode(record.summaryJSON))
        #expect(summary.workloadSkipped == .production)
        #expect(summary.criticalCount + summary.warningCount + summary.infoCount > 0)
        let report = await vm.analyzeInsights()
        #expect(report.workloadSkipped == .production)
        #expect(report.insights.contains { $0.id == "schema.missing_pk.logs" })
        #expect(!report.insights.contains { $0.id == "query.full_scan.logs" })

        vm.disconnect()
    }

    @Test func probeDecisionSkipsWhileTheToolbarHoldsATransaction() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        #expect(vm.probeDecision(for: session) == .run)

        #expect(await vm.transaction.begin(session: session))
        #expect(vm.transaction.isActive)
        #expect(vm.probeDecision(for: session) == .skip(.sessionHoldsHiddenState))
        #expect(await vm.transaction.commit(session: session))
        #expect(vm.probeDecision(for: session) == .run)

        // A session the workspace no longer shows is never probed.
        let other = Session(
            id: UUID(), profileID: profile.id, isProduction: false, config: session.config,
            connection: session.connection, capabilities: session.capabilities, dialect: session.dialect,
            driverDisplayName: session.driverDisplayName, tunnel: nil, recordHistory: false
        )
        #expect(vm.probeDecision(for: other) == .skip(.sessionHoldsHiddenState))

        vm.disconnect()
    }

    /// The workspace's session reporting no EXPLAIN: same id, so the check
    /// that the workspace still shows it passes and the capability decides.
    @Test func probeDecisionSkipsWithoutExplainCapability() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        #expect(vm.probeDecision(for: session) == .run)

        let withoutExplain = Session(
            id: session.id, profileID: profile.id, isProduction: false, config: session.config,
            connection: session.connection, capabilities: Capabilities(explain: false), dialect: session.dialect,
            driverDisplayName: session.driverDisplayName, tunnel: nil, recordHistory: false
        )
        #expect(vm.probeDecision(for: withoutExplain) == .skip(.planUnsupported))

        vm.disconnect()
    }

    @Test func productionProfileIsNotHarvested() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
 // envColor "production" →: harvester off.
        let profile = ConnectionProfile(
            driverID: "sqlite", name: "prod", envColor: "production", filePath: makeSQLiteDB()
        )
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)

        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        // Nothing was harvested, so the tool reports an empty DSG.
        let executor = try #require(vm.graphExecutor(profileID: profile.id))
        let outcome = await executor.execute(AIToolCall(id: "c", name: "graph_query", args: ["op": "scc"]))
        #expect(outcome.status == "error")
        #expect(await vm.metadataConnections.cachedSessionCount == 0)
        vm.disconnect()
    }

    /// Both tables in one transaction, so a pass running meanwhile sees
    /// neither or both and the schema history holds one change for them.
    private func createCustomersAndOrders(on session: Session) async throws {
        try await exec("""
            BEGIN;
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id));
            COMMIT;
            """, on: session)
    }

    /// Connecting asks for a pass that nobody waits for. It reads the objects
    /// and then the foreign keys, and tables made in between would be recorded
    /// in two changes, so this returns once that pass is over.
    private func connectedWorkspace(_ profile: ConnectionProfile) async throws -> (WorkspaceViewModel, Session) {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.connect(profile: profile)
        try await until { await vm.schemaCheck != nil }
        return (vm, try #require(vm.session))
    }

    @Test func harvestStoresTheGraphTheWorkspaceAndTheAgentRead() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)

        await vm.harvestGraphNow()

        #expect(await vm.graphObjects().map(\.name) == ["customers", "orders"])
        #expect(await vm.graphOverview(of: "table:.orders")?.dependsOn.map(\.object.name) == ["customers"])
        #expect(try await vm.timelineSnapshots().count == 1)
        #expect(vm.graphChangedAt != nil)
        let executor = try #require(vm.graphExecutor(profileID: profile.id))
        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "graph_query", args: ["op": "neighbors", "node": "orders"]
        ))
        #expect(outcome.status == "ok")
        #expect(decode(outcome)["depends_on"] as? [String] == ["customers"])

        let firstChange = vm.graphChangedAt
        try await exec("ALTER TABLE customers ADD COLUMN email TEXT", on: session)
        await vm.harvestGraphNow()

        #expect(vm.graphChangedAt != firstChange)
        let marks = try await vm.timelineSnapshots()
        try #require(marks.count == 2)
        let changes = try await vm.timelineEntries(of: try #require(marks[0].id), from: nil).entries
        #expect(changes.map(\.name) == ["customers"])
        #expect(changes.first?.diff?.columnsAdded == ["email"])

        vm.disconnect()
    }

    @Test func disconnectingClosesTheCatalogConnection() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        #expect(await vm.metadataConnections.cachedSessionCount == 1)

        vm.disconnect()
        await vm.closingGraphWork?.value

        #expect(await vm.metadataConnections.cachedSessionCount == 0)
        await vm.harvestGraphNow()
        #expect(await vm.metadataConnections.cachedSessionCount == 0)
    }

    /// A window's workspace goes away with the window: its passes and drains
    /// stop, its catalog connection closes and the full graph it cached is
    /// dropped, and nothing reopens a connection for it afterwards.
    @Test func closingTheWorkspaceStopsItsGraphWork() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        vm.openGraphView()
        _ = await vm.graphObjects()
        #expect(await vm.metadataConnections.cachedSessionCount == 1)

        vm.closeWorkspace()
        await vm.closingGraphWork?.value

        #expect(await vm.metadataConnections.cachedSessionCount == 0)
        #expect(vm.statisticsRefresh == nil)
        await vm.harvestGraphNow()
        #expect(await vm.metadataConnections.cachedSessionCount == 0)
        let before = vm.graphLoads
        _ = await vm.graphObjects()
        _ = await vm.graphObjects()
        #expect(vm.graphLoads - before == 2)
        vm.disconnect()
    }

    /// Closing the last window terminates the app, and the quit path then
    /// finds no open workspace: it must still wait for the catalog connection
    /// closes the closed window's teardown started.
    @Test func quitWaitsForAClosedWorkspacesCatalogConnectionToClose() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        #expect(await vm.metadataConnections.cachedSessionCount == 1)

        let hold = TeardownHold()
        vm.beforeClosingConnections = { await hold.wait() }
        vm.closeWorkspace()
        let quit = Task { @MainActor in
            await WorkspaceViewModel.closeMetadataConnections(of: WorkspaceViewModel.openWorkspaces.allObjects)
            await hold.markQuitReturned()
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await !hold.quitReturned)

        await hold.open()
        await quit.value
        #expect(await vm.metadataConnections.cachedSessionCount == 0)
    }

    /// A pass that fails after committing its listing leaves the change time
    /// where it was although the stored tables moved. The graph a graph view
    /// keeps is keyed on the stored schema's revision, which that listing
    /// moved, so the next read loads it again.
    @Test func aListingCommittedByAPassThatThenFailedReplacesTheKeptGraph() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        vm.openGraphView()
        #expect(Set(await vm.graphObjects().map(\.name)) == ["customers", "orders"])
        let changedAt = vm.graphChangedAt
        let store = try #require(vm.store)

        _ = try store.applySchemaListing(
            profileID: profile.id,
            objects: ["customers", "orders", "invoices"].map {
                SchemaListedObject(database: nil, name: $0, kind: "table", fingerprint: nil)
            },
            relations: nil, now: Date()
        )

        #expect(vm.graphChangedAt == changedAt)
        #expect(Set(await vm.graphObjects().map(\.name)) == ["customers", "invoices", "orders"])
        vm.closeGraphView()
        vm.disconnect()
    }

    /// The kernel raises memory pressure; a test cannot, so it calls the
    /// handler the pressure source runs. The full graph a graph view keeps
    /// is dropped, so the next read loads it again, and the store gives its
    /// caches back.
    @Test func memoryPressureDropsTheCachedGraphAndReleasesTheStore() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        vm.openGraphView()
        _ = await vm.graphObjects()
        let loaded = vm.graphLoads
        _ = await vm.graphObjects()
        #expect(vm.graphLoads == loaded)
        let store = try #require(vm.store)
        let releases = store.releaseCount

        try #require(vm.storeMemory).handleMemoryPressure()

        #expect(store.releaseCount > releases)
        // Minutes, not seconds: a parallel run on a three-core CI runner left
        // awaiting tests unscheduled for over a minute.
        let deadline = ContinuousClock.now + .seconds(240)
        while vm.graphLoads == loaded, ContinuousClock.now < deadline {
            _ = await vm.graphObjects()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(vm.graphLoads == loaded + 1)
        vm.closeGraphView()
        vm.disconnect()
    }

    /// Every window on one store takes turns through one gate and one set of
    /// drains; a store elsewhere, such as another test's, has its own.
    @Test func workspacesOnOneStoreShareTheirPassGateAndDrains() throws {
        let path = tempPath("store")
        let first = try WorkspaceViewModel(storePath: path)
        let second = try WorkspaceViewModel(storePath: path)
        let elsewhere = try WorkspaceViewModel(storePath: tempPath("store"))
        #expect(first.passGate === second.passGate)
        #expect(first.embeddingDrains === second.embeddingDrains)
        #expect(first.passGate !== elsewhere.passGate)
        #expect(first.embeddingDrains !== elsewhere.embeddingDrains)

        // What one of them changes is shown in the other.
        first.noteAnnotationsChanged()
        #expect([first, second, elsewhere].map(\.annotationsRevision) == [1, 1, 0])
    }

    /// The full graph is cached only while a view that shows it is open, and
    /// a schema change replaces it.
    @Test func aGraphViewLoadsTheGraphOncePerSchemaChange() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()

        vm.openGraphView()
        var before = vm.graphLoads
        _ = await vm.graphObjects()
        _ = await vm.graphOverview(of: "table:.orders")
        #expect(vm.graphLoads - before == 1)
        // The insights need the columns too, which the list above does not
        // wait for.
        _ = await vm.analyzeInsights()
        _ = await vm.analyzeInsights()
        #expect(vm.graphLoads - before == 2)

        try await exec("ALTER TABLE customers ADD COLUMN email TEXT", on: session)
        await vm.harvestGraphNow()
        before = vm.graphLoads
        _ = await vm.graphObjects()
        _ = await vm.graphOverview(of: "table:.orders")
        #expect(vm.graphLoads - before == 1)

        vm.closeGraphView()
        before = vm.graphLoads
        _ = await vm.graphObjects()
        _ = await vm.graphObjects()
        #expect(vm.graphLoads - before == 2)

        vm.disconnect()
    }

    @Test func aHarvestEmbedsTheNewNamesThroughTheConnectionsTransport() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let stub = NameEmbeddingStub()
        vm.schemaEmbeddingAllowed = { _ in true }
        vm.makeSchemaEmbeddingTransport = { SchemaEmbeddingTransport(transport: stub) }
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        try await createCustomersAndOrders(on: session)

        await vm.harvestGraphNow()
        while let drain = vm.embeddingDrains.drain(of: profile.id) { await drain.value }

        #expect(Set(stub.requests) == ["customers", "orders"])
        vm.disconnect()
    }

    /// Consent is asked for on every drain, so names leave the machine only
    /// while the connection allows it, and a later pass picks up the names
    /// that waited.
    @Test func namesAreEmbeddedOnlyWhileTheConnectionAllowsIt() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let stub = NameEmbeddingStub()
        let consent = Consent(allowed: false)
        vm.schemaEmbeddingAllowed = { _ in consent.allowed }
        vm.makeSchemaEmbeddingTransport = { SchemaEmbeddingTransport(transport: stub) }
        await vm.connect(profile: profile)
        try await createCustomersAndOrders(on: try #require(vm.session))

        await vm.harvestGraphNow()
        while let drain = vm.embeddingDrains.drain(of: profile.id) { await drain.value }
        #expect(stub.requests.isEmpty)

        consent.allowed = true
        await vm.harvestGraphNow()
        while let drain = vm.embeddingDrains.drain(of: profile.id) { await drain.value }
        #expect(Set(stub.requests) == ["customers", "orders"])
        vm.disconnect()
    }

    /// The catalog connection idles between passes while the session stays
    /// busy, so it is the one a server or a tunnel closes. The pass that
    /// finds it dead fails, and the next pass connects again instead of
    /// failing on it forever.
    @Test func aCatalogConnectionThatDiesIsReplacedByTheNextPass() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        let dead = try await vm.metadataConnections.connection(for: session)
        await dead.close()

        try await exec("ALTER TABLE customers ADD COLUMN email TEXT", on: session)
        await vm.harvestGraphNow()
        let replacement = try await vm.metadataConnections.connection(for: session)
        #expect(replacement.id != dead.id)

        let before = vm.graphChangedAt
        await vm.harvestGraphNow()
        #expect(vm.graphChangedAt != before)
        vm.disconnect()
    }

    /// A search embeds only a bounded number of names as it runs, so names
    /// harvested while the connection did not allow embedding would wait for
    /// the next completed pass; allowing it starts a drain at once.
    @Test func allowingEmbeddingStartsADrain() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let stub = NameEmbeddingStub()
        let consent = Consent(allowed: false)
        vm.schemaEmbeddingAllowed = { _ in consent.allowed }
        vm.makeSchemaEmbeddingTransport = { SchemaEmbeddingTransport(transport: stub) }
        await vm.connect(profile: profile)
        try await createCustomersAndOrders(on: try #require(vm.session))
        await vm.harvestGraphNow()
        #expect(vm.embeddingDrains.drain(of: profile.id) == nil)

        consent.allowed = true
        vm.schemaEmbeddingConsentChanged(profileID: profile.id)
        while let drain = vm.embeddingDrains.drain(of: profile.id) { await drain.value }
        #expect(Set(stub.requests) == ["customers", "orders"])

        // Withdrawing it stops the drain and starts none.
        consent.allowed = false
        vm.schemaEmbeddingConsentChanged(profileID: profile.id)
        #expect(vm.embeddingDrains.drain(of: profile.id) == nil)
        vm.disconnect()
    }

    @Test func aClosedSessionsCatalogConnectionIsNeverReopened() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()

        vm.disconnect()
        await vm.closingGraphWork?.value

        await #expect(throws: CancellationError.self) { _ = try await vm.metadataConnections.connection(for: session) }
        #expect(await vm.metadataConnections.cachedSessionCount == 0)
    }

    @Test func switchingProfilesLeavesNoCatalogConnectionForTheFirst() async throws {
        let first = ConnectionProfile(driverID: "sqlite", name: "first", filePath: makeSQLiteDB())
        let second = ConnectionProfile(driverID: "sqlite", name: "second", filePath: makeSQLiteDB())
        let (vm, firstSession) = try await connectedWorkspace(first)
        try await createCustomersAndOrders(on: firstSession)
        await vm.harvestGraphNow()

        await vm.connect(profile: second)
        await vm.closingGraphWork?.value
        try await createCustomersAndOrders(on: try #require(vm.session))
        await vm.harvestGraphNow()

        await #expect(throws: CancellationError.self) {
            _ = try await vm.metadataConnections.connection(for: firstSession)
        }
        #expect(await vm.metadataConnections.cachedSessionCount == 1)
        vm.disconnect()
    }

    @Test func closingTheSessionCancelsItsStatisticsRefresh() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)

        await vm.harvestGraphNow()
        let refresh = try #require(vm.statisticsRefresh)
        vm.disconnect()

        #expect(refresh.isCancelled)
        #expect(vm.statisticsRefresh == nil)
    }

    @Test func savingTheOpenConnectionsScopeRunsAPass() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let (vm, session) = try await connectedWorkspace(profile)
        try await createCustomersAndOrders(on: session)
        await vm.harvestGraphNow()
        let model = try #require(vm.schemaScopeModel(profileID: profile.id))
        await model.load()

        try await exec("ALTER TABLE customers ADD COLUMN email TEXT", on: session)
        let before = vm.graphChangedAt
        #expect(await model.save())

        #expect(vm.graphChangedAt != before)
        #expect(try await vm.timelineSnapshots().count == 2)
        vm.disconnect()
    }

    /// The hint is written by the pass that lists the catalog; the workspace
    /// learns it after each completed pass and marks the connection.
    @Test func aLargeCatalogHintMarksTheConnection() async throws {
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        let storePath = tempPath("store")
        let vm = try WorkspaceViewModel(storePath: storePath)
        await vm.connect(profile: profile)
        try await createCustomersAndOrders(on: try #require(vm.session))
        await vm.harvestGraphNow()
        #expect(!vm.profilesNeedingSchemaScope.contains(profile.id))

        // A pass over an unchanged catalog does not list it, so the hint a
        // listing wrote stands.
        let store = try BerryStore(path: storePath)
        try store.updateSchemaGraphState(profileID: profile.id) { $0.hint = "selectSchemas" }
        await vm.harvestGraphNow()
        #expect(vm.profilesNeedingSchemaScope.contains(profile.id))

        try store.updateSchemaGraphState(profileID: profile.id) { $0.hint = nil }
        await vm.harvestGraphNow()
        #expect(!vm.profilesNeedingSchemaScope.contains(profile.id))
        vm.disconnect()
    }

    /// A pass for a profile the workspace has just left can still be waiting
    /// for its session; that pass was cancelled with the session, and must
    /// not be recorded as a connection failure with a backoff.
    @Test func aPassForAProfileBeingLeftIsCancelledNotFailed() async throws {
        let first = ConnectionProfile(driverID: "sqlite", name: "first", filePath: makeSQLiteDB())
        let second = ConnectionProfile(driverID: "sqlite", name: "second", filePath: makeSQLiteDB())
        let (vm, firstSession) = try await connectedWorkspace(first)
        #expect(try vm.harvestSession(for: first.id).id == firstSession.id)
        #expect(throws: WorkspaceViewModel.NoOpenSession.self) { try vm.harvestSession(for: second.id) }

        await vm.connect(profile: second)
        let secondSession = try #require(vm.session)

        #expect(throws: CancellationError.self) { try vm.harvestSession(for: first.id) }
        #expect(try vm.harvestSession(for: second.id).id == secondSession.id)

        vm.disconnect()
        #expect(throws: CancellationError.self) { try vm.harvestSession(for: second.id) }

        await vm.connect(profile: first)
        #expect(try vm.harvestSession(for: first.id).id == vm.session?.id)
        vm.disconnect()
    }
}

/// Holds a closed workspace's teardown before it closes its connections.
private actor TeardownHold {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var quitReturned = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    func markQuitReturned() { quitReturned = true }
}

/// The statements a `StatementRecordingConnection` was given, behind a lock
/// so a test reads them without awaiting the connection.
private final class StatementLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var statements: [String] { lock.withLock { entries } }
    func append(_ sql: String) { lock.withLock { entries.append(sql) } }
}

/// A connection that hands every call to the SQLite connection it wraps and
/// records each statement first, so a workspace test can read what its
/// session's connection was sent while the schema and the rows stay real.
private actor StatementRecordingConnection: DriverConnection {
    nonisolated let id = UUID()
    private nonisolated let inner: any DriverConnection
    private nonisolated let log = StatementLog()

    init(wrapping inner: any DriverConnection) { self.inner = inner }

    nonisolated var statements: [String] { log.statements }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        log.append(sql)
        return inner.execute(sql)
    }

    nonisolated func cancelCurrentQuery() { inner.cancelCurrentQuery() }
    func setDatabase(_ name: String) async throws { try await inner.setDatabase(name) }
    nonisolated var introspector: any Introspector { inner.introspector }
    func ping() async -> Bool { await inner.ping() }
    func close() async { await inner.close() }
}

/// Opens the SQLite file of a profile as a `StatementRecordingConnection`.
/// A workspace connects through `DriverRegistry`, which has one driver per
/// ID, and suites running at the same time register `SQLiteDriver` under
/// `.sqlite` again and again. It registers under `.libsql`, which no test
/// looks up, so it neither replaces a driver another suite connects with
/// nor is replaced by one.
private struct StatementRecordingDriver: DatabaseDriver {
    static let id = DriverID.libsql
    static let displayName = "Recording SQLite"
    static let capabilities = SQLiteDriver.capabilities
    static let dialect: any SQLDialect = SQLiteDriver.dialect

    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let path = config.filePath else {
            throw DriverError.connectionFailed("StatementRecordingDriver needs the path of a SQLite file")
        }
        return StatementRecordingConnection(wrapping: try await SQLiteDriver().connect(.sqlite(path: path)))
    }
}
