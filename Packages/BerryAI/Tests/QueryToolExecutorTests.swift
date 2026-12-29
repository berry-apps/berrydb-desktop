@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryAI

/// A server with one view, as MySQL describes it.
private actor ViewConnection: DriverConnection {
    nonisolated let id = UUID()

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { ViewIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

private struct ViewIntrospector: Introspector {
    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [SchemaObject(kind: .view, name: "late_orders", database: "shop")] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail { throw DriverError.unsupported("not scripted") }
    func tableStats(_ ref: TableRef) async throws -> TableStats { throw DriverError.unsupported("not scripted") }
    func ddl(of object: SchemaObject) async throws -> String {
        "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`10.0.0.1` SQL SECURITY DEFINER VIEW `\(object.name)` AS select 1"
    }
}

/// Approval gate that records what it was asked and returns a scripted answer.
@MainActor
private final class ScriptedGate: AIApprovalGate {
    var decision: Bool
    private(set) var asked: [(sql: String, danger: DangerLevel, autoApprovable: Bool)] = []

    init(_ decision: Bool) { self.decision = decision }

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
        asked.append((sql, danger, autoApprovable))
        return decision
    }
}

@MainActor
private final class SuspendedApprovalGate: AIApprovalGate {
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var decisionContinuation: CheckedContinuation<Bool, Never>?
    private var entered = false

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
        entered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        return await withCheckedContinuation { decisionContinuation = $0 }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }

    func resume(_ decision: Bool) {
        decisionContinuation?.resume(returning: decision)
        decisionContinuation = nil
    }
}

@MainActor
private final class LeaseInvalidator {
    var action: () -> Void = {}
    func invalidate() { action() }
}

