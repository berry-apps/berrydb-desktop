import AppKit
import BerryAI
import BerryCredentials
import BerryDataSourceKit
import BerryDriverElasticsearch
import BerryDriverKit
import BerryDriverMongo
import BerryDriverQdrant
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

private extension AIPanelController {
    /// As after a click with nothing to wait for.
    func ask(_ kind: ErrorQuestion.Kind, about query: FailedQuery, question: ErrorQuestion, includingValues: Bool) async {
        guard let place = destination() else { return }
        await ask(kind, about: query, question: question, includingValues: includingValues, to: place)
    }
}

/// Explain Error and Suggest a Fix, from the failed statement to the text the
/// assistant receives and back into the editor. The assistant is a server on
/// this Mac.
@MainActor
@Suite("Help with a failed statement", .serialized, .timeLimit(.minutes(5)))
struct ErrorHelpTests {
    private static let insert = "INSERT INTO users (email, age) VALUES ('ann@example.com', 41)"
    private static let duplicate: DriverError = {
        var fields = ServerErrorFields()
        fields.code = "23505"
        fields.detail = "Key (email)=(bob@example.com) already exists."
        fields.constraint = "users_email_key"
        return .queryFailed(message: "duplicate key value violates unique constraint \"users_email_key\"", code: nil, fields: fields)
    }()

    private struct NoCollections: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    private actor FailingStore: DataSourceConnection {
        nonisolated let id = UUID()
        nonisolated let error: DataSourceError
        init(_ error: DataSourceError) { self.error = error }
        func listCollections() async throws -> [CollectionRef] { [] }
        func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
        nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
            AsyncThrowingStream { $0.finish(throwing: error) }
        }
        func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { throw error }
        nonisolated func cancelCurrentQuery() {}
        nonisolated var introspector: any DataSourceIntrospector { NoCollections() }
        func ping() async -> Bool { true }
        func close() async {}
    }

    private struct Assistant {
        let server: LoopbackAIServer
        let controller: AIPanelController
        let workspace: WorkspaceViewModel
        let store: BerryStore

        @MainActor
        init(answer: String?, consent: Bool = true, store path: String = ":memory:") async throws {
            server = try await LoopbackAIServer.start(answer: answer)
            store = try BerryStore(path: path)
            controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
                backendURL: server.baseURL, store: store
            )
            controller.useOfflineAccount()
            controller.licenseStatus = { .trial(daysLeft: 5) }
            controller.prefersOnDeviceModel = { false }
            controller.turnBooked = {}
            controller.bind(session: ErrorHelpTests.session(), catalog: nil, objects: [], profileID: nil)
            if consent { controller.giveConsentAndEnable() }
            workspace = try WorkspaceViewModel(storePath: NSTemporaryDirectory() + "berry-error-help-\(UUID().uuidString).sqlite")
            workspace.assistant = controller
            controller.useFix = { [weak workspace] in workspace?.use($0) }
        }

        /// The texts the server received.
        var texts: [String] {
            server.bodies.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }.compactMap { $0["text"] as? String }
        }
    }

    private static func session(failing error: DriverError = duplicate) -> Session {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("INSERT", with: error), .fails("SELCT", with: error)])
        return Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: SQLiteDialect(),
            driverDisplayName: "PostgreSQL", tunnel: nil, recordHistory: false
        )
    }

    private static func store(_ kind: DataSourceKind, _ name: String, _ error: DataSourceError) -> DataSourceSession {
        DataSourceSession(
            profileID: nil, isProduction: false, connection: FailingStore(error), kind: kind,
            capabilities: DataSourceCapabilities(write: true), driverDisplayName: name, displayName: "test"
        )
    }

    private struct Approve: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<6_000 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(condition())
    }

    private func failed(_ text: String, on session: Session = session(), objects: [SchemaObject] = [SchemaObject(kind: .table, name: "users")]) async throws -> (EditorDocument, FailedQuery) {
        let document = EditorDocument(title: "One", text: text)
        document.run(.all, on: session, presenter: Approve())
        try await wait { !document.isRunning }
        return (document, try #require(document.failedQuery(on: session, objects: objects, catalog: nil)))
    }

    // MARK: What is sent

    @Test(arguments: ErrorQuestion.Kind.allCases)
    func theAddressOfAConstraintErrorIsNotSent(kind: ErrorQuestion.Kind) async throws {
        let assistant = try await Assistant(answer: "It is there already.")
        defer { assistant.server.stop() }
        let (_, query) = try await failed("SELECT 1;\n" + Self.insert)
        let question = await query.question(), preview = try #require(await question.content(kind)?.text)
        #expect(assistant.server.bodies.isEmpty)

        await assistant.controller.ask(kind, about: query, question: question, includingValues: false)

        #expect(assistant.texts == [preview])
        #expect(!preview.contains("example.com") && !preview.contains("41"))
        #expect(preview.contains("INSERT INTO users (NAME_1, age) VALUES ('VALUE_1', VALUE_2)"))
        #expect(preview.contains("Detail: Key (NAME_1)=(NAME_3) already exists."))
        #expect(preview.contains("Code: 23505") && preview.contains("Engine: PostgreSQL"))
        let body = try #require(assistant.server.bodies.first.map { String(decoding: $0, as: UTF8.self) })
        #expect(!body.contains("example.com") && !body.contains("run_sql"))
    }

    @Test func theValuesGoAlongForOneQuestionOnly() async throws {
        let assistant = try await Assistant(answer: "It is there already.")
        defer { assistant.server.stop() }
        let (_, query) = try await failed(Self.insert)
        let question = await query.question()
        await assistant.controller.ask(.explain, about: query, question: question, includingValues: true)
        #expect(assistant.texts == [await question.content(.explain, includingValues: true)?.text])
        #expect(assistant.texts[0].contains("ann@example.com") && assistant.texts[0].contains("bob@example.com"))

        assistant.controller.draft = "And now?"
        await assistant.controller.send(try #require(assistant.controller.prepareSend()))
        #expect(assistant.server.bodies.count == 2)
        #expect(!String(decoding: assistant.server.bodies[1], as: UTF8.self).contains("example.com"))
        #expect(assistant.controller.transcript[0].text.hasSuffix(ErrorQuestion.valuesNote))
    }

    /// Nothing tells which part of such a statement is the secret one, or
    /// that the server's message does not repeat it.
    @Test(arguments: [
        ("CREATE USER ann IDENTIFIED BY 'hunter2'", ValueMask.Language.sql(.mysql), "near ''hunter2'' at line 1"),
        ("CREATE ROLE ann WITH hunter2", .sql(.postgres), "syntax error"),
        ("ATTACH DATABASE \"a.db\" AS a KEY hunter2", .sql(.sqlite), "near \"hunter2\": syntax error"),
        ("UPDATE users SET name = 'hunter2' WHERE id = 5", .sql(.postgres), "password of \"hunter2\" is too short"),
        ("db.changeUserPassword(\"ann\", \"hunter2\")", .script, "no user hunter2"),
        ("{\"index\": \"users\", \"query\": {\"term\": {\"password\": \"$hunter2\"}}}", .script, "[term] hunter2"),
        ("db.users.insertOne({ user: \"ann\", pwd: hunter2 })", .script, "hunter2"),
    ] as [(String, ValueMask.Language, String)])
    func nothingAboutAnAccountIsSent(statement: String, language: ValueMask.Language, message: String) async throws {
        let failure = QueryFailure(message: message)
        #expect(await ErrorQuestion.isAboutSecrets(statement, failure))
        let question = ErrorQuestion(statement: statement, language: language, engine: "", failure: failure)
        let query = FailedQuery(
            id: 1, tab: EditorDocument(title: "One"), statement: statement, language: language, engine: "", failure: failure,
            names: { ([], []) }
        )
        let assistant = try await Assistant(answer: "No.")
        defer { assistant.server.stop() }
        for kind in ErrorQuestion.Kind.allCases {
            for includingValues in [false, true] {
                #expect(await question.content(kind, includingValues: includingValues) == nil)
                await assistant.controller.ask(kind, about: query, question: question, includingValues: includingValues)
            }
        }
        #expect(assistant.server.bodies.isEmpty && assistant.controller.transcript.isEmpty)
    }

    /// The server speaks of the name of a table there.
    @Test func onlyTheCodesOfATextThatCannotBeReadAreSent() async throws {
        var fields = ServerErrorFields()
        (fields.sqlState, fields.table, fields.hint) = ("42601", "brien", "Close Brien")
        let failure = QueryFailure(DriverError.queryFailed(message: "unterminated quoted string at or near \"Brien\"", code: 7, fields: fields))
        let question = ErrorQuestion(
            statement: "INSERT INTO people (name) VALUES ('O'Brien')", language: .sql(.postgres), engine: "PostgreSQL", failure: failure
        )
        for kind in ErrorQuestion.Kind.allCases {
            let content = try #require(await question.content(kind))
            #expect(!content.text.lowercased().contains("brien") && !content.text.contains("people") && !content.text.contains("unterminated"))
            #expect(content.text.contains("SQLSTATE: 42601") && content.text.contains("where the quotes and comments in the statement end"))
            #expect(content.correction(in: "```\nSELECT 1\n```") == nil)
        }
    }

    /// The service tells the model of tools that a question that stands alone
    /// does not have.
    @Test(arguments: ErrorQuestion.Kind.allCases)
    func theQuestionSaysThatThereAreNoTools(kind: ErrorQuestion.Kind) async throws {
        let question = ErrorQuestion(statement: "SELCT", language: .sql(.postgres), engine: "", failure: QueryFailure(message: "syntax error"))
        let text = try #require(await question.content(kind)?.text)
        #expect(text.contains("No tools are available for this question") && text.contains("do not ask back"))
        #expect(text.contains("the full corrected statement in the answer itself, in exactly one code block") == (kind == .fix))
    }

    /// The same for each kind of database: what is sent, the title, what is
    /// stored and the log have nothing of a value, wherever it stands.
    /// `ValueMaskTests` tries all places; these go all the way.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite, nil])
    func aValueStaysOnThisMacWhereverItStands(driver: DriverID?) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-error-help-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let assistant = try await Assistant(answer: "```\nSELECT 'VALUE_1'\n```", store: folder.appendingPathComponent("store.sqlite").path)
        defer { assistant.server.stop() }
        DiagnosticLog.default.flush()
        let logged = (try? Data(contentsOf: DiagnosticLog.default.fileURL))?.count ?? 0

        let statements = driver == nil ? [
            "db.people.find({ name: ?, age: 5 })", "db.people.fnd({ ?: 5 }", "{ \"index\": \"people\", \"query\": { \"match\": { \"name\": ? } } }",
        ] : [
            "? SELECT name FROM people", "INSERT INTO people (?, 5)", "INSERT INTO people VALEUS (?)", "SELCT name, ? FORM usres WEHRE nmae ?",
        ]
        let values = ["'Zqann'", "\"Zqann Zqlee\"", "Zqann", "'O'Zqann'", "zqann@zqlee.com", "-- Zqann\rZqlee\n", "/* Zqann */ 918273"]
        let tab = EditorDocument(title: "One"), kinds = ErrorQuestion.Kind.allCases
        var asked = 0
        for statement in statements {
            for value in values {
                let text = statement.replacingOccurrences(of: "?", with: value)
                let failure = QueryFailure(message: "syntax error at or near \"\(value)\": Key (name)=(\(value)) \(text)")
                let query = FailedQuery(
                    id: asked, tab: tab, statement: text, language: driver.map { .sql($0) } ?? .script, engine: "", failure: failure,
                    names: { (["people", "users"], ["name", "age"]) }
                )
                assistant.controller.aiSession?.startNewThread()
                await assistant.controller.ask(kinds[asked % 2], about: query, question: await query.question(), includingValues: false)
                asked += 1
            }
        }

        #expect(assistant.server.bodies.count == asked)
        // Most of them can be read, so this is no test of a refusal.
        let whole = assistant.texts.count { $0.contains("Statement:") }
        #expect(whole * 2 > asked)
        let titles = await assistant.controller.aiSession?.availableThreads().map(\.title) ?? []
        #expect(!titles.isEmpty)
        DiagnosticLog.default.flush()
        let stored = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).map { try Data(contentsOf: $0) }
        #expect(stored.contains { $0.range(of: Data("A statement failed.".utf8)) != nil })
        var places = assistant.server.bodies + stored + [Data(titles.joined(separator: "\n").utf8)]
        places.append(Data((try? Data(contentsOf: DiagnosticLog.default.fileURL))?.dropFirst(logged) ?? Data()))
        for place in places {
            let text = String(decoding: place, as: UTF8.self).lowercased()
            #expect(!["zqann", "zqlee", "918273"].contains(where: text.contains))
        }
    }

    /// The next message has the tools again, and with them the text of the tab.
    @Test func theToolsGetNoMoreOfTheTabThanTheQuestionHad() async throws {
        let assistant = try await Assistant(answer: "Why not.")
        defer { assistant.server.stop() }
        let controller = assistant.controller, workspace = assistant.workspace
        workspace.newEditorTab(text: Self.insert, title: "Mail of lee@example.com")
        controller.readActiveTab = { workspace.activeTabSnapshot() }
        controller.readTab = { workspace.read($0, $1) }
        controller.readOpenTabs = { workspace.openTabsSnapshot() }
        controller.activeTabStatements = { try workspace.activeEditorStatements(for: $0) }
        let artifact = Artifact(profileID: UUID(), kind: .editorTab, title: "Mail of lee@example.com")
        try assistant.store.saveArtifact(artifact)
        try assistant.store.appendArtifactVersion(artifactID: artifact.id, payload: Self.insert)
        // An artifact is read in a conversation of its connection.
        defer { UserDefaults.standard.removeObject(forKey: AIPanelController.consentVersionKey(artifact.profileID)) }
        controller.bind(session: Self.session(), catalog: nil, objects: [], profileID: artifact.profileID)
        controller.giveConsentAndEnable()
        func tool(_ name: String) async throws -> String {
            let executor = try #require(controller.executor)
            return "\(await executor.execute(AIToolCall(id: "1", name: name, args: ["artifact_id": artifact.id.uuidString])))"
        }
        let readers = ["read_current_tab", "get_open_tabs", "get_artifact"]
        for name in readers { #expect(try await tool(name).contains("ann@example.com")) }

        let (_, query) = try await failed(Self.insert)
        await controller.ask(.explain, about: query, question: await query.question(), includingValues: true)
        for name in readers {
            let text = try await tool(name)
            #expect(!text.contains("example.com"), "\(text)")
            // The workspace has no server here, so for its tabs `age`, the
            // name of a function of PostgreSQL, is a word like any other.
            #expect(text.contains("INSERT INTO users (NAME_1, "), "\(text)")
        }
        #expect(try await !tool("run_tab_statements").contains("example.com"))
        for text in ["SELECT 'O'Zqann'", "CREATE USER zqann", String(repeating: "SELECT 'zqann' ", count: 3_000)] {
            (workspace.activeTab?.failedQueryTab as? EditorDocument)?.text = text
            #expect(try await !tool("read_current_tab").lowercased().contains("zqann"))
        }

        controller.aiSession?.startNewThread()
        #expect(try await tool("read_current_tab").contains("zqann"))
    }

    /// The statements of the history and the titles of tabs come from tools of
    /// their own. The panel has to tell each that values were left out.
    @Test func theToolsBesideTheTabGiveNoValueAfterAQuestion() async throws {
        let assistant = try await Assistant(answer: "Why not.")
        defer { assistant.server.stop() }
        let controller = assistant.controller, workspace = assistant.workspace, profileID = UUID()
        defer { UserDefaults.standard.removeObject(forKey: AIPanelController.consentVersionKey(profileID)) }
        let sql = "SELECT * FROM users WHERE email = 'ann@example.com'"
        let entry = QueryHistoryEntry(profileID: profileID, sql: sql, startedAt: Date(), durationMS: 9, status: "success")
        let misspelt = QueryHistoryEntry(
            profileID: profileID, sql: "SELECT usres FROM users", startedAt: Date(), durationMS: 1, status: "success"
        )
        let table = GraphID.node(.table, database: nil, name: "users")
        var graph = SchemaGraph()
        graph.addNode(GraphNode(id: table, kind: .table, name: "users"))
        let report = ImpactSimulator.simulate(changing: table, in: graph, workload: [sql, misspelt.sql])
        workspace.newEditorTab(text: "SELECT 1", title: "Mail of ann@example.com")
        controller.slowestQueries = { _ in [entry, misspelt] }
        controller.simulateImpact = { _ in report }
        controller.uiGraphSnapshot = { workspace.uiGraphSnapshot() }
        // Only a saved connection has the tools of the schema graph.
        let reader = GraphReader(store: assistant.store)
        controller.makeGraphExecutor = { GraphToolExecutor(reader: reader, profileID: $0) }
        controller.bind(session: Self.session(), catalog: nil, objects: [], profileID: profileID)
        controller.giveConsentAndEnable()
        func tool(_ name: String) async throws -> String {
            let router = try #require(controller.toolRouter)
            let outcome = await router.execute(AIToolCall(id: "1", name: name, args: ["table": "users"]), lease: .alwaysValid())
            return try #require(outcome.resultJSON)
        }
        let readers = [("get_slow_queries", "'VALUE_1'"), ("simulate_impact", "'VALUE_1'"), ("get_ui_state", "(kept back)")]
        for (name, _) in readers {
            let text = try await tool(name)
            #expect(text.contains("ann@example.com"), "\(name): \(text)")
        }

        let (_, query) = try await failed(Self.insert)
        await controller.ask(.explain, about: query, question: await query.question(), includingValues: true)
        for (name, word) in readers {
            let text = try await tool(name)
            #expect(!text.contains("example.com") && text.contains(word), "\(name): \(text)")
            #expect(!text.contains("usres") && !text.contains("resembles"), "\(name): \(text)")
        }
    }

    /// The next message is one with tools again. What they write would take the
    /// place of the values and comments of the user.
    @Test func noToolWritesWhatWasLeftOut() async throws {
        let assistant = try await Assistant(answer: "Why not.")
        defer { assistant.server.stop() }
        let controller = assistant.controller, workspace = assistant.workspace, mine = "-- mine\n" + Self.insert
        workspace.newEditorTab(text: mine)
        let document = try #require(workspace.activeTab?.failedQueryTab as? EditorDocument)
        controller.readActiveTab = { workspace.activeTabSnapshot() }
        controller.onPropose = { sql, _ in document.text = sql }
        controller.createDebugTab = { sql, title in workspace.newEditorTab(text: sql, title: title) }
        controller.openMermaidTab = { text, _ in workspace.newEditorTab(text: text) }
        let (_, query) = try await failed(Self.insert)
        await controller.ask(.explain, about: query, question: await query.question(), includingValues: false)
        func call(_ name: String, _ args: [String: String]) async throws -> ToolOutcome {
            let router = try #require(controller.toolRouter)
            return await router.execute(AIToolCall(id: "1", name: name, args: args), lease: .alwaysValid())
        }

        let masked = "INSERT INTO users (NAME_1, age) VALUES ('VALUE_1', VALUE_2)"
        for (name, args) in [
            ("propose_sql", ["sql": masked]), ("propose_query", ["query": masked]), ("create_debug_tab", ["sql": masked, "title": "a"]),
            ("create_debug_tab", ["sql": "SELECT 1", "title": "NAME_1"]), ("run_sql", ["sql": "SELECT 'VALUE_1'"]),
            ("open_mermaid_tab", ["diagram": "flowchart\nNAME_1"]), ("mcp:files:write", ["text": masked]),
        ] {
            let outcome = try await call(name, args)
            #expect(outcome.status == "error" && "\(outcome)".contains("Suggest a Fix"), "\(name): \(outcome)")
        }
        #expect(document.text == mine && workspace.tabs.count == 1)

        #expect(try await call("propose_sql", ["sql": "SELECT 2"]).status == "ok")
        #expect(document.text == mine && workspace.tabs.count == 2)
        controller.aiSession?.startNewThread()
        #expect(try await call("propose_sql", ["sql": masked]).status == "ok")
        #expect(document.text == masked)
    }

    /// The tables are read after the click. The statement goes to nobody when
    /// the panel then belongs to another connection or conversation.
    @Test(arguments: ["connection", "conversation", "off", "none"])
    func aQuestionStaysWithTheConnectionItWasAskedOn(change: String) async throws {
        let assistant = try await Assistant(answer: "No.")
        defer { assistant.server.stop() }
        let controller = assistant.controller, (_, query) = try await failed(Self.insert)
        let destination = try #require(assistant.workspace.openAssistant())
        switch change {
        case "connection":
            controller.bind(session: Self.session(), catalog: nil, objects: [], profileID: nil)
            controller.giveConsentAndEnable()
        case "conversation": controller.aiSession?.startNewThread()
        case "off": controller.enabledForConnection = false
        default: break
        }
        await controller.ask(.fix, about: query, question: await query.question(), includingValues: false, to: destination)
        #expect(assistant.server.bodies.count == (change == "none" ? 1 : 0))
        #expect(controller.transcript.isEmpty == (change != "none"))
    }

    /// Its own words are for the assistant. The panel shows what was asked,
    /// offers no edit, which would send it with tools, and names the
    /// conversation after the statement.
    @Test func theConversationShowsWhatWasAsked() async throws {
        let assistant = try await Assistant(answer: "It is there already.")
        defer { assistant.server.stop() }
        let (_, query) = try await failed(Self.insert), question = await query.question()
        for kind in ErrorQuestion.Kind.allCases {
            for language in ["en", "vi"] {
                var question = question
                question.answersIn = language
                #expect(ErrorQuestion.Kind(asking: try #require(await question.content(kind)?.text)) == kind)
            }
        }
        #expect(ErrorQuestion.Kind(asking: "A statement failed. Correct it.\n\nPlease.") == nil)
        await assistant.controller.ask(.explain, about: query, question: question, includingValues: false)
        let threads = await assistant.controller.aiSession?.availableThreads() ?? []
        #expect(threads.map(\.title) == [String("Explain Error: INSERT INTO users (NAME_1, age) VALUES".prefix(48))])
    }

    /// The gate's own screen says what is missing.
    @Test(arguments: [AIPanelController.Availability.needsConsent, .disabledForConnection, .unlicensed])
    func nothingIsSentWhileTheGateIsClosed(reason: AIPanelController.Availability) async throws {
        let assistant = try await Assistant(answer: "No.", consent: reason != .needsConsent)
        defer { assistant.server.stop() }
        if reason == .disabledForConnection { assistant.controller.enabledForConnection = false }
        if reason == .unlicensed {
            assistant.controller.licenseStatus = { .none }
            // Access without a license is a setting of the app, which other
            // tests turn on meanwhile. It counts where the model can run.
            assistant.controller.onDeviceModelAvailable = { false }
        }
        var isShown = false
        assistant.workspace.showAssistant = { isShown = true }
        let (_, query) = try await failed(Self.insert)
        #expect(assistant.workspace.openAssistant() == nil)
        #expect(isShown)
        await assistant.controller.ask(.fix, about: query, question: await query.question(), includingValues: false)
        #expect(assistant.server.bodies.isEmpty)
        #expect(assistant.controller.transcript.isEmpty)
        #expect(assistant.controller.availability == reason)
    }

    @Test func theTablesOfTheStatementAreDescribed() async throws {
        let session = try await FailedStatementTests().sqlite()
        for sql in ["CREATE TABLE city (id INTEGER PRIMARY KEY)", "CREATE TABLE users (email TEXT NOT NULL UNIQUE DEFAULT 'ann@example.com', city INTEGER REFERENCES city(id))"] {
            for try await _ in session.connection.execute(sql) {}
        }
        let catalog = SchemaCatalog(session: session), objects = try await catalog.objects()
        func question(_ sql: String) async throws -> String {
            let document = EditorDocument(title: "One", text: sql)
            document.run(.all, on: session, presenter: Approve())
            try await wait { !document.isRunning }
            let query = try #require(document.failedQuery(on: session, objects: objects, catalog: catalog))
            return try #require(await query.question().content(.fix)?.text)
        }
        let text = try await question("INSERT INTO users (emial) VALUES ('x')")
        #expect(text.contains("- email TEXT, not null") && text.contains("- foreign key city to city.id"))
        #expect(text.contains("Engine: SQLite 3.") && !text.contains("ann@example.com") && !text.contains("Tables: "))
        let missing = try await question("SELECT * FROM usres")
        #expect(missing.contains("\n\nTables: users\n\n") && missing.contains("NAME_1 resembles: users"))
    }

    /// The names of all tables can be those of customers.
    @Test(arguments: [
        ("function fooo(integer) does not exist", ValueMask.Language.sql(.postgres), nil),
        ("column \"orders\" does not exist", .sql(.postgres), nil),
        ("relation \"shop.order\" does not exist", .sql(.postgres), "Tables: orders"),
        ("Table 'shop.order' doesn't exist", .sql(.mysql), "Tables: orders"), ("Invalid object name 'order'.", .sql(.sqlserver), "Tables: orders"),
        ("no such table: main.order", .sql(.sqlite), "Tables: orders"), ("relation \"invoice\" does not exist", .sql(.postgres), nil),
        ("no such index [order]", .script, "Collections: orders"), ("Collection `order` doesn't exist!", .script, "Collections: orders"),
    ] as [(String, ValueMask.Language, String?)])
    func onlyTablesLikeAMissingOneAreNamed(message: String, language: ValueMask.Language, expected: String?) async throws {
        let question = ErrorQuestion(
            statement: "SELECT 1", language: language, engine: "", failure: QueryFailure(message: message),
            names: ["customer_acme", "customer_ann_lee", "orders"]
        )
        let text = try #require(await question.content(.fix)?.text)
        #expect(!text.contains("customer") && expected.map(text.contains) ?? !text.contains("Tables: "), "\(text)")
    }

    /// The user looks for the data. A server can send megabytes of it.
    @Test(arguments: [false, true])
    func theFactsComeFirstAndHaveALimit(includingValues: Bool) async throws {
        var fields = ServerErrorFields()
        fields.detail = String(repeating: "y", count: 1_000_000)
        let failure = QueryFailure(DriverError.queryFailed(message: String(repeating: "x", count: 1_000_000), code: nil, fields: fields))
        let question = ErrorQuestion(statement: "SELECT 1", language: .sql(.postgres), engine: "", failure: failure)
        let content = try #require(await question.content(.explain, includingValues: includingValues))
        #expect(content.text.count < 12_000 && content.facts.contains("(cut)"))
        #expect(content.text == content.facts + "\n\n" + content.instructions)
        #expect(content.facts.hasPrefix("A statement failed. Explain the error.\n\nStatement:") && !content.facts.contains("No tools"))
    }

    @Test func aTextThatWasNotSentIsNoQuestion() async throws {
        let session = Self.session(), document = EditorDocument(title: "One", text: "\\copy users from 'a.csv'")
        document.run(.all, on: session)
        try await wait { !document.isRunning }
        #expect(document.failedResult?.failure != nil)
        #expect(document.failedQuery(on: session, objects: [], catalog: nil) == nil)
    }

    @Test func theAnswerIsAskedForInTheLanguageOfTheApp() async throws {
        var question = ErrorQuestion(statement: "SELECT", language: .sql(.postgres), engine: "PostgreSQL", failure: QueryFailure(message: "m"))
        question.answersIn = "vi"
        #expect(try #require(await question.content(.explain)).text.contains("Answer in Vietnamese."))
        question.answersIn = "en"
        #expect(try #require(await question.content(.explain)).text.contains("Answer in") == false)
    }

    // MARK: The fix

    private static let fixedAnswer = "The word is wrong.\n\n```sql\nSELECT * FROM users WHERE users.email = 'VALUE_1';\n```"
    private static let wrong = "SELCT * FROM users WHERE users.email = 'ann@example.com'"

    private func fix(_ statement: String, _ answer: String) async -> String? {
        let question = ErrorQuestion(
            statement: statement, language: .sql(.postgres), engine: "PostgreSQL", failure: QueryFailure(message: "syntax error"),
            names: ["users"], otherNames: ["email", "age"]
        )
        return await question.content(.fix)?.correction(in: answer)
    }

    @Test func onlyAClearAnswerIsAFix() async {
        #expect(await fix(Self.wrong, Self.fixedAnswer) == "SELECT * FROM users WHERE users.email = 'ann@example.com'")
        for answer in [
            "The cause is not clear.", "```sql\nSELECT 1", "```\nSELECT 1\n```\nor\n```\nSELECT 2\n```", "```\n```",
            "```\nSELECT 1; DROP TABLE users\n```", "```\nSELECT 'VALUE_7'\n```", "```\nSELCT * FROM users\nWHERE users.email = 'VALUE_1'\n```",
        ] {
            #expect(await fix(Self.wrong, answer) == nil, "\(answer)")
        }
    }

    @Test func aFixHasTheWordAMisspeltOneResembles() async throws {
        let question = ErrorQuestion(
            statement: "SELECT id -- the id\nFORM users WHERE name = 'Ann'", language: .sql(.postgres), engine: "",
            failure: QueryFailure(message: "syntax error at or near \"users\""), names: ["users"], otherNames: ["id", "name"]
        )
        let content = try #require(await question.content(.fix))
        #expect(content.facts.contains("NAME_1 users WHERE name = 'VALUE_1'") && content.facts.contains("NAME_1 resembles: FROM, FOR"))
        #expect(!content.facts.contains("FORM") && content.droppedComments(in: "SELECT id -- the id"))
        #expect(content.correction(in: "```\nSELECT id\nFROM users WHERE name = 'VALUE_1'\n```") == "SELECT id\nFROM users WHERE name = 'Ann'")
    }

    @Test(arguments: [("-- mine\nSELECT 1", "SELECT 1", true), ("-- mine\nSELECT 1", "-- mine\nSELECT 1", false), ("SELECT 1", "SELECT 2", false)])
    func commentsThatAFixLacksAreNamedWithTheValuesToo(statement: String, fix: String, expected: Bool) async throws {
        let question = ErrorQuestion(statement: statement, language: .sql(.postgres), engine: "", failure: QueryFailure(message: "no"))
        #expect(try #require(await question.content(.fix, includingValues: true)).droppedComments(in: fix) == expected)
    }

    /// The word a server repeats can be a value. The place in the statement
    /// is known here.
    @Test func thePlaceOfAnErrorIsSentAsTheStatementIs() async throws {
        let question = ErrorQuestion(
            statement: "SELECT id FROM FROM users WHERE name = 'FROM'", language: .sql(.postgres), engine: "",
            failure: QueryFailure(message: "syntax error at or near \"FROM\""), marked: "FROM", names: ["users"], otherNames: ["id", "name"]
        )
        #expect(try #require(await question.content(.explain)).facts.contains("syntax error at or near \"VALUE_1\"\nStopped near: FROM\n"))
    }

    /// SQLite reads a name that it does not know as a text.
    @Test func aValueIsNotPutInThePlaceOfAnother() async throws {
        let question = ErrorQuestion(
            statement: "UPDATE users SET name = \"Ann\" WHER name = \"ann\"", language: .sql(.sqlite), engine: "",
            failure: QueryFailure(message: "near \"name\": syntax error"), names: ["users"], otherNames: ["name"]
        )
        let content = try #require(await question.content(.fix))
        #expect(content.statement == "UPDATE users SET name = \"NAME_1\" NAME_2 name = \"NAME_3\"")
        #expect(content.correction(in: "```\nUPDATE users SET name = \"NAME_1\" WHERE name = \"NAME_3\"\n```")
            == "UPDATE users SET name = \"Ann\" WHERE name = \"ann\"")
    }

    @Test func aScriptOfTwoStatementsIsNoFix() async throws {
        let question = ErrorQuestion(
            statement: "db.users.find({ age: 5 }", language: .script, engine: "", failure: QueryFailure(message: "no"), names: ["users"]
        )
        let content = try #require(await question.content(.fix))
        #expect(content.correction(in: "```\ndb.users.find({ NAME_1: VALUE_1 })\n```") == "db.users.find({ age: 5 })")
        #expect(content.correction(in: "```\ndb.users.find({ NAME_1: VALUE_1 }); db.users.drop()\n```") == nil)
    }

    @Test func aFixIsOfferedUntilTheConversationGoesOn() async throws {
        let assistant = try await Assistant(answer: Self.fixedAnswer)
        defer { assistant.server.stop() }
        let (document, query) = try await failed(Self.wrong), controller = assistant.controller
        let question = await query.question()
        await controller.ask(.explain, about: query, question: question, includingValues: false)
        #expect(controller.fix == nil)
        await controller.ask(.fix, about: query, question: question, includingValues: false)
        #expect(controller.fix?.statement == "SELECT * FROM users WHERE users.email = 'ann@example.com'")
        #expect(document.text == Self.wrong && document.pendingEdit == nil && !document.isRunning)
        controller.draft = "Thanks"
        await controller.send(try #require(controller.prepareSend()))
        #expect(controller.fix == nil)
    }

    @Test func aStoppedAnswerChangesNothing() async throws {
        let assistant = try await Assistant(answer: nil)
        defer { assistant.server.stop() }
        let (document, query) = try await failed(Self.wrong), question = await query.question()
        let ask = Task { await assistant.controller.ask(.fix, about: query, question: question, includingValues: false) }
        try await wait { assistant.controller.transcript.last?.text == "Two tab" }
        #expect(!assistant.controller.canAskAlone)
        assistant.controller.stopTurn()
        await ask.value
        #expect(assistant.controller.fix == nil)
        #expect(document.text == Self.wrong && document.pendingEdit == nil)
        #expect(document.failedResult?.id == query.id.base as? UUID && document.shownTab == .error(query.id.base as! UUID))
    }

    // MARK: Use in Editor

    private struct EditorHost: View {
        @Bindable var document: EditorDocument
        var body: some View {
            SQLEditorTextView(
                text: $document.text, documentID: document.id, onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {},
                pendingEdit: $document.pendingEdit
            )
        }
    }

    private func textView(of view: some View) throws -> (NSWindow, RunnableTextView) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        @MainActor func find(in view: NSView) -> RunnableTextView? {
            if let found = view as? RunnableTextView { return found }
            for part in view.subviews {
                if let found = find(in: part) { return found }
            }
            return nil
        }
        return (window, try #require(find(in: host)))
    }

    @Test func onlyTheFailedStatementIsReplacedAndOneUndoBringsItBack() async throws {
        let (document, query) = try await failed("SELECT 1;\n-- the address\n\(Self.wrong);\nSELECT 2")
        let (window, view) = try textView(of: EditorHost(document: document))
        defer { window.contentView = nil }
        document.text = "SELECT 0;\n" + document.text + ";\nSELECT 3"
        let before = document.text
        try await wait { view.string == before }

        #expect(document.replaceStatement(of: query, with: "SELECT 'fixed'"))
        try await wait { document.pendingEdit == nil && document.text != before }

        #expect(document.text == before.replacingOccurrences(of: query.statement, with: "SELECT 'fixed'"))
        #expect(view.selectedRange().length == 0)
        view.undoManager?.undo()
        #expect(document.text == before)
        #expect(view.selectedRange().length == 0)
        #expect(view.undoManager?.canUndo == false)
        #expect(!document.isRunning)
    }

    /// The statement stands there twice, and the error mark tells which one
    /// failed. Once it was edited nothing does.
    @Test func theStatementThatFailedIsMeantAndNoOther() async throws {
        let (document, query) = try await failed("\(Self.wrong);\n\(Self.wrong);")
        #expect(document.range(of: query)?.location == 0)
        document.text = document.text.replacingOccurrences(of: Self.wrong, with: "SELCT 5")
        #expect(document.range(of: query) == nil)
    }

    @Test func aStatementThatIsGoneIsLeftAloneAndTheFixOpensInATab() async throws {
        let assistant = try await Assistant(answer: Self.fixedAnswer)
        defer { assistant.server.stop() }
        let workspace = assistant.workspace
        workspace.newEditorTab(text: Self.wrong)
        let document = try #require(workspace.activeTab?.failedQueryTab as? EditorDocument)
        let session = Self.session()
        document.run(.all, on: session, presenter: Approve())
        try await wait { !document.isRunning }
        let query = try #require(document.failedQuery(on: session, objects: [], catalog: nil))
        await assistant.controller.ask(.fix, about: query, question: await query.question(), includingValues: false)
        let fix = try #require(assistant.controller.fix)

        document.text = "SELECT 7"
        assistant.controller.finishFix(using: fix)

        #expect(document.text == "SELECT 7" && document.pendingEdit == nil)
        #expect(workspace.tabs.count == 2)
        let opened = try #require(workspace.activeTab?.failedQueryTab as? EditorDocument)
        #expect(opened.text == fix.statement && opened.results.isEmpty)
        #expect(assistant.controller.fix == nil)

        document.text = Self.wrong
        workspace.use(fix)
        #expect(document.pendingEdit?.new == fix.statement && workspace.tabs.count == 2)
        #expect(workspace.activeTab?.failedQueryTab === document)
    }

    // MARK: Document databases

    enum Shell: CaseIterable { case mongo, qdrant, elasticsearch }

    private func shell(_ kind: Shell, _ error: DataSourceError) async throws -> (any FailedQueryTab, FailedQuery, AnyView) {
        func apply(_ changes: [DataSourceChangeSet], _ session: DataSourceSession) async -> DataSourceBatchOutcome {
            await DataSourceWriteGate.apply(changes, on: session, presenter: Approve())
        }
        let refuse: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) }
        switch kind {
        case .mongo:
            let session = Self.store(.document, "MongoDB", error)
            let state = MongoShellTabState(title: "M", text: "db.city.find({});\ndb.users.insertOne({ email: \"ann@example.com\" })")
            state.text = "db.users.insertOne({ email: \"ann@example.com\" })"
            state.run(session: session, applyWrites: { await apply($0, session) })
            try await wait { !state.isRunning }
            let result = try #require(state.results.last), failure = try #require(result.buffer.failure)
            return (state, session.failedQuery(id: result.id, in: state, statement: result.script, failure: failure, collections: ["users"]),
                    AnyView(MongoShellTabView(state: state, session: session, collections: ["users"], onApplyWrites: refuse)))
        case .qdrant:
            let session = Self.store(.vector, "Qdrant", error)
            let state = QdrantQueryTabState(title: "Q", rawJSON: #"{"op":"delete","collection":"users","ids":[1],"note":"ann@example.com"}"#)
            state.mode = .json
            state.run(session: session, applyWrites: { await apply($0, session) })
            try await wait { !state.isRunning }
            return (state, session.failedQuery(id: "q", in: state, statement: state.ranText, failure: try #require(state.failure), collections: ["users"]),
                    AnyView(QdrantQueryTabView(state: state, session: session, collections: ["users"], onApplyWrites: refuse)))
        case .elasticsearch:
            let session = Self.store(.search, "Elasticsearch", error)
            let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{"index":"users","query":{"trem":{"email":"ann@example.com"}}}"#)
            state.run(session: session, applyWrites: { await apply($0, session) })
            try await wait { !state.isRunning }
            return (state, session.failedQuery(id: "e", in: state, statement: state.ranText, failure: try #require(state.failure), collections: ["users"]),
                    AnyView(ElasticsearchQueryTabView(state: state, session: session, collections: ["users"], onApplyWrites: refuse)))
        }
    }

    @Test(arguments: Shell.allCases)
    func aScriptIsExplainedAndReplacedLikeAStatement(kind: Shell) async throws {
        let (tab, query, tabView) = try await shell(kind, .queryFailed("no [email] for \"ann@example.com\" of 'bob@example.com'"))
        let text = try #require(await query.question().content(.fix)?.text)
        // JSON has the name of the collection in quotes, like a value.
        #expect(!text.contains("example.com") && !text.contains("email") && text.contains("users") == (kind == .mongo))
        #expect(!query.failure.isConnectionLost)

        let (window, view) = try textView(of: tabView)
        defer { window.contentView = nil }
        let before = tab.editedText
        #expect(tab.replaceStatement(of: query, with: "{ }"))
        try await wait { tab.pendingEdit == nil && tab.editedText != before }
        #expect(tab.editedText == "{ }")
        view.undoManager?.undo()
        #expect(tab.editedText == before)
    }

    /// What real servers write about a value they refuse. The place is made
    /// for each case, since the driver cannot create a collection or an index
    /// everywhere.
    @Test(arguments: Shell.allCases)
    func noValueInTheErrorOfAServerIsSent(kind: Shell) async throws {
        let name = "berry_help_\(UUID().uuidString.prefix(8).lowercased())"
        let none: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome = { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) }
        func open(_ driver: any DataSourceDriver, _ config: ConnectionConfig, _ kind: DataSourceKind) async throws -> DataSourceSession {
            DataSourceSession(
                profileID: nil, isProduction: false, connection: try await driver.connect(config), kind: kind,
                capabilities: DataSourceCapabilities(write: true), driverDisplayName: "", displayName: "test"
            )
        }
        func request(_ method: String, _ address: String, _ body: String = "") async throws {
            var request = URLRequest(url: try #require(URL(string: address)))
            request.httpMethod = method
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body.isEmpty ? nil : Data(body.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            #expect((200..<300).contains(status))
        }
        func check(_ statement: String, _ failure: QueryFailure?) async throws {
            let failure = try #require(failure, "\(statement)")
            let question = ErrorQuestion(statement: statement, language: .script, engine: "", failure: failure, names: [name])
            let text = try #require(await question.content(.explain)?.text)
            #expect(!text.lowercased().contains("zqann") && !text.lowercased().contains("zqlee"), "\(failure.message)\n\(text)")
        }
        switch kind {
        case .mongo:
            guard let server = TestServer.mongoFamily.first else { return }
            let session = try await open(MongoDriver(), ConnectionConfig(
                driver: .mongodb, name: "help", host: server.host, port: server.port, username: server.username,
                password: server.password, database: server.database, tlsMode: .disable
            ), .document)
            for filter in ["{ name: { $size: \"Zqann\" } }", "{ name: { $regex: \"Zqann(\" } }", "{ name: { $in: \"Zqann Zqlee\" } }"] {
                let state = MongoShellTabState(title: "M", text: "db.\(name).find(\(filter))")
                state.run(session: session, applyWrites: none)
                try await wait { !state.isRunning }
                try await check(state.text, state.results.last?.buffer.failure)
            }
            await session.connection.close()
        case .qdrant:
            guard let server = QdrantTestServer.qdrantFamily.first else { return }
            let address = "http://\(server.host):\(server.port)/collections/\(name)"
            try await request("PUT", address, #"{"vectors": {"size": 4, "distance": "Cosine"}}"#)
            let session = try await open(QdrantDriver(), ConnectionConfig(
                driver: .qdrant, name: "help", host: server.host, port: server.port, tlsMode: .disable
            ), .vector)
            for filter in [#"{"must": [{"has_id": ["Zqann Zqlee"]}]}"#, #"{"must": [{"key": "name", "range": {"gt": "Zqann"}}]}"#] {
                let state = QdrantQueryTabState(title: "Q", rawJSON: #"{"collection": "\#(name)", "filter": \#(filter)}"#)
                state.mode = .json
                state.run(session: session, applyWrites: none)
                try await wait { !state.isRunning }
                try await check(state.ranText, state.failure)
            }
            await session.connection.close()
            try await request("DELETE", address)
        case .elasticsearch:
            guard let server = ElasticsearchTestServer.elasticsearchFamily.first else { return }
            let address = "http://\(server.host):\(server.port)/\(name)"
            try await request("PUT", address, #"{"mappings": {"properties": {"age": {"type": "integer"}, "born": {"type": "date"}}}}"#)
            // The server does not read the values of a range when there is
            // nothing to find.
            try await request("PUT", address + "/_doc/1?refresh=true", #"{"age": 5, "born": "2024-01-02"}"#)
            let session = try await open(ElasticsearchDriver(), ConnectionConfig(
                driver: .elasticsearch, name: "help", host: server.host, port: server.port, tlsMode: .disable
            ), .search)
            for query in [#"{"term": {"age": "Zqann Zqlee"}}"#, #"{"range": {"born": {"gt": "Zqann"}}}"#, #"{"trem": {"age": "Zqann"}}"#] {
                let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{"index": "\#(name)", "query": \#(query)}"#)
                state.run(session: session, applyWrites: none)
                try await wait { !state.isRunning }
                try await check(state.ranText, state.failure)
            }
            await session.connection.close()
            try await request("DELETE", address)
        }
    }

    @Test(arguments: Shell.allCases)
    func aLostConnectionOfADocumentDatabaseIsKnown(kind: Shell) async throws {
        let (_, query, _) = try await shell(kind, .connectionLost("closed"))
        #expect(query.failure.isConnectionLost)
    }

    /// The words that failed are still there, as a part of what they became.
    @Test func aScriptThatWasCompletedIsNotReplaced() {
        let failed = "db.users.find({ age: 5 }", session = Self.store(.document, "MongoDB", .queryFailed("no"))
        let state = MongoShellTabState(title: "M", text: failed)
        let query = session.failedQuery(id: "m", in: state, statement: failed, failure: QueryFailure(message: "no"), collections: ["users"])
        #expect(state.range(of: query)?.length == failed.utf16.count)
        for text in [failed + ")", "db.city.find();\n\(failed))", failed + "; " + failed] {
            state.text = text
            #expect(state.range(of: query) == nil, "\(text)")
        }
        let whole = session.failedQuery(id: "m", in: state, statement: failed + ")", failure: QueryFailure(message: "no"), collections: ["users"])
        state.text = "db.city.find();\n\(failed))"
        #expect(state.range(of: whole)?.location == 16)
    }

    /// The form writes the JSON it ran, and only that editor makes the edit.
    @Test func theFormOfQdrantGivesWayToItsJSON() async throws {
        let session = Self.store(.vector, "Qdrant", .queryFailed("no")), state = QdrantQueryTabState(title: "Q", collection: "users")
        state.run(session: session, applyWrites: { _ in DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled) })
        try await wait { !state.isRunning }
        let query = session.failedQuery(id: "q", in: state, statement: state.ranText, failure: try #require(state.failure), collections: [])
        state.topK = 5
        state.vectorText = "[1, 2]"
        #expect(!state.replaceStatement(of: query, with: "{ }") && state.mode == .form)
        state.vectorText = ""
        #expect(state.replaceStatement(of: query, with: "{ }") && state.mode == .json)
    }

    // MARK: The bar and the card

    private func buttons(in view: NSView) -> [NSButton] {
        var found: [NSButton] = []
        if let button = view as? NSButton { found.append(button) }
        for part in view.subviews { found += buttons(in: part) }
        return found
    }

    /// Connected with a saved profile, which a lost connection is opened again with.
    private func connect(_ workspace: WorkspaceViewModel) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = NSTemporaryDirectory() + "berry-error-help-\(UUID().uuidString).db"
        try #require(FileManager.default.createFile(atPath: file, contents: nil))
        let profile = ConnectionProfile(driverID: "sqlite", name: "shop", filePath: file)
        workspace.save(profile: profile, secrets: ConnectionSecrets())
        await workspace.connect(profile: profile)
        try #require(workspace.session != nil)
    }

    @Test func aLostConnectionOffersToReconnectAndNoFix() async throws {
        let assistant = try await Assistant(answer: nil)
        defer { assistant.server.stop() }
        /// The picture, and how many of its buttons AppKit draws: the link
        /// "What Is Sent" always, the others on macOS 15 only.
        func shown(_ query: FailedQuery) async throws -> (picture: Data?, buttons: Int) {
            var count = 0
            let view = QueryErrorView(failure: query.failure, query: query).environment(assistant.workspace)
            let picture = try await ViewSnapshot.picture(of: view, size: CGSize(width: 600, height: 200)) { count = buttons(in: $0).count }
            return (picture.tiffRepresentation, count)
        }
        let (_, plain) = try await failed(Self.insert)
        let (_, lost) = try await failed(Self.insert, on: Self.session(failing: .connectionLost("closed")))
        let asking = try await shown(plain)
        #expect(asking.buttons > 0)
        #expect(!assistant.workspace.canReconnect)
        let without = try await shown(lost)

        try await connect(assistant.workspace)
        #expect(assistant.workspace.canReconnect)
        let with = try await shown(lost)
        // Reconnect alone is less than the questions and their link.
        #expect(without.buttons == 0 && with.buttons < asking.buttons)
        #expect(without.picture != with.picture)

        let session = assistant.workspace.session?.id
        assistant.workspace.reconnect()
        try await wait { assistant.workspace.session.map { $0.id != session } ?? false }
        #expect(assistant.server.bodies.isEmpty)
    }

    @Test func theChangedLinesAreMarked() {
        #expect(LineChange.changes(from: "a\nb\nc", to: "a\nB\nc\nd") == [.same("a"), .removed("b"), .added("B"), .same("c"), .added("d")])
        #expect(LineChange.changes(from: "a", to: "b") == [.removed("a"), .added("b")])
    }

    @Test(arguments: ["en", "vi"])
    func theTextsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Explain Error", "Suggest a Fix", "What Is Sent", "This statement is too long to send.", "The assistant is still answering.",
            "Question", "Include the values for this question", "Corrected statement", "It has not been run.", "Use in Editor",
            "Without them, values and unknown words are replaced by words such as VALUE_1 and NAME_1, and comments are left out. Names of tables and columns are sent, also those an unknown word resembles. So is a value without quotes that is a word of the query language.",
            "Instructions for the assistant", "It has not been run. The comments are removed.",
            "Removed: %@", "Added: %@",
            "Reconnect", "Copy", "Close", "Explain this error", "Suggest a fix for this error", "It was sent with its values.",
            "Text for the assistant", "Expanded", "Collapsed", "Words such as VALUE_1 and NAME_1 stand for what was not sent.",
            "Errors about accounts, passwords, keys, tokens or attached files are never sent to the assistant.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }

    // MARK: Pictures, saved only on request (`ViewSnapshot`)

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let assistant = try await Assistant(answer: "The first word is misspelled: `SELCT` is no command, so the server could not read the statement.\n\n```sql\nSELECT *\nFROM users\nWHERE users.email = 'VALUE_1'\nORDER BY age\n```")
        defer { assistant.server.stop() }
        let (_, query) = try await failed("SELCT * -- all\nFROM users\nWHERE users.email = 'ann@example.com'\nORDER BY age"), workspace = assistant.workspace
        let (_, insert) = try await failed(Self.insert), question = await insert.question()
        let (_, lost) = try await failed(Self.insert, on: Self.session(failing: .connectionLost("server closed the connection")))
        for width in [320.0, 760] {
            let size = CGSize(width: width, height: 220)
            try await ViewSnapshot.write("error-\(Int(width))", size: size, QueryErrorView(failure: insert.failure, query: insert).environment(workspace))
        }
        try await connect(workspace)
        let lostView = QueryErrorView(failure: lost.failure, query: lost).environment(workspace)
        try await ViewSnapshot.write("lost", size: CGSize(width: 480, height: 160), lostView)
        for (name, values, isOpen) in [("masked", false, false), ("values", true, false), ("instructions", false, true)] {
            let preview = ErrorQuestionPreview(
                load: { question }, ask: { _, _ in }, question: question, kind: .fix, includesValues: values, showsInstructions: isOpen
            )
            try await ViewSnapshot.write("question-\(name)", size: CGSize(width: 440, height: 440), preview)
        }
        let secret = FailedQuery(
            id: 1, tab: EditorDocument(title: "One"), statement: "CREATE ROLE ann WITH hunter2", language: .sql(.postgres), engine: "PostgreSQL",
            failure: QueryFailure(message: "syntax error at or near \"hunter2\""), names: { ([], []) }
        )
        for width in [320.0, 760] {
            let size = CGSize(width: width, height: 220)
            try await ViewSnapshot.write("secret-\(Int(width))", size: size, QueryErrorView(failure: secret.failure, query: secret).environment(workspace))
        }
        await assistant.controller.ask(.fix, about: query, question: await query.question(), includingValues: false)
        #expect(assistant.controller.fix != nil)
        let sent = try #require(assistant.controller.transcript.first?.text)
        let message = AskedQuestionMessage(title: ErrorQuestion.Kind.fix.message, text: sent, onLayoutChange: {}, showsText: true).padding()
        try await ViewSnapshot.write("message-open", size: CGSize(width: 280, height: 560), message)
        for width in [AIPanelView.minimumWidth, 420] {
            let panel = AIPanelView(controller: assistant.controller, onUpgrade: {}, onClose: {})
            try await ViewSnapshot.write("panel-\(Int(width))", size: CGSize(width: width, height: 760), settle: .milliseconds(600), panel)
        }
    }
}