/// Serialized: every test calls `DriverRegistry.register(SQLiteDriver.self)`
/// (shared global state, same as `WorkspaceGraphTests`) — running them
/// concurrently is a pre-existing race that grew more likely to manifest as
/// this suite (now 40+ tests) grew across the Artifacts phases.
@MainActor
@Suite("QueryToolExecutor", .serialized)
struct QueryToolExecutorTests {
    private func makeSession(isProduction: Bool = false) async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-ai-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: path), isProduction: isProduction)
        try await drain("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", on: session)
        try await drain("INSERT INTO t (id, name) VALUES (1, 'ann'), (2, 'bob')", on: session)
        return session
    }

    private func drain(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private func decode(_ outcome: ToolOutcome) -> [String: Any] {
        guard let json = outcome.resultJSON,
              let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        else { return [:] }
        return object
    }

    /// The app's routing for these temp-file SQLite sessions: a second
    /// connection to the same file, which refuses writes.
    private func sqliteReadOnlyRoute() -> @MainActor (Session) async -> ReadOnlyRoute {
        let router = ReadOnlyRouter(
            connections: ReadOnlyConnections.unhurried(), tracker: SessionStateTracker(), transactionIsActive: { false }
        )
        return { await router.route(for: $0) }
    }

    private func makeExecutor(
        session: Session,
        gate: ScriptedGate,
        options: QueryToolExecutor.Options = .init(),
        onPropose: @escaping (String, String?) -> Void = { _, _ in },
        queryTimeoutSeconds: TimeInterval = 90
    ) -> QueryToolExecutor {
        QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: gate,
            options: options,
            onPropose: onPropose,
            readOnlyRoute: sqliteReadOnlyRoute(),
            queryTimeoutSeconds: queryTimeoutSeconds
        )
    }

    @Test func invalidatedHostLeaseStopsDatabaseActionAfterApproval() async {
        let gate = SuspendedApprovalGate()
        var actionCount = 0
        let query = QueryToolExecutor(
            gate: gate,
            options: .init(autoApproveSelects: false),
            onPropose: { _, _ in },
            executeStatement: { _, lease, _, _ in
                guard lease.isValid else { return .denied }
                actionCount += 1
                return .payload(["executed": true])
            }
        )
        let router = ToolRouter(routes: [:], fallback: query)
        let host = LocalCapabilityHost(executor: router)
        let spec = AIToolSpec(
            name: "run_sql", description: "Run SQL",
            parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string"}},"required":["sql"]}"#
        )
        _ = try! host.beginTurn(with: [spec])
        try! host.setTransportMode(.legacy)

        let task = Task {
            await host.execute(AIToolCall(
                id: "c", name: "run_sql", args: ["sql": "DELETE FROM users"]
            ))
        }
        await gate.waitUntilEntered()
        host.invalidate()
        gate.resume(true)
        let outcome = await task.value

        #expect(outcome.status == "denied")
        #expect(actionCount == 0)
    }

    @Test func invalidatedLeaseStopsRemainingMultiWrites() async {
        let gate = ScriptedGate(true)
        var actionCount = 0
        let invalidator = LeaseInvalidator()
        let query = QueryToolExecutor(
            gate: gate,
            options: .init(autoApproveSelects: false),
            onPropose: { _, _ in },
            executeStatement: { _, lease, _, _ in
                for _ in 0..<3 {
                    guard lease.isValid else { return .denied }
                    actionCount += 1
                    if actionCount == 1 { invalidator.invalidate() }
                }
                return .payload(["executed": true])
            }
        )
        let host = LocalCapabilityHost(executor: ToolRouter(routes: [:], fallback: query))
        let spec = AIToolSpec(
            name: "run_sql", description: "Run query writes",
            parametersJSON: #"{"type":"object","properties":{"sql":{"type":"string"}},"required":["sql"]}"#
        )
        _ = try! host.beginTurn(with: [spec])
        try! host.setTransportMode(.legacy)
        invalidator.action = { host.invalidate() }

        let outcome = await host.execute(.init(
            id: "c", name: "run_sql", args: ["sql": "db.items.insertMany([])"]
        ))

        #expect(outcome.status == "denied")
        #expect(actionCount == 1)
    }

    @Test func schemaInvalidationSuppressesStaleResult() async {
        let invalidator = LeaseInvalidator()
        let query = QueryToolExecutor(
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            listCollections: {
                invalidator.invalidate()
                return ["stale_collection"]
            }
        )
        let host = LocalCapabilityHost(executor: ToolRouter(routes: [:], fallback: query))
        _ = try! host.beginTurn(with: [
            AIToolSpec(
                name: "get_schema", description: "Schema",
                parametersJSON: #"{"type":"object"}"#
            ),
        ])
        try! host.setTransportMode(.legacy)
        invalidator.action = { host.invalidate() }

        let outcome = await host.execute(.init(id: "c", name: "get_schema", args: [:]))

        #expect(outcome.status == "denied")
        #expect(outcome.resultJSON == nil)
    }

    @Test func getOpenTabsListsNumberedPanes() async throws {
        let session = try await makeSession()
        let snapshot = OpenTabsSnapshot(panes: [
            .init(id: "editor:tab-1", number: 1, focused: true, kind: "editor", title: "a.sql", sql: "SELECT 1"),
            .init(id: "table:tab-2", number: 2, focused: false, kind: "table", title: "users", sql: nil),
        ])
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            readOpenTabs: { snapshot }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_open_tabs", args: [:]))

        #expect(outcome.status == "ok")
        let object = decode(outcome)
        #expect(object["pane_count"] as? Int == 2)
        #expect(object["focused_pane"] as? Int == 1)
        let panes = object["panes"] as? [[String: Any]]
        #expect(panes?.count == 2)
        #expect(panes?[0]["tab_id"] as? String == "editor:tab-1")
        #expect(panes?[0]["kind"] as? String == "editor")
        #expect(panes?[0]["sql"] as? String == "SELECT 1")
        #expect(panes?[1]["tab_id"] as? String == "table:tab-2")
        #expect(panes?[1]["kind"] as? String == "table")
        #expect(panes?[1]["sql"] == nil)
    }

    // MARK: - get_schema mode="overview"|"ddl" (Task 6.1/6.2)

    @Test func getSchemaDefaultsToOverviewWithoutDDL() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let executor = makeExecutor(session: session, gate: gate)

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_schema", args: [:]))

        #expect(outcome.status == "ok")
        #expect(gate.asked.isEmpty)
        let objects = decode(outcome)["objects"] as? [[String: Any]] ?? []
        let table = objects.first { ($0["name"] as? String) == "t" }
        #expect(table?["kind"] as? String == "table")
        #expect(table?["schema"] as? String == "")
        // Task 6.1: the default (no mode / mode="overview") never fetches DDL.
        #expect(table?["ddl"] == nil)
    }

    @Test func getSchemaExplicitOverviewModeMatchesDefault() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "overview"])
        )

        #expect(outcome.status == "ok")
        let objects = decode(outcome)["objects"] as? [[String: Any]] ?? []
        #expect(objects.contains { ($0["name"] as? String) == "t" && $0["ddl"] == nil })
    }

    @Test func getSchemaDDLModeReturnsDDLForNamedTables() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": "t"])
        )

        #expect(outcome.status == "ok")
        let objects = decode(outcome)["objects"] as? [[String: Any]] ?? []
        #expect(objects.count == 1)
        #expect(objects.first?["name"] as? String == "t")
        let ddl = (objects.first?["ddl"] as? String ?? "").uppercased()
        #expect(ddl.contains("CREATE TABLE"))
    }

    @Test func getSchemaDDLHidesThePasswordOfAConnectionString() async throws {
        let session = try await makeSession()
        try await drain("CREATE VIEW remote AS SELECT 'host=db password=hunter2' AS source, name FROM t", on: session)
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": "remote"])
        )
        let entry = try #require((decode(outcome)["objects"] as? [[String: Any]])?.first)
        let ddl = try #require(entry["ddl"] as? String)
        #expect(!ddl.contains("hunter2"))
        #expect(ddl.contains("host=db password=\(SQLSecretRedactor.mask)") && ddl.contains("name FROM t"))
    }

    /// SQLite keeps the text of a view as it was written, so it stands in for
    /// the definitions of other servers.
    @Test func getSchemaDDLHidesThePasswordOfARemoteTable() async throws {
        let session = try await makeSession()
        let forms = [
            "mysql://ann:hun#ter2@db/shop/t", "jdbc:mysql://db/shop?user=ann&password=hunter2",
            #"host "db", password "hunter2""#, "backend/t",
        ]
        let columns = forms.enumerated().map { "'\($1)' AS c\($0)" }.joined(separator: ", ")
        try await drain("CREATE VIEW remote AS SELECT \(columns), name FROM t", on: session)
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": "remote"])
        )
        let entry = try #require((decode(outcome)["objects"] as? [[String: Any]])?.first)
        let ddl = try #require(entry["ddl"] as? String)
        #expect(!ddl.contains("hun") && !ddl.contains("ter2"))
        #expect(ddl.contains("mysql://ann:\(SQLSecretRedactor.mask)@db/shop/t"))
        #expect(ddl.contains(#"host "db", password "\#(SQLSecretRedactor.mask)"#))
        #expect(ddl.contains("'backend/t' AS c3, name FROM t"))
    }

    /// A table's DDL holds all of its constraints and comments, so a wide
    /// one must not fill the model's context, nor be cut unsaid.
    @Test func getSchemaDDLIsBoundedAndNamesWhatIsMissing() async throws {
        let session = try await makeSession()
        let columns = (0..<1_000).map { "column_\($0)_\(String(repeating: "x", count: 80)) TEXT" }
        try await drain("CREATE TABLE a_wide (\n\(columns.joined(separator: ",\n"))\n)", on: session)
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": #"["a_wide","t"]"#])
        )
        let payload = decode(outcome)
        let entry = try #require((payload["objects"] as? [[String: Any]])?.first)
        let ddl = try #require(entry["ddl"] as? String)
        #expect(ddl.count < QueryToolExecutor.ddlCharacterLimit + 100)
        #expect(ddl.contains("\n-- Cut here: "))
        #expect(payload["omitted"] as? [String] == ["t"])
    }

    /// As MySQL and MariaDB write them, with `ANSI_QUOTES` and a role too.
    @Test(arguments: [
        (
            "CREATE ALGORITHM=UNDEFINED DEFINER=`root`@`10.0.0.1` SQL SECURITY DEFINER VIEW `v` AS select 'DEFINER=`a`@`b` '",
            "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `v` AS select 'DEFINER=`a`@`b` '"
        ),
        ("CREATE DEFINER=\"ann \"\"x\"@\"%\" VIEW v AS select 1", "CREATE VIEW v AS select 1"),
        ("CREATE DEFINER=`a``b c`@`%` TRIGGER t", "CREATE TRIGGER t"),
        ("CREATE DEFINER=`admins` SQL SECURITY INVOKER VIEW v", "CREATE SQL SECURITY INVOKER VIEW v"),
        (
            "-- Parts are left out.\n-- CREATE DEFINER=x\n\nCREATE DEFINER=`root`@`10.0.0.1` VIEW v AS select 1",
            "-- Parts are left out.\n-- CREATE DEFINER=x\n\nCREATE VIEW v AS select 1"
        ),
        ("CREATE TABLE t (a int) COMMENT 'DEFINER=`a`@`b` '", "CREATE TABLE t (a int) COMMENT 'DEFINER=`a`@`b` '"),
        ("CREATE VIEW v AS SELECT 1", "CREATE VIEW v AS SELECT 1"),
        (
            "CREATE TABLE `t` (\n  `a` int DEFAULT NULL COMMENT ') ENGINE=FEDERATED'\n) ENGINE=FEDERATED DEFAULT CHARSET=utf8mb4 CONNECTION='mysql://ann:x@10.0.0.1:3306/shop/t'",
            "CREATE TABLE `t` (\n  `a` int DEFAULT NULL COMMENT ') ENGINE=FEDERATED'\n) ENGINE=FEDERATED\n-- The options of the table are not given."
        ),
        (
            "CREATE TABLE `t` (\n  `a` int\n) ENGINE=SPIDER COMMENT='wrapper \"mysql\"'\n PARTITION BY HASH (`a`)\n(PARTITION p0 COMMENT = 'host \"10.0.0.1\"')",
            "CREATE TABLE `t` (\n  `a` int\n) ENGINE=SPIDER\n-- The options of the table are not given."
        ),
        ("CREATE TABLE `t` (\n  `a` int\n) ENGINE=InnoDB COMMENT='notes'", "CREATE TABLE `t` (\n  `a` int\n) ENGINE=InnoDB COMMENT='notes'"),
        (
            "CREATE TABLE `t` (\n  `a` int\n) ENGINE=SPHINX CONNECTION='sphinx://10.0.0.1:9312/t'",
            "CREATE TABLE `t` (\n  `a` int\n) ENGINE=SPHINX\n-- The options of the table are not given."
        ),
        (
            "CREATE TRIGGER stamp ON orders WITH EXECUTE AS N'o''neil' AFTER INSERT AS EXEC as user = 'ann'; SELECT 'ann'",
            "CREATE TRIGGER stamp ON orders WITH EXECUTE AS N'(left out)' AFTER INSERT AS EXEC as user = '(left out)'; SELECT 'ann'"
        ),
        ("CREATE TRIGGER stamp ON orders WITH EXECUTE AS OWNER AFTER INSERT AS SELECT 'a'", "CREATE TRIGGER stamp ON orders WITH EXECUTE AS OWNER AFTER INSERT AS SELECT 'a'"),
    ])
    func aDefinitionComesWithoutTheAccountsInIt(ddl: String, expected: String) {
        #expect(QueryToolExecutor.withoutAccounts(ddl) == expected)
    }

    @Test func getSchemaDDLGivesNoAccount() async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: .sqlite(path: ":memory:"),
            connection: ViewConnection(), capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "MySQL", tunnel: nil, recordHistory: false
        )
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": "late_orders"])
        )
        let entry = try #require((decode(outcome)["objects"] as? [[String: Any]])?.first)
        #expect(entry["ddl"] as? String == "CREATE ALGORITHM=UNDEFINED SQL SECURITY DEFINER VIEW `late_orders` AS select 1")
    }

    @Test func getSchemaDDLModeRequiresNonEmptyTables() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl"])
        )

        #expect(outcome.status == "error")
    }

    @Test func getSchemaDDLModeRejectsTooManyTables() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let tooMany = (0..<51).map { "table_\($0)" }.joined(separator: ",")

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": tooMany])
        )

        #expect(outcome.status == "error")
    }

    @Test func getSchemaDDLModeSkipsUnknownTableNamesSilently() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_schema", args: ["mode": "ddl", "tables": "does_not_exist"])
        )

        #expect(outcome.status == "ok")
        let objects = decode(outcome)["objects"] as? [[String: Any]] ?? []
        #expect(objects.isEmpty)
    }

    @Test func getSchemaOverviewOrdersEntriesByName() async throws {
        let session = try await makeSession()
        try await drain("CREATE TABLE zeta (id INTEGER)", on: session)
        try await drain("CREATE TABLE alpha (id INTEGER)", on: session)
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_schema", args: [:]))

        let names = (decode(outcome)["objects"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(names.contains("alpha") && names.contains("zeta"))
        #expect(names == names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    @Test func getSchemaOverviewIsBoundedInSize() async throws {
        let session = try await makeSession()
        for i in 0..<310 {
            try await drain("CREATE TABLE extra_\(i) (id INTEGER)", on: session)
        }
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))

        let outcome = await executor.execute(AIToolCall(id: "c", name: "get_schema", args: [:]))

        let objects = decode(outcome)["objects"] as? [[String: Any]] ?? []
        #expect(objects.count == 300) // bounded (Self.overviewLimit), not 311
    }

    @Test func getSchemaOverviewCachesUnchangedSchema() async throws {
        let session = try await makeSession()
        let catalog = SchemaCatalog(session: session)
        let executor = QueryToolExecutor(session: session, catalog: catalog, gate: ScriptedGate(false), onPropose: { _, _ in })

        let first = await executor.execute(AIToolCall(id: "c1", name: "get_schema", args: [:]))
        let second = await executor.execute(AIToolCall(id: "c2", name: "get_schema", args: [:]))

        #expect(first.resultJSON == second.resultJSON)
        #expect(executor.overviewBuildCount == 1) // second call was a cache hit
    }

    @Test func getSchemaOverviewRebuildsAfterExplicitSchemaRefresh() async throws {
        let session = try await makeSession()
        let catalog = SchemaCatalog(session: session)
        let executor = QueryToolExecutor(session: session, catalog: catalog, gate: ScriptedGate(false), onPropose: { _, _ in })

        _ = await executor.execute(AIToolCall(id: "c1", name: "get_schema", args: [:]))
        #expect(executor.overviewBuildCount == 1)

 // Explicit schema refresh (WorkspaceViewModel.refreshSchema()
        // calls catalog.invalidate() on this same actor before re-reading objects).
        try await drain("CREATE TABLE fresh (id INTEGER)", on: session)
        await catalog.invalidate()

        let outcome = await executor.execute(AIToolCall(id: "c2", name: "get_schema", args: [:]))

        #expect(executor.overviewBuildCount == 2) // digest changed → cache rebuilt
        let names = (decode(outcome)["objects"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        #expect(names.contains("fresh"))
    }

    @Test func getSchemaOverviewDedupesConcurrentCallers() async throws {
        let session = try await makeSession()
        let catalog = SchemaCatalog(session: session)
        let executor = QueryToolExecutor(session: session, catalog: catalog, gate: ScriptedGate(false), onPropose: { _, _ in })

        async let r1 = executor.execute(AIToolCall(id: "c1", name: "get_schema", args: [:]))
        async let r2 = executor.execute(AIToolCall(id: "c2", name: "get_schema", args: [:]))
        async let r3 = executor.execute(AIToolCall(id: "c3", name: "get_schema", args: [:]))
        let outcomes = await [r1, r2, r3]

        #expect(outcomes.allSatisfy { $0.status == "ok" })
        #expect(outcomes.allSatisfy { $0.resultJSON == outcomes.first?.resultJSON })
        // overviewFetchCount (not overviewBuildCount — the digest cache alone
        // could also hold that at 1) proves the 3 concurrent callers shared
        // one catalog.objects() fetch instead of racing 3 independent ones.
        #expect(executor.overviewFetchCount == 1)
    }

    @Test func proposeSQLInsertsIntoEditorWithoutRunning() async throws {
        let session = try await makeSession()
        var proposed: String?
        let executor = makeExecutor(session: session, gate: ScriptedGate(false)) { sql, _ in proposed = sql }

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "propose_sql", args: ["sql": "DELETE FROM t"])
        )

        #expect(outcome.status == "ok")
        #expect(proposed == "DELETE FROM t")
        // Nothing ran: both rows are still there.
        var count = 0
        for try await event in session.connection.execute("SELECT count(*) FROM t") {
            if case let .rows(batch) = event { count = batch.count }
        }
        #expect(count == 1) // one row: the count(*) scalar
    }

    @Test func runSQLAutoApprovesSafeSelectAndSamples() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false) // would deny if consulted
        let executor = makeExecutor(session: session, gate: gate)

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT id, name FROM t ORDER BY id"])
        )

        #expect(outcome.status == "ok")
        #expect(gate.asked.isEmpty) // safe SELECT auto-approved, no prompt
        let object = decode(outcome)
        #expect(object["columns"] as? [String] == ["id", "name"])
        let rows = object["rows"] as? [[Any]] ?? []
        #expect(rows.count == 2)
        #expect(object["truncated"] as? Bool == false)
    }

    @Test func runSQLWriteAlwaysPromptsEvenWhenLexicallySafe() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(true)
        let executor = makeExecutor(session: session, gate: gate)

        // A plain INSERT is DangerLevel.safe on a non-production connection, yet
 // AI writes must always be approved.
        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "INSERT INTO t (id, name) VALUES (3, 'cal')"])
        )

        #expect(outcome.status == "ok")
        #expect(gate.asked.count == 1)
        #expect(gate.asked.first?.autoApprovable == false)
    }

    /// Declines every prompt for one session. The prompter slot is
    /// process-wide, so for any other session it answers as if no prompter
    /// were installed, and suites running at the same time are unaffected.
    private struct DeclinesPromptsFor: WritePrompter {
        let sessionID: UUID

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            guard prompt.target.sessionID == sessionID else {
                return prompt.isProduction ? .declined : .approved(typed: prompt.expectedTypedName)
            }
            return .declined
        }
    }

    /// Regression: a soft-delete statement (DELETE with a WHERE,
    /// non-production) already approved through the chat's own `gate` hit
    /// a SECOND confirmation inside QueryService itself — a blocking native
    /// alert invisible to the chat UI, which read as the whole tool call
    /// hanging. Installing a prompter that declines everything proves the
    /// write gate never shows it for this statement: it must still succeed.
    @Test func runSQLDoesNotDoubleConfirmASoftDeleteAlreadyApprovedByTheChatGate() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(true)
        let executor = makeExecutor(session: session, gate: gate)

        let previousPrompter = QueryService.writePrompter
        QueryService.writePrompter = DeclinesPromptsFor(sessionID: session.id)
        defer { QueryService.writePrompter = previousPrompter }

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "DELETE FROM t WHERE id = 1"])
        )

        #expect(outcome.status == "ok")
        #expect(gate.asked.count == 1)
        #expect(gate.asked.first?.danger == .confirm(.deleteData))

        QueryService.writePrompter = previousPrompter
        var rowCount = 0
        for try await event in session.connection.execute("SELECT id FROM t") {
            if case let .rows(batch) = event { rowCount += batch.count }
        }
        #expect(rowCount == 1, "the approved DELETE must actually have run")
    }

    /// Counts the prompts for one session. The prompter slot is
    /// process-wide, so for any other session it answers as if no prompter
    /// were installed.
    private final class CountsPromptsFor: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        let sessionID: UUID

        init(sessionID: UUID) { self.sessionID = sessionID }

        var count: Int { lock.withLock { asked } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            guard prompt.target.sessionID == sessionID else {
                return prompt.isProduction ? .declined : .approved(typed: prompt.expectedTypedName)
            }
            lock.withLock { asked += 1 }
            return .declined
        }
    }

    /// A write on production is confirmed once, on the card: the write gate
    /// asks the card's answer, and the installed prompter, whose native
    /// alert the chat does not show, is never asked.
    @Test func approvalCardPresenterReplacesInterimPresenter() async throws {
        let session = try await makeSession(isProduction: true)
        let gate = ScriptedGate(true)
        let executor = makeExecutor(session: session, gate: gate)

        let installed = CountsPromptsFor(sessionID: session.id)
        let previousPrompter = QueryService.writePrompter
        QueryService.writePrompter = installed
        defer { QueryService.writePrompter = previousPrompter }

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "INSERT INTO t (id, name) VALUES (3, 'cal')"])
        )

        #expect(outcome.status == "ok")
        #expect(gate.asked.map(\.danger) == [.confirm(.writeOnProduction)])
        #expect(installed.count == 0)
        var rowCount = 0
        for try await event in session.connection.execute("SELECT id FROM t") {
            if case let .rows(batch) = event { rowCount += batch.count }
        }
        #expect(rowCount == 3)
    }

    private func gateApproves(
        _ operations: [ClassifiedOperation], isProduction: Bool, card: AIApprovalCardPrompter
    ) async -> Bool {
        await ProtectionGate.authorize(
            .classified(
                operations,
                target: WriteTarget(sessionID: UUID(), connectionName: "orders", databaseName: nil, driver: nil)
            ),
            policy: ProtectionPolicy(isProduction: isProduction, softDeletionConfirms: true),
            presenter: card
        ) != nil
    }

    /// The card answers the gate only for what it showed.
    @Test func approvalCardAnswersOnlyThePromptItShowed() async {
        let insert = ClassifiedOperation(
            effect: .dataWrite(.insert, hasTopLevelWhere: true), display: "db.users.insertOne({})", typedName: nil
        )
        let dropUser = ClassifiedOperation(effect: .accountDrop, display: #"db.dropUser("ann")"#, typedName: "ann")
        let clicked = AIApprovalCardPrompter(shown: .confirm(.writeOnProduction), typed: nil)
        let dropAccount = DangerLevel.typedConfirm(objectName: "ann", reason: .dropAccount)

        #expect(await gateApproves([insert], isProduction: true, card: clicked))
        #expect(await gateApproves([insert], isProduction: true, card: .noCard) == false)
        #expect(await gateApproves([dropUser], isProduction: true, card: clicked) == false)
        #expect(await gateApproves(
            [dropUser], isProduction: true, card: AIApprovalCardPrompter(shown: dropAccount, typed: "ann")
        ))
        #expect(await gateApproves(
            [dropUser], isProduction: true, card: AIApprovalCardPrompter(shown: dropAccount, typed: "an")
        ) == false)
        // A card that asked for another name does not answer this prompt.
        #expect(await gateApproves(
            [dropUser], isProduction: true,
            card: AIApprovalCardPrompter(shown: .typedConfirm(objectName: "bob", reason: .dropAccount), typed: "ann")
        ) == false)
        // A card that claimed the statement safe confirmed nothing.
        #expect(await gateApproves([insert], isProduction: true, card: AIApprovalCardPrompter(shown: .safe, typed: nil)) == false)
    }

    @MainActor
    private final class TypingGate: AIApprovalGate {
        let typed: String?
        private(set) var typedCards: [DangerLevel] = []
        private(set) var clickCards = 0

        init(typed: String?) { self.typed = typed }

        func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
            clickCards += 1
            return true
        }

        func approveTyped(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> String? {
            typedCards.append(danger)
            return typed
        }
    }

    /// A statement for a document, vector or search store that the gate
    /// confirms with a typed name gets a card with a field for it, and the
    /// boundary receives the card's answer for the gate.
    @Test func directStatementAtATypedLevelCarriesTheTypedNameToTheBoundary() async {
        let level = DangerLevel.typedConfirm(objectName: "orders", reason: .batchOnProduction(count: 2))
        let gate = TypingGate(typed: "orders")
        var cards: [AIApprovalCardPrompter] = []
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { _, _, _, card in
                cards.append(card)
                return .payload(["executed": true])
            },
            directStatementDanger: { _ in level }
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "run_sql", args: ["sql": "db.users.insertMany([{a: 1}, {a: 2}])"]
        ))

        #expect(outcome.status == "ok")
        #expect(gate.typedCards == [level])
        #expect(gate.clickCards == 0)
        #expect(cards == [AIApprovalCardPrompter(shown: level, typed: "orders")])
    }

    /// A gate with no field to type into denies such a statement, as it
    /// denies a SQL statement at that level.
    @Test func directStatementAtATypedLevelIsDeniedWithoutATypedCard() async {
        let gate = ScriptedGate(true)
        var executed = 0
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { _, _, _, _ in
                executed += 1
                return .payload(["executed": true])
            },
            directStatementDanger: { _ in .typedConfirm(objectName: "orders", reason: .batchOnProduction(count: 2)) }
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "run_sql", args: ["sql": "db.users.insertMany([{a: 1}, {a: 2}])"]
        ))

        #expect(outcome.status == "denied")
        #expect(gate.asked.isEmpty)
        #expect(executed == 0)
    }

    /// The card of a direct statement shows the level the boundary reports,
    /// and a write the boundary's gate refused is an error the model reads.
    @Test func directStatementShowsTheBoundaryLevelAndReportsARefusedWrite() async {
        let gate = ScriptedGate(true)
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { _, _, _, _ in .failed("Write was not approved") },
            directStatementDanger: { _ in .confirm(.writeOnProduction) }
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "run_sql", args: ["sql": "db.users.insertOne({a: 1})"]
        ))

        #expect(gate.asked.map(\.danger) == [.confirm(.writeOnProduction)])
        #expect(outcome == .failed("Write was not approved"))
    }

    @Test func runSQLDeniedByGateDoesNotRun() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let executor = makeExecutor(session: session, gate: gate)

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "DELETE FROM t"])
        )

        #expect(outcome.status == "denied")
        #expect(gate.asked.count == 1)
        // Rows untouched.
        var rowCount = 0
        for try await event in session.connection.execute("SELECT id FROM t") {
            if case let .rows(batch) = event { rowCount += batch.count }
        }
        #expect(rowCount == 2)
    }

    // MARK: Auto-run is limited to statements that are read-only throughout

    private func rowCount(in session: Session) async throws -> Int {
        var count = 0
        for try await event in session.connection.execute("SELECT id FROM t") {
            if case let .rows(batch) = event { count += batch.count }
        }
        return count
    }

    /// The SQLite driver runs every statement in the text it is given, so a
    /// write after a leading SELECT would run with the SELECT's auto-approval.
    @Test func runSQLAsksBeforeAWriteThatFollowsASelect() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let executor = makeExecutor(session: session, gate: gate)

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT id FROM t; DELETE FROM t"])
        )

        #expect(outcome.status == "denied")
        #expect(gate.asked.count == 1)
        #expect(gate.asked.first?.autoApprovable == false)
        #expect(try await rowCount(in: session) == 2)
    }

    @Test func runSQLAsksBeforeADataModifyingCTE() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let executor = makeExecutor(session: session, gate: gate)

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: [
            "sql": "WITH d AS (DELETE FROM t WHERE id < 100 RETURNING *) SELECT count(*) FROM d",
        ]))

        #expect(outcome.status == "denied")
        #expect(gate.asked.count == 1)
        #expect(gate.asked.first?.autoApprovable == false)
        // The card carries the delete warning, not a plain read.
        #expect(gate.asked.first?.danger == .confirm(.deleteData))
    }

    @Test func runSQLAsksBeforeAMongoWriteWhoseArgumentsMentionARead() async {
        let gate = ScriptedGate(false)
        var executed: [String] = []
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { sql, _, _, _ in
                executed.append(sql)
                return .payload(["executed": true])
            }
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "run_sql", args: ["sql": #"db.users.deleteMany({note: ".find("})"#]
        ))

        #expect(outcome.status == "denied")
        #expect(gate.asked.count == 1)
        #expect(executed.isEmpty)
    }

    /// With auto-run off, a proven read still reaches the gate marked as such,
    /// so a trust the card holds (Run All Safe) can cover it; a write never is.
    @Test func gateLearnsWhichStatementsAreReadOnlyWhenAutoRunIsOff() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let executor = makeExecutor(session: session, gate: gate, options: .init(autoApproveSelects: false))

        _ = await executor.execute(AIToolCall(id: "a", name: "run_sql", args: ["sql": "SELECT id FROM t"]))
        _ = await executor.execute(AIToolCall(id: "b", name: "run_sql", args: ["sql": "INSERT INTO t (id) VALUES (9)"]))
        _ = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT id FROM t; DELETE FROM t"]))

        #expect(gate.asked.map(\.autoApprovable) == [true, false, false])
    }

    /// Guard for the test above: a read whose filter mentions a write method
    /// still runs without a card.
    @Test func runSQLAutoRunsAMongoFindWhoseFilterMentionsAWrite() async {
        let gate = ScriptedGate(false)
        var executed: [String] = []
        let executor = QueryToolExecutor(
            gate: gate,
            onPropose: { _, _ in },
            executeStatement: { sql, _, _, _ in
                executed.append(sql)
                return .payload(["executed": true])
            }
        )
        let sql = #"db.users.find({note: "deleteMany"})"#

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": sql]))

        #expect(outcome.status == "ok")
        #expect(gate.asked.isEmpty)
        #expect(executed == [sql])
    }

    /// Regression: a real database round-trip from run_sql must not be able
    /// to hang forever — PostgresNIO (and the other drivers) set no query
    /// timeout of their own, so a connection gone quietly dead mid-query
    /// (server already gone, socket wedged by a network blip) otherwise
    /// blocks indefinitely, and every later run_sql queues behind the same
    /// stuck connection. A `queryTimeoutSeconds` of 0 forces the timeout
    /// side of the race to win even against a normal, healthy query — this
    /// checks the race mechanism itself returns a clear error quickly rather
    /// than exercising an actual hang (which real drivers don't offer a
    /// clean way to simulate in a test).
    @Test func runSQLTimesOutInsteadOfHangingForever() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(true)
        let executor = makeExecutor(session: session, gate: gate, queryTimeoutSeconds: 0)

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT id, name FROM t ORDER BY id"])
        )

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("timed out") == true)
    }

    @Test func getSampleRowsDeniedWhenAI06Off() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(true))

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "t"])
        )

        #expect(outcome.status == "denied")
    }

    @Test func getSampleRowsRunsWhenAI06On() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(
            session: session,
            gate: ScriptedGate(false),
            options: .init(allowSampleRows: true)
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "t"])
        )

        #expect(outcome.status == "ok")
        let rows = decode(outcome)["rows"] as? [[Any]] ?? []
        #expect(rows.count == 2)
    }

    @Test func parseTableRefResolvesQualifiedAndUnambiguousNames() {
        let objects = [
            SchemaObject(kind: .table, name: "items", database: "s1"),
            SchemaObject(kind: .table, name: "orders", database: "s1"),
            SchemaObject(kind: .table, name: "items", database: "s2")
        ]

        // 1. Explicit schema syntax
        let explicit = QueryToolExecutor.parseTableRef("s2.items", in: objects)
        if case .success(let ref) = explicit {
            #expect(ref.database == "s2")
            #expect(ref.name == "items")
        } else {
            Issue.record("Expected success for s2.items")
        }

        // 2. Unambiguous bare name
        let unambiguous = QueryToolExecutor.parseTableRef("orders", in: objects)
        if case .success(let ref) = unambiguous {
            #expect(ref.database == "s1")
            #expect(ref.name == "orders")
        } else {
            Issue.record("Expected success for unambiguous orders")
        }

        // 3. Ambiguous bare name
        let ambiguous = QueryToolExecutor.parseTableRef("items", in: objects)
        if case .failure(let error) = ambiguous {
            #expect(error.contains("ambiguous"))
            #expect(error.contains("s1") && error.contains("s2"))
        } else {
            Issue.record("Expected failure for ambiguous items")
        }
    }

    @Test func parseTableRefHandlesEdgeCases() {
        let objects = [
            SchemaObject(kind: .table, name: "Users", database: "auth"),
            SchemaObject(kind: .view, name: "Users", database: "public"),
            SchemaObject(kind: .table, name: "profiles", database: "public"),
            SchemaObject(kind: .table, name: "bare_only")
        ]

        // Quoted explicit table ref
        let quoted = QueryToolExecutor.parseTableRef("\"auth\".\"Users\"", in: objects)
        if case .success(let ref) = quoted {
            #expect(ref.database == "auth")
            #expect(ref.name == "Users")
        } else {
            Issue.record("Expected success for quoted ref")
        }

        // Case insensitivity for unambiguous
        let caseInsensitive = QueryToolExecutor.parseTableRef("PROFILES", in: objects)
        if case .success(let ref) = caseInsensitive {
            #expect(ref.database == "public")
            #expect(ref.name == "profiles")
        } else {
            Issue.record("Expected success for case-insensitive match")
        }

        // Ambiguous table across schemas returns error with both schemas
        let ambiguous = QueryToolExecutor.parseTableRef("users", in: objects)
        if case .failure(let error) = ambiguous {
            #expect(error.contains("Table 'users' is ambiguous across schemas (auth, public)"))
        } else {
            Issue.record("Expected failure for ambiguous users")
        }

        // Object with nil database resolves cleanly
        let bare = QueryToolExecutor.parseTableRef("bare_only", in: objects)
        if case .success(let ref) = bare {
            #expect(ref.database == nil)
            #expect(ref.name == "bare_only")
        } else {
            Issue.record("Expected success for bare_only")
        }

        // Unknown bare table falls back to TableRef with name
        let unknown = QueryToolExecutor.parseTableRef("nonexistent", in: objects)
        if case .success(let ref) = unknown {
            #expect(ref.database == nil)
            #expect(ref.name == "nonexistent")
        } else {
            Issue.record("Expected fallback for nonexistent")
        }
    }

    @Test func getSampleRowsRunsWithQualifiedTableName() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(
            session: session,
            gate: ScriptedGate(false),
            options: .init(allowSampleRows: true)
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_sample_rows", args: ["table": "main.t"])
        )

        #expect(outcome.status == "ok")
        let rows = decode(outcome)["rows"] as? [[Any]] ?? []
        #expect(rows.count == 2)
    }

    @Test func unknownToolIsAnError() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(true))
        let outcome = await executor.execute(AIToolCall(id: "c", name: "drop_everything", args: [:]))
        #expect(outcome.status == "error")
    }

 // MARK: - SQL-tab tools

    @Test func readCurrentTabReturnsSnapshot() async throws {
        let session = try await makeSession()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            readAnyTab: { request in
                #expect(request == TabRequest())
                let query = ActiveTabSnapshot(
                    tabID: "editor:tab-9", tabTitle: "Untitled", text: "SELECT 1;",
                    cursorLocation: 3, selectedRange: NSRange(location: 0, length: 0), pane: 1
                )
                return TabAnswer(tabID: "editor:tab-9", kind: "editor", title: "Untitled", pane: 1, query: query, facts: "One result: 3 rows.")
            }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "read_current_tab", args: [:]))

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        #expect(obj["tab_id"] as? String == "editor:tab-9")
        #expect(obj["tab_title"] as? String == "Untitled")
        #expect(obj["text"] as? String == "SELECT 1;")
        #expect(obj["cursor_location"] as? Int == 3)
        #expect(obj["pane"] as? Int == 1)
        let range = obj["selected_range"] as? [String: Any]
        #expect(range?["location"] as? Int == 0)
        #expect(obj["facts"] as? String == "One result: 3 rows.")
        #expect(obj["note"] as? String == TabTool.isData)
        #expect(obj["next_from"] == nil)
    }

    /// A diagram has no text. The answer says how to get what it left out,
    /// since a service can have a description of the tool that is older.
    @Test func readCurrentTabReadsAPartOfAnyTab() async throws {
        let session = try await makeSession()
        var asked: [TabRequest] = []
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            readAnyTab: { request in
                asked.append(request)
                return TabAnswer(tabID: "diagram:shop", kind: "diagram", title: "shop", pane: nil, facts: "Listed here: 40 of 312 tables.", next: 41)
            }
        )

        let args = ["tab_id": " diagram:shop ", "from": "1", "find": ""]
        let outcome = await executor.execute(AIToolCall(id: "c", name: "read_current_tab", args: args))

        #expect(asked == [TabRequest(tabID: "diagram:shop")])
        let obj = decode(outcome)
        #expect(obj["kind"] as? String == "diagram")
        #expect(obj["facts"] as? String == "Listed here: 40 of 312 tables.")
        #expect(obj["text"] == nil && obj["pane"] == nil)
        #expect(obj["next_from"] as? Int == 41)
        #expect((obj["more"] as? String)?.contains("tab_id diagram:shop and from 41") == true)
        _ = await executor.execute(AIToolCall(id: "d", name: "read_current_tab", args: ["from": "41", "find": "orders"]))
        #expect(asked.last == TabRequest(from: 41, find: "orders"))
    }

    @Test func readCurrentTabFailsWhenNoTabIsThere() async throws {
        let session = try await makeSession()
        // Default readAnyTab returns nil.
        let unknown = await makeExecutor(session: session, gate: ScriptedGate(false))
            .execute(AIToolCall(id: "c", name: "read_current_tab", args: ["tab_id": "editor:gone"]))
        #expect(unknown.status == "error" && "\(unknown)".contains("get_ui_state"))
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(AIToolCall(id: "c", name: "read_current_tab", args: [:]))
        #expect(outcome.status == "error")
    }

    @Test func runTabStatementsRunsEachAndStopsOnDenial() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false) // denies the write
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: gate,
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t ORDER BY id", "DELETE FROM t"] },
            readOnlyRoute: sqliteReadOnlyRoute()
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        let stmts = obj["statements"] as? [[String: Any]] ?? []
        #expect(stmts.count == 1) // SELECT auto-approved & ran; DELETE denied → stop
        #expect(stmts.first?["sql"] as? String == "SELECT id FROM t ORDER BY id")
        #expect(obj["stopped_early"] as? Bool == true)
        // The DELETE never ran: both rows remain.
        var rowCount = 0
        for try await event in session.connection.execute("SELECT id FROM t") {
            if case let .rows(batch) = event { rowCount += batch.count }
        }
        #expect(rowCount == 2)
    }

    @Test func runTabStatementsFailsWhenNoStatements() async throws {
        let session = try await makeSession()
        // Default activeTabStatements returns [].
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "cursor"]))
        #expect(outcome.status == "error")
    }

    @Test(arguments: [("run_tab_statements", ["which": "all"]), ("explain_query", [:])])
    func aTabThatCannotBeCutSaysWhy(tool: String, args: [String: String]) async throws {
        struct Refusal: LocalizedError { var errorDescription: String? { "Line 2: put DELIMITER // before it" } }
        let session = try await makeSession()
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            activeTabStatements: { _ in throw Refusal() }
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: tool, args: args))
        #expect(outcome.status == "error")
        #expect("\(outcome)".contains("put DELIMITER // before it"))
    }

    @Test func runTabStatementsStopsEarlyWhenDeadlineExpires() async throws {
        let session = try await makeSession()
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t ORDER BY id", "SELECT name FROM t"] },
            executionDeadlineSeconds: 0
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        #expect(obj["stopped_early"] as? Bool == true)
        let stmts = obj["statements"] as? [[String: Any]] ?? []
        #expect(stmts.count == 1)
        #expect(stmts.first?["error"] as? String == "Execution stopped: tool deadline (110s) exceeded")
    }

    /// The second approval takes longer than the whole budget on the
    /// executor's clock, so the second statement reports the deadline.
    @Test func runTabStatementsStopsEarlyWhenCumulativeExecutionExceedsBudget() async throws {
        final class SlowSecondApprovalGate: AIApprovalGate {
            let clock: TestClock
            var count = 0
            init(clock: TestClock) { self.clock = clock }
            func approve(sql: String, danger: DangerLevel, autoApprovable: Bool, timeoutSeconds: TimeInterval) async -> Bool {
                approve()
            }
            func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
                approve()
            }
            private func approve() -> Bool {
                count += 1
                if count == 2 { clock.advance(by: 0.25) }
                return true
            }
        }
        let clock = TestClock()
        let executor = QueryToolExecutor(
            gate: SlowSecondApprovalGate(clock: clock),
            options: .init(autoApproveSelects: false),
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT 1", "SELECT 2"] },
            executeStatement: { _, _, _, _ in .payload(["rows": []]) },
            executionDeadlineSeconds: 0.2,
            now: { clock.now }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        #expect(obj["stopped_early"] as? Bool == true)
        let stmts = obj["statements"] as? [[String: Any]] ?? []
        try #require(stmts.count == 2)
        #expect(stmts[0]["sql"] as? String == "SELECT 1")
        #expect(stmts[1]["sql"] as? String == "SELECT 2")
        #expect((stmts[1]["error"] as? String)?.contains("deadline") == true)
    }

    /// The executor's clock stands still, so the second statement starts
    /// with the whole budget left and the query's own timeout, which is
    /// real time, ends it.
    @Test func runTabStatementsQueryTimesOutWhenRemainingBudgetIsExceeded() async throws {
        let clock = TestClock()
        let executor = QueryToolExecutor(
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT 1", "SELECT 2"] },
            executeStatement: { sql, lease, _, _ in
                if sql == "SELECT 2" {
                    try? await Task.sleep(for: .seconds(600))
                }
                return .payload(["rows": []])
            },
            executionDeadlineSeconds: 0.15,
            now: { clock.now }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        #expect(obj["stopped_early"] as? Bool == true)
        let stmts = obj["statements"] as? [[String: Any]] ?? []
        try #require(stmts.count == 2)
        #expect(stmts[0]["sql"] as? String == "SELECT 1")
        #expect(stmts[1]["sql"] as? String == "SELECT 2")
        #expect((stmts[1]["error"] as? String)?.contains("timed out") == true)
    }

    @Test func explainQueryReturnsPlanTree() async throws {
        let session = try await makeSession()
        let router = PlanRouter.unhurried()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(true),
            onPropose: { _, _ in },
            activeTabStatements: { mode in mode == "cursor" ? ["SELECT id, name FROM t WHERE id = 1"] : [] },
            planRouter: { router }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        #expect(outcome.status == "ok")
        // SQLite EXPLAIN QUERY PLAN → id/parent/detail → a PlanNode tree, not raw rows.
        let plan = decode(outcome)["plan"] as? [[String: Any]]
        #expect(plan != nil)
        #expect((plan?.isEmpty ?? true) == false)
    }

    /// The SQLite connection runs the plan when asked; the capability the
    /// session reports is what must stop it, before the approval card.
    @Test func explainQueryFailsWithoutExplainCapability() async throws {
        let sqlite = try await makeSession()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: sqlite.config,
            connection: sqlite.connection, capabilities: Capabilities(explain: false), dialect: sqlite.dialect,
            driverDisplayName: sqlite.driverDisplayName, tunnel: nil, recordHistory: false
        )
        let gate = ScriptedGate(true)
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: gate,
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t"] }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("EXPLAIN is not available for this connection") == true)
        #expect(gate.asked.isEmpty)
    }

    @Test func explainQueryAlwaysAsksAndHonorsDenial() async throws {
        let session = try await makeSession()
        let gate = ScriptedGate(false)
        let router = PlanRouter.unhurried()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: gate,
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t"] },
            planRouter: { router }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        // Even the plan of a plain SELECT is asked for, and a denial stops it.
        #expect(outcome.status == "denied")
        #expect(gate.asked.count == 1)
    }

    @Test func explainQueryDeniesTypedConfirmWithoutAskingGate() async throws {
        let session = try await makeSession(isProduction: true)
        let gate = ScriptedGate(true)
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: gate,
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["DROP TABLE t"] }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        #expect(outcome.status == "denied")
        #expect(gate.asked.isEmpty)
    }

    /// On production the explain's card is its one confirmation too: the
    /// plan of a write runs after the card, and the installed prompter is
    /// never asked.
    @Test func explainQueryOnProductionIsConfirmedOnTheCardAlone() async throws {
        let session = try await makeSession(isProduction: true)
        let gate = ScriptedGate(true)
        let router = PlanRouter.unhurried()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: gate,
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["DELETE FROM t WHERE id = 1"] },
            planRouter: { router }
        )
        let installed = CountsPromptsFor(sessionID: session.id)
        let previousPrompter = QueryService.writePrompter
        QueryService.writePrompter = installed
        defer { QueryService.writePrompter = previousPrompter }

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: ["analyze": "true"]))

        #expect(outcome.status == "ok")
        #expect(gate.asked.map(\.danger) == [.confirm(.writeOnProduction)])
        #expect(installed.count == 0)
    }

    @Test func drainSampleTimesOutPromptlyEvenWhenQueryIgnoresCancellation() async throws {
        final class HungContinuationHolder: @unchecked Sendable {
            var cont: CheckedContinuation<Void, Never>?
        }
        let holder = HungContinuationHolder()
        defer {
            holder.cont?.resume()
        }

        final class WorkStartedSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var isStarted = false
            private var waiter: CheckedContinuation<Void, Never>?

            func signalStarted() {
                lock.lock()
                isStarted = true
                let cont = waiter
                waiter = nil
                lock.unlock()
                cont?.resume()
            }

            func waitUntilStarted() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if isStarted {
                        lock.unlock()
                        cont.resume()
                    } else {
                        waiter = cont
                        lock.unlock()
                    }
                }
            }
        }
        let signal = WorkStartedSignal()

        let executor = QueryToolExecutor(
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            executeStatement: { _, _, _, _ in
                signal.signalStarted()
                // Simulates a stuck thread/socket that completely ignores cancellation
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    holder.cont = continuation
                }
                return .payload([:])
            },
            queryTimeoutSeconds: 0.1 // Positive timeout!
        )

        let executeTask = Task {
            await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT 1"]))
        }

        // Handshake: Wait until the query has actually started and is stuck
        await signal.waitUntilStarted()

        let outcome = await executeTask.value

        // The query never answers, so only its timeout ends the call.
        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("timed out") == true)
    }

    @Test func timeoutRacePreCancelledTaskThrowsCancellationAndNeverRunsWork() async throws {
        final class WorkFlag: @unchecked Sendable {
            var executed = false
        }
        let flag = WorkFlag()
        let task = Task<Void, any Error> {
            try await Task.sleep(nanoseconds: 1_000_000)
            _ = try await QueryToolExecutor.UnstoppableTimeoutRace.run(
                timeoutSeconds: 5.0,
                timeoutError: DriverError.queryFailed(message: "timeout", code: nil)
            ) {
                flag.executed = true
                return QueryToolExecutor.ResultBox()
            }
        }
        task.cancel()
        do {
            try await task.value
            Issue.record("Expected cancellation error")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(flag.executed == false)
    }

    @Test func raceHolderCancelledBeforeSetRacePreventsWorkStart() async throws {
        let holder = QueryToolExecutor.RaceHolder()
        holder.cancel() // Cancelled BEFORE setRace

        final class WorkFlag: @unchecked Sendable {
            var executed = false
        }
        let flag = WorkFlag()

        do {
            _ = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<QueryToolExecutor.ResultBox, any Error>) in
                    let race = QueryToolExecutor.UnstoppableTimeoutRace(continuation: continuation)
                    let shouldStart = holder.setRace(race)
                    #expect(shouldStart == false)
                    guard shouldStart else {
                        race.cancel()
                        return
                    }
                    race.start(timeoutSeconds: 5.0, timeoutError: DriverError.queryFailed(message: "timeout", code: nil)) {
                        flag.executed = true
                        return QueryToolExecutor.ResultBox()
                    }
                }
            } onCancel: {
                holder.cancel()
            }
            Issue.record("Expected cancellation error")
        } catch {
            #expect(error is CancellationError)
            #expect(flag.executed == false)
        }
    }

    @Test func timeoutRaceParentCancellationUnblocksImmediatelyEvenWhenWorkIgnoresCancellation() async throws {
        final class HungContinuationHolder: @unchecked Sendable {
            var cont: CheckedContinuation<Void, Never>?
        }
        let holder = HungContinuationHolder()
        defer { holder.cont?.resume() }

        final class WorkStartedSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var isStarted = false
            private var waiter: CheckedContinuation<Void, Never>?

            func signalStarted() {
                lock.lock()
                isStarted = true
                let cont = waiter
                waiter = nil
                lock.unlock()
                cont?.resume()
            }

            func waitUntilStarted() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    if isStarted {
                        lock.unlock()
                        cont.resume()
                    } else {
                        waiter = cont
                        lock.unlock()
                    }
                }
            }
        }
        let signal = WorkStartedSignal()

        let task = Task<Void, any Error> {
            _ = try await QueryToolExecutor.UnstoppableTimeoutRace.run(
                timeoutSeconds: 600,
                timeoutError: DriverError.queryFailed(message: "timeout", code: nil)
            ) {
                signal.signalStarted()
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    holder.cont = continuation
                }
                return QueryToolExecutor.ResultBox()
            }
        }

        await signal.waitUntilStarted()

        task.cancel()

        do {
            try await task.value
            Issue.record("Expected cancellation error")
        } catch {
            // The timeout has an error of its own.
            #expect(error is CancellationError)
        }
    }

    @Test func explainQueryStopsWhenExecutionDeadlineExpires() async throws {
        let session = try await makeSession()
        final class SlowApprovalGate: AIApprovalGate {
            let clock: TestClock
            init(clock: TestClock) { self.clock = clock }
            func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool { true }
            func approve(sql: String, danger: DangerLevel, autoApprovable: Bool, timeoutSeconds: TimeInterval) async -> Bool {
                clock.advance(by: 0.15)
                return true
            }
        }
        let clock = TestClock()
        let router = PlanRouter.unhurried()
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: SlowApprovalGate(clock: clock),
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t"] },
            planRouter: { router },
            executionDeadlineSeconds: 0.08,
            now: { clock.now }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("deadline") == true)
    }

    @Test func explainQueryTimesOutWhenExecutionExceedsRemainingBudget() async throws {
        let session = try await makeSession()
        let router = PlanRouter.unhurried()
        let executor = QueryToolExecutor(
            session: session,
            catalog: SchemaCatalog(session: session),
            gate: ScriptedGate(true),
            onPropose: { _, _ in },
            activeTabStatements: { _ in ["SELECT id FROM t"] },
            planRouter: { router },
            queryTimeoutSeconds: 0
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "explain_query", args: [:]))

        #expect(outcome.status == "error")
        #expect(outcome.resultJSON?.contains("timed out") == true)
    }

    @Test func advertisesAllSqlAndTabTools() async throws {
        let session = try await makeSession()
        let executor = makeExecutor(session: session, gate: ScriptedGate(false))
        let names = executor.toolSpecs.map(\.name)
        for expected in [
            "get_schema", "run_sql", "read_current_tab", "run_tab_statements", "explain_query",
            "create_debug_tab", "open_mermaid_tab",
        ] {
            #expect(names.contains(expected), "advertises \(expected)")
        }
        // run_tab_statements exposes the which enum so the model picks a mode.
        let rts = executor.toolSpecs.first { $0.name == "run_tab_statements" }
        #expect(rts?.parametersJSON.contains("cursor") == true)
    }

    /// Both the SQL and the document tool lists describe `open_mermaid_tab`
    /// and its `diagram` parameter with the gateway's Mermaid rule: the
    /// version the app draws with and the seven diagram types it is told to
    /// use, so a model that reads only the tool list writes diagrams the app
    /// draws.
    @Test func openMermaidTabCarriesTheMermaidGuidance() async throws {
        let session = try await makeSession()
        let sql = makeExecutor(session: session, gate: ScriptedGate(false))
        let document = QueryToolExecutor(gate: ScriptedGate(false), onPropose: { _, _ in })
        let guidance = QueryToolExecutor.mermaidGuidance
        #expect(guidance.contains("Mermaid 11."))
        #expect(guidance.contains("`erDiagram`, `flowchart`, `sequenceDiagram`, `classDiagram`, `stateDiagram-v2`, `gantt`, `pie`."))
        for executor in [sql, document] {
            let spec = try #require(executor.toolSpecs.first { $0.name == "open_mermaid_tab" })
            #expect(spec.description.hasSuffix(guidance))
            let schema = try #require(
                try JSONSerialization.jsonObject(with: Data(spec.parametersJSON.utf8)) as? [String: Any]
            )
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            #expect((properties["diagram"]?["description"] as? String)?.hasSuffix(guidance) == true)
            #expect(schema["required"] as? [String] == ["diagram"])
        }
    }

    /// Reported live: the model had no tool that opened a `.mermaidDiagram`
    /// tab, so it reused `create_debug_tab` for a diagram, landing the raw
    /// Mermaid source in a plain SQL editor tab with no rendering at all.
    @Test func openMermaidTabForwardsDiagramAndTitle() async throws {
        let session = try await makeSession()
        var captured: (diagram: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            openMermaidTab: { diagram, title in captured = (diagram, title) }
        )

        let outcome = await executor.execute(
            AIToolCall(
                id: "c", name: "open_mermaid_tab",
                args: ["diagram": "erDiagram\n  A ||--o{ B : has", "title": "Schema overview"]
            )
        )

        #expect(outcome.status == "ok")
        #expect(captured?.diagram == "erDiagram\n  A ||--o{ B : has")
        #expect(captured?.title == "Schema overview")
    }

    @Test func openMermaidTabOmitsTitleWhenTheModelDoesNotSendOne() async throws {
        let session = try await makeSession()
        var captured: (diagram: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            openMermaidTab: { diagram, title in captured = (diagram, title) }
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "open_mermaid_tab", args: ["diagram": "flowchart TD\n  A --> B"])
        )

        #expect(outcome.status == "ok")
        #expect(captured?.title == nil)
    }

    @Test func openMermaidTabFailsWithoutADiagram() async throws {
        let session = try await makeSession()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            openMermaidTab: { _, _ in Issue.record("must not open a tab without a diagram") }
        )

        let outcome = await executor.execute(AIToolCall(id: "c", name: "open_mermaid_tab", args: [:]))

        #expect(outcome.status == "error")
    }

    @Test func createDebugTabAlwaysCreatesNewTab() async throws {
        let session = try await makeSession()
        var captured: (sql: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            readActiveTab: {
                ActiveTabSnapshot(
                    tabID: "editor:tab-new", tabTitle: "Debug: slow query", text: "SELECT 1",
                    cursorLocation: 0, selectedRange: NSRange(location: 0, length: 0), pane: 1
                )
            },
            createDebugTab: { sql, title in captured = (sql, title) }
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "create_debug_tab", args: ["sql": "SELECT 1", "title": "Debug: slow query"])
        )

        #expect(outcome.status == "ok")
        #expect(captured?.sql == "SELECT 1")
        #expect(captured?.title == "Debug: slow query")
        let obj = decode(outcome)
        #expect(obj["tab_id"] as? String == "editor:tab-new")
        #expect(obj["tab_title"] as? String == "Debug: slow query")
        #expect(obj["pane"] as? Int == 1)
    }

    /// Reported: agent-created tabs were all named "Untitled", so a turn opening
    /// several left them indistinguishable. `title` is required by the backend
    /// schema now, but a model can still omit it — the client must not fall back
    /// to a generic name when the SQL itself says what the query is about.
    @Test func createDebugTabDerivesATitleWhenTheModelOmitsOne() async throws {
        let session = try await makeSession()
        var captured: (sql: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            readActiveTab: { nil },
            createDebugTab: { sql, title in captured = (sql, title) }
        )

        let outcome = await executor.execute(
            AIToolCall(
                id: "c", name: "create_debug_tab",
                args: ["sql": "SELECT relname, n_dead_tup FROM pg_stat_user_tables"]
            )
        )

        #expect(outcome.status == "ok")
        let title = try #require(captured?.title)
        #expect(title != "Untitled")
        #expect(
            title.localizedCaseInsensitiveContains("pg_stat_user_tables"),
            "the query's own subject is a better name than a generic one, got \(title)"
        )
    }

    /// Still reporting Untitled tabs after `create_debug_tab` was fixed, because
    /// `propose_sql` also opens a tab when none is present — and it passed no
    /// title at all, so that path always produced "Untitled".
    ///
    /// It has no `title` argument by design (it writes into whatever tab is
    /// already open, where renaming would be wrong), so the derived name is the
    /// only one available on the create-a-tab path.
    @Test func proposeCarriesADerivedTitleForWhenItHasToOpenATab() async throws {
        let session = try await makeSession()
        var captured: (sql: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { sql, title in captured = (sql, title) },
            readActiveTab: { nil },
            createDebugTab: { _, _ in }
        )

        let outcome = await executor.execute(
            AIToolCall(
                id: "c", name: "propose_sql",
                args: ["sql": "SELECT count(*) FROM pg_stat_user_tables"]
            )
        )

        #expect(outcome.status == "ok")
        let title = try #require(captured?.title)
        #expect(title.localizedCaseInsensitiveContains("pg_stat_user_tables"))
    }

    /// An explicit title always wins — the derivation is a fallback, not an
    /// override.
    @Test func createDebugTabPrefersTheModelsOwnTitle() async throws {
        let session = try await makeSession()
        var captured: (sql: String, title: String?)?
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            readActiveTab: { nil },
            createDebugTab: { sql, title in captured = (sql, title) }
        )

        _ = await executor.execute(
            AIToolCall(
                id: "c", name: "create_debug_tab",
                args: ["sql": "SELECT 1 FROM pg_stat_user_tables", "title": "Dead tuple bloat"]
            )
        )

        #expect(captured?.title == "Dead tuple bloat")
    }

 /// if the created tab's kind isn't covered by
    /// `readActiveTab()` (e.g. Qdrant today), the result still reports
    /// `created: true` — the tab_id/tab_title/pane fields are just omitted
    /// rather than failing the tool call.
    @Test func createDebugTabResultOmitsTabIdentityWhenActiveTabCannotBeRead() async throws {
        let session = try await makeSession()
        let executor = QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: ScriptedGate(false),
            onPropose: { _, _ in },
            createDebugTab: { _, _ in }
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "create_debug_tab", args: ["sql": "SELECT 1"])
        )

        #expect(outcome.status == "ok")
        let obj = decode(outcome)
        #expect(obj["created"] as? Bool == true)
        #expect(obj["tab_id"] == nil)
        #expect(obj["tab_title"] == nil)
    }

 // MARK: - Artifacts

    /// Minimal in-test stand-in for the tab/artifact-linking closures
    /// `WorkspaceViewModel`/`AIPanelController` normally provide in
    /// production — just enough mutable state to prove the executor's
    /// artifact recording end-to-end without pulling in BerryUI.
    @MainActor
    private final class FakeTabHost {
        var tabID: String
        var tabTitle: String
        var text: String
        var artifactID: UUID?
        /// false hides the tab entirely (readActiveTab returns nil) — the
        /// "no open tab" shape run_sql's ad-hoc path handles.
        var hasActiveTab = true
        /// What the model gets instead of `text`.
        var textForModel: String?

        init(tabID: String, tabTitle: String, text: String = "") {
            self.tabID = tabID
            self.tabTitle = tabTitle
            self.text = text
        }

        func snapshot() -> ActiveTabSnapshot? {
            guard hasActiveTab else { return nil }
            return ActiveTabSnapshot(
                tabID: tabID, tabTitle: tabTitle, text: textForModel ?? text,
                cursorLocation: 0, selectedRange: NSRange(location: 0, length: 0)
            )
        }
    }

    private func makeArtifactExecutor(
        session: Session, gate: ScriptedGate, store: BerryStore, profileID: UUID, host: FakeTabHost,
        statements: [String] = [], withoutValues: @escaping (String) -> String? = { _ in nil }
    ) -> QueryToolExecutor {
        QueryToolExecutor(
            session: session, catalog: SchemaCatalog(session: session), gate: gate,
            onPropose: { text, _ in host.text = text },
            readActiveTab: { host.snapshot() },
            activeTabStatements: { _ in statements },
            createDebugTab: { sql, title in
                host.text = sql
                if let title { host.tabTitle = title }
            },
            store: store, profileID: profileID,
            resolveArtifactID: { tabID in tabID == host.tabID ? host.artifactID : nil },
            linkArtifact: { tabID, artifactID in if tabID == host.tabID { host.artifactID = artifactID } },
            withoutValues: withoutValues,
            readOnlyRoute: sqliteReadOnlyRoute()
        )
    }

    @Test func createDebugTabRecordsANewArtifactVersionAndLinksTheTab() async throws {
        let session = try await makeSession()
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "create_debug_tab", args: ["sql": "SELECT 1", "title": "Slow query"])
        )

        let obj = decode(outcome)
        let artifactIDString = try #require(obj["artifact_id"] as? String)
        #expect(obj["artifact_version"] as? Int == 1)
        let artifactID = try #require(UUID(uuidString: artifactIDString))
        let artifact = try #require(try store.artifact(id: artifactID))
        #expect(artifact.kind == .editorTab)
        #expect(artifact.title == "Slow query")
        #expect(host.artifactID == artifactID) // linked back to the tab
        let version = try #require(try store.latestArtifactVersion(artifactID: artifactID))
        #expect(version.payload == "SELECT 1")
    }

    /// The model can get less than the tab has. The user opens the version.
    @Test(arguments: ["create_debug_tab", "propose_sql"])
    func anArtifactKeepsWhatWasWrittenNotWhatTheModelReads(tool: String) async throws {
        let store = try BerryStore(path: ":memory:"), host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "One")
        host.textForModel = "SELECT 'VALUE_1'"
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(false), store: store, profileID: UUID(), host: host
        )
        _ = await executor.execute(AIToolCall(id: "c", name: tool, args: ["sql": "SELECT 1"]))
        let artifactID = try #require(host.artifactID)
        #expect(try store.artifactVersions(artifactID: artifactID).map(\.payload) == ["SELECT 1"])
    }

    /// The tab gets the statement as it is, the version has the mask.
    @Test(arguments: ["create_debug_tab", "propose_sql", "run_sql"], [true, false])
    func aVersionKeepsNoPassword(tool: String, hasTab: Bool) async throws {
        let store = try BerryStore(path: ":memory:"), profileID = UUID()
        let host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "One")
        host.hasActiveTab = hasTab
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(true), store: store, profileID: profileID, host: host
        )
        let sql = "SELECT 'host=db password=hunter2' AS a"
        let outcome = await executor.execute(AIToolCall(id: "c", name: tool, args: ["sql": sql]))
        #expect(outcome.status == "ok")
        #expect(tool == "run_sql" || host.text == sql)
        let payloads = try store.artifacts(profileID: profileID).flatMap { try store.artifactVersions(artifactID: $0.id) }.map(\.payload)
        let kept = ["SELECT 'host=db password=\(SQLSecretRedactor.mask)' AS a"]
        #expect(payloads == (hasTab || tool == "run_sql" ? kept : []))
    }

    /// The statements are those the user typed, so the model gets them as it
    /// gets the text of the tab.
    @Test func aRunOfATabRepeatsNoPassword() async throws {
        let store = try BerryStore(path: ":memory:"), host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "One")
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(true), store: store, profileID: UUID(), host: host,
            statements: ["SELECT 1 AS a", "ALTER ROLE a PASSWORD 'hunter2'"]
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))
        let shown = ["SELECT 1 AS a", "ALTER ROLE a PASSWORD '\(SQLSecretRedactor.mask)'"]
        let answered = decode(outcome)["statements"] as? [[String: Any]] ?? []
        #expect(answered.map { $0["sql"] as? String } == shown)
        #expect(answered.last?["error"] != nil)
        #expect(outcome.resultJSON?.contains("hunter2") == false)
        let artifactID = try #require(host.artifactID)
        let version = try #require(try store.latestArtifactVersion(artifactID: artifactID))
        #expect(version.payload == shown.joined(separator: ";\n"))
        #expect(version.resultSnapshotJSON?.contains("hunter2") == false)
    }

    @Test func aStatementAfterAPasswordIsKeptAsItIs() async throws {
        let store = try BerryStore(path: ":memory:"), host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "One")
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(true), store: store, profileID: UUID(), host: host,
            statements: ["CREATE USER a IDENTIFIED BY 'hunter2'", "SELECT count(*) AS 'total' FROM t"]
        )
        _ = await executor.execute(AIToolCall(id: "c", name: "run_tab_statements", args: ["which": "all"]))
        let artifactID = try #require(host.artifactID)
        let version = try #require(try store.latestArtifactVersion(artifactID: artifactID))
        #expect(version.payload == "CREATE USER a IDENTIFIED BY '\(SQLSecretRedactor.mask)';\nSELECT count(*) AS 'total' FROM t")
    }

    /// SQLite names an expression by its text. The value itself is data.
    @Test func aColumnNamedByItsExpressionShowsNoPassword() async throws {
        let store = try BerryStore(path: ":memory:"), host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "One")
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(true), store: store, profileID: UUID(), host: host
        )
        let sql = "SELECT 'host=db password=hunter2', id FROM t"
        let outcome = decode(await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": sql])))
        #expect(outcome["columns"] as? [String] == ["'host=db password=\(SQLSecretRedactor.mask)'", "id"])
        let artifactID = try #require(host.artifactID)
        let stored = try #require(try store.latestArtifactVersion(artifactID: artifactID)?.resultSnapshotJSON)
        #expect(stored.contains("'host=db password=\(SQLSecretRedactor.mask)'"))
        #expect(!stored.contains("password=hunter2'"))
    }

    /// A version can be older than the masking.
    @Test(arguments: ["get_artifact", "read_artifact_chunk"])
    func aSavedVersionIsReadWithoutItsPasswords(tool: String) async throws {
        let store = try BerryStore(path: ":memory:"), artifact = Artifact(profileID: UUID(), kind: .editorTab, title: "Roles")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "ALTER ROLE a PASSWORD 'hunter2'",
            resultSnapshotJSON: #"{"statements":[{"sql":"ALTER ROLE a PASSWORD 'hunter2'","error":"syntax error at or near 'hunter2'"},"#
                + #"{"sql":"SELECT 'password=hunter2'","columns":["'password=hunter2'"]}]}"#
        )
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(false), store: store, profileID: artifact.profileID,
            host: FakeTabHost(tabID: "editor:unused", tabTitle: "One")
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: tool, args: ["artifact_id": artifact.id.uuidString, "chunk_index": "0"]))
        #expect(outcome.status == "ok")
        let json = try #require(outcome.resultJSON)
        #expect(!json.contains("hunter2"))
        #expect(json.contains("ALTER ROLE a PASSWORD '\(SQLSecretRedactor.mask)'") && json.contains("syntax error at or near '\(SQLSecretRedactor.mask)'"))
    }

    /// The title is kept back from the model alone: the user finds the
    /// artifact by it.
    @Test func anArtifactKeepsTheTitleThatTheModelDoesNotGet() async throws {
        let store = try BerryStore(path: ":memory:"), host = FakeTabHost(tabID: "editor:tab-1", tabTitle: "Orders of zqann")
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(false), store: store, profileID: UUID(), host: host, withoutValues: { _ in "" }
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: "propose_sql", args: ["sql": "SELECT 1"]))
        #expect(decode(outcome)["tab_title"] as? String == "(kept back)")
        let artifactID = try #require(host.artifactID)
        #expect(try store.artifact(id: artifactID)?.title == "Orders of zqann")
    }

    @Test func runningSQLOnALinkedTabAppendsAVersionInsteadOfANewArtifact() async throws {
        let session = try await makeSession()
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let host = FakeTabHost(tabID: "editor:tab-2", tabTitle: "Untitled", text: "SELECT * FROM t")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let first = decode(await executor.execute(
            AIToolCall(id: "c1", name: "run_sql", args: ["sql": "SELECT * FROM t"])
        ))
        let second = decode(await executor.execute(
            AIToolCall(id: "c2", name: "run_sql", args: ["sql": "SELECT * FROM t WHERE id = 1"])
        ))

        let artifactIDString = try #require(first["artifact_id"] as? String)
        #expect(second["artifact_id"] as? String == artifactIDString)
        #expect(first["artifact_version"] as? Int == 1)
        #expect(second["artifact_version"] as? Int == 2)
        let artifactID = try #require(UUID(uuidString: artifactIDString))
        #expect(try store.artifactVersions(artifactID: artifactID).count == 2)
    }

    /// A restored tab can still be linked to an artifact a newer build wrote.
    /// The run goes ahead, and that artifact gets no version from this build.
    @Test func runningSQLOnATabLinkedToAnUnknownKindLeavesTheArtifactAlone() async throws {
        let session = try await makeSession()
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .unknown("notebook"), title: "Newer")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(artifactID: artifact.id, payload: "{}")
        let host = FakeTabHost(tabID: "editor:tab-3", tabTitle: "Newer", text: "SELECT 1")
        host.artifactID = artifact.id
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = decode(await executor.execute(
            AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT 1 AS one"])
        ))

        #expect(outcome["columns"] as? [String] == ["one"])
        #expect(outcome["artifact_id"] == nil)
        #expect(try store.artifactVersions(artifactID: artifact.id).map(\.payload) == ["{}"])
        #expect(host.artifactID == artifact.id)
    }

    @Test func runSQLWithNoActiveTabGroupsRepeatedAdHocRunsIntoOneArtifact() async throws {
        let session = try await makeSession()
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        host.hasActiveTab = false
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let first = decode(await executor.execute(
            AIToolCall(id: "c1", name: "run_sql", args: ["sql": "SELECT 1"])
        ))
        let second = decode(await executor.execute(
            AIToolCall(id: "c2", name: "run_sql", args: ["sql": "SELECT 2"])
        ))

        let artifactIDString = try #require(first["artifact_id"] as? String)
        #expect(second["artifact_id"] as? String == artifactIDString)
        #expect(first["artifact_version"] as? Int == 1)
        #expect(second["artifact_version"] as? Int == 2)
    }

    @Test func getArtifactReturnsMetadataAndLatestVersionByDefault() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Top customers")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 1",
            resultSnapshotJSON: #"{"columns":["x"],"rows":[["1"]]}"#
        )
        try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 2")
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_artifact", args: ["artifact_id": artifact.id.uuidString])
        )

        let obj = decode(outcome)
        #expect(obj["title"] as? String == "Top customers")
        #expect(obj["kind"] as? String == "editorTab")
        #expect(obj["version_number"] as? Int == 2)
        #expect(obj["payload"] as? String == "SELECT 2")
    }

    @Test func getArtifactWithVersionNumberReturnsThatSpecificVersion() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Top customers")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 1")
        try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 2")
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "get_artifact",
            args: ["artifact_id": artifact.id.uuidString, "version_number": "1"]
        ))

        let obj = decode(outcome)
        #expect(obj["version_number"] as? Int == 1)
        #expect(obj["payload"] as? String == "SELECT 1")
    }

    /// Where the model gets a tab without its values, a version of it has none
    /// either, nor does the result, which repeats the statements.
    @Test(arguments: ["get_artifact", "get_artifact_overview", "read_artifact_chunk"])
    func aSavedVersionIsReadWithoutItsValues(tool: String) async throws {
        let store = try BerryStore(path: ":memory:"), artifact = Artifact(profileID: UUID(), kind: .editorTab, title: "Orders of zqann")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 'zqann'", resultSnapshotJSON: #"{"statements":[{"sql":"SELECT 'zqann'"}]}"#
        )
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(false), store: store, profileID: artifact.profileID,
            host: FakeTabHost(tabID: "editor:unused", tabTitle: "One"), withoutValues: { $0.replacingOccurrences(of: "zqann", with: "VALUE_1") }
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: tool, args: ["artifact_id": artifact.id.uuidString, "chunk_index": "0"]))
        #expect(!"\(outcome)".contains("zqann"))
        #expect(tool != "get_artifact" || decode(outcome)["payload"] as? String == "SELECT 'VALUE_1'")
    }

    /// One store holds the saved queries of every connection. A conversation
    /// reads those of its own, and an ID of another is answered as one that
    /// does not exist.
    @Test(arguments: ["get_artifact", "get_artifact_overview", "read_artifact_chunk"])
    func anArtifactIsReadByItsOwnConnectionOnly(tool: String) async throws {
        let store = try BerryStore(path: ":memory:")
        let own = Artifact(profileID: UUID(), kind: .editorTab, title: "Own")
        let other = Artifact(profileID: UUID(), kind: .editorTab, title: "Other")
        for artifact in [own, other] {
            try store.saveArtifact(artifact)
            try store.appendArtifactVersion(
                artifactID: artifact.id, payload: "SELECT 1", resultSnapshotJSON: #"{"columns":["x"],"rows":[["1"]]}"#
            )
        }
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(false), store: store, profileID: own.profileID,
            host: FakeTabHost(tabID: "editor:unused", tabTitle: "One")
        )
        func answer(_ id: UUID) async -> String {
            let args = ["artifact_id": id.uuidString, "chunk_index": "0"]
            let outcome = await executor.execute(AIToolCall(id: "c", name: tool, args: args))
            return "\(outcome)".replacingOccurrences(of: id.uuidString, with: "ID")
        }
        let unknown = await answer(UUID())
        #expect(unknown.contains("found for id ID"))
        #expect(await answer(other.id) == unknown)
        #expect(await answer(own.id) != unknown)
    }

    /// A run in a tab linked to an artifact of another connection starts one
    /// of its own.
    @Test func aRunAddsNoVersionToAnotherConnectionsArtifact() async throws {
        let store = try BerryStore(path: ":memory:"), profileID = UUID()
        let other = Artifact(profileID: UUID(), kind: .editorTab, title: "Other")
        try store.saveArtifact(other)
        let host = FakeTabHost(tabID: "editor:linked", tabTitle: "One")
        host.artifactID = other.id
        let executor = makeArtifactExecutor(
            session: try await makeSession(), gate: ScriptedGate(true), store: store, profileID: profileID, host: host
        )
        let outcome = await executor.execute(AIToolCall(id: "c", name: "run_sql", args: ["sql": "SELECT 1"]))
        #expect(try store.artifactVersions(artifactID: other.id).isEmpty)
        #expect(try store.artifacts(profileID: profileID).map(\.id.uuidString) == [decode(outcome)["artifact_id"] as? String])
    }

    @Test func getArtifactOverviewReportsSingleChunkForAFlatResult() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Top customers")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 1",
            resultSnapshotJSON: #"{"columns":["x"],"rows":[["1"]]}"#
        )
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_artifact_overview", args: ["artifact_id": artifact.id.uuidString])
        )

        let obj = decode(outcome)
        #expect(obj["title"] as? String == "Top customers")
        #expect(obj["version_number"] as? Int == 1)
        #expect(obj["chunk_count"] as? Int == 1)
        #expect(obj["payload_length"] as? Int == "SELECT 1".count)
        #expect(obj["payload"] == nil) // overview never includes full content
    }

    @Test func getArtifactOverviewReportsOneChunkPerStatementForATabRun() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Migration script")
        try store.saveArtifact(artifact)
        let statements = #"{"statements":[{"sql":"SELECT 1"},{"sql":"SELECT 2"},{"sql":"SELECT 3"}]}"#
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 1\nSELECT 2\nSELECT 3", resultSnapshotJSON: statements
        )
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(
            AIToolCall(id: "c", name: "get_artifact_overview", args: ["artifact_id": artifact.id.uuidString])
        )

        #expect(decode(outcome)["chunk_count"] as? Int == 3)
    }

    @Test func readArtifactChunkReturnsEachStatementInOrder() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Migration script")
        try store.saveArtifact(artifact)
        let statements = #"{"statements":[{"sql":"SELECT 1"},{"sql":"SELECT 2"}]}"#
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 1\nSELECT 2", resultSnapshotJSON: statements
        )
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let first = decode(await executor.execute(AIToolCall(
            id: "c1", name: "read_artifact_chunk",
            args: ["artifact_id": artifact.id.uuidString, "chunk_index": "0"]
        )))
        let second = decode(await executor.execute(AIToolCall(
            id: "c2", name: "read_artifact_chunk",
            args: ["artifact_id": artifact.id.uuidString, "chunk_index": "1"]
        )))

        #expect(first["chunk_index"] as? Int == 0)
        #expect(first["total_chunks"] as? Int == 2)
        #expect((first["chunk"] as? [String: Any])?["sql"] as? String == "SELECT 1")
        #expect(second["chunk_index"] as? Int == 1)
        #expect((second["chunk"] as? [String: Any])?["sql"] as? String == "SELECT 2")
    }

    @Test func readArtifactChunkOutOfRangeFails() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Top customers")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(
            artifactID: artifact.id, payload: "SELECT 1",
            resultSnapshotJSON: #"{"columns":["x"],"rows":[["1"]]}"#
        )
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "read_artifact_chunk",
            args: ["artifact_id": artifact.id.uuidString, "chunk_index": "5"]
        ))

        #expect(outcome.status == "error")
    }

    @Test func readArtifactChunkFailsWhenVersionHasNoResult() async throws {
        let store = try BerryStore(path: ":memory:")
        let profileID = UUID()
        let artifact = Artifact(profileID: profileID, kind: .editorTab, title: "Draft")
        try store.saveArtifact(artifact)
        try store.appendArtifactVersion(artifactID: artifact.id, payload: "SELECT 1", resultSnapshotJSON: nil)
        let session = try await makeSession()
        let host = FakeTabHost(tabID: "editor:unused", tabTitle: "Untitled")
        let executor = makeArtifactExecutor(
            session: session, gate: ScriptedGate(false), store: store, profileID: profileID, host: host
        )

        let outcome = await executor.execute(AIToolCall(
            id: "c", name: "read_artifact_chunk",
            args: ["artifact_id": artifact.id.uuidString, "chunk_index": "0"]
        ))

        #expect(outcome.status == "error")
    }
}
