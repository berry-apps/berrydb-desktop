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
@Suite("Help with a failed statement", .serialized, .timeLimit(.minutes(2)))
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

        @MainActor
        init(answer: String?, consent: Bool = true) async throws {
            server = try await LoopbackAIServer.start(answer: answer)
            controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
                backendURL: server.baseURL, store: try BerryStore(path: ":memory:")
            )
            controller.useOfflineAccount()
            controller.licenseStatus = { .trial(daysLeft: 5) }
            controller.onDeviceModelAvailable = { false }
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

    private func failed(_ text: String, on session: Session = session(), objects: [SchemaObject] = []) async throws -> (EditorDocument, FailedQuery) {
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
        let question = await query.question(), preview = question.content(kind).text
        #expect(assistant.server.bodies.isEmpty)

        await assistant.controller.ask(kind, about: query, question: question, includingValues: false)

        #expect(assistant.texts == [preview])
        #expect(!preview.contains("example.com") && !preview.contains("41"))
        #expect(preview.contains("INSERT INTO users (email, age) VALUES ('VALUE_1', VALUE_2)"))
        #expect(preview.contains("Detail: Key (email)=(VALUE_3) already exists."))
        #expect(preview.contains("Constraint: users_email_key") && preview.contains("Engine: PostgreSQL"))
        let body = try #require(assistant.server.bodies.first.map { String(decoding: $0, as: UTF8.self) })
        #expect(!body.contains("example.com") && !body.contains("run_sql"))
    }

    @Test func theValuesGoAlongForOneQuestionOnly() async throws {
        let assistant = try await Assistant(answer: "It is there already.")
        defer { assistant.server.stop() }
        let (_, query) = try await failed(Self.insert)
        let question = await query.question()
        await assistant.controller.ask(.explain, about: query, question: question, includingValues: true)
        #expect(assistant.texts == [question.content(.explain, includingValues: true).text])
        #expect(assistant.texts[0].contains("ann@example.com") && assistant.texts[0].contains("bob@example.com"))

        assistant.controller.draft = "And now?"
        await assistant.controller.send(try #require(assistant.controller.prepareSend()))
        #expect(assistant.server.bodies.count == 2)
        #expect(!String(decoding: assistant.server.bodies[1], as: UTF8.self).contains("example.com"))
        #expect(assistant.controller.transcript[0].text.hasSuffix(ErrorQuestion.valuesNote))
    }

    /// Nothing tells which value of such a statement is the secret one, or
    /// that the server's message does not repeat it.
    @Test(arguments: [
        ("CREATE USER ann IDENTIFIED BY 'hunter2'", ValueMask.Language.sql(.mysql), "near ''hunter2'' at line 1"),
        ("UPDATE users SET name = 'hunter2' WHERE id = 5", .sql(.postgres), "password of \"hunter2\" is too short"),
        ("db.changeUserPassword(\"ann\", \"hunter2\")", .script, "no user hunter2"),
        ("{\"index\": \"users\", \"query\": {\"term\": {\"password\": \"$hunter2\"}}}", .script, "[term] hunter2"),
        ("db.users.insertOne({ user: \"ann\", pwd: hunter2 })", .script, "hunter2"),
    ] as [(String, ValueMask.Language, String)])
    func theValuesOfAnAccountAreNeverSent(statement: String, language: ValueMask.Language, message: String) {
        let question = ErrorQuestion(statement: statement, language: language, engine: "", failure: QueryFailure(message: message))
        #expect(question.isAboutSecrets)
        for kind in ErrorQuestion.Kind.allCases {
            let text = question.content(kind, includingValues: true).text
            #expect(!text.contains("hunter2") && text == question.content(kind).text, "\(text)")
        }
    }

    @Test func aBrokenQuoteIsExplained() {
        let question = ErrorQuestion(
            statement: "INSERT INTO people (name) VALUES ('O'Brien')", language: .sql(.postgres), engine: "PostgreSQL",
            failure: QueryFailure(message: "syntax error at or near \"Brien\"")
        )
        let text = question.content(.explain).text
        #expect(!text.contains("Brien") && text.contains("VALUES (VALUE_1") && text.contains("VALUE_1 stands for the rest"))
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
                #expect(ErrorQuestion.Kind(asking: question.content(kind).text) == kind)
            }
        }
        #expect(ErrorQuestion.Kind(asking: "This statement failed.") == nil)
        await assistant.controller.ask(.explain, about: query, question: question, includingValues: false)
        let threads = await assistant.controller.aiSession?.availableThreads() ?? []
        #expect(threads.map(\.title) == [String("Explain Error: INSERT INTO users (email, age) VALUES".prefix(48))])
    }

    /// The gate's own screen says what is missing.
    @Test(arguments: [AIPanelController.Availability.needsConsent, .disabledForConnection, .unlicensed])
    func nothingIsSentWhileTheGateIsClosed(reason: AIPanelController.Availability) async throws {
        let assistant = try await Assistant(answer: "No.", consent: reason != .needsConsent)
        defer { assistant.server.stop() }
        if reason == .disabledForConnection { assistant.controller.enabledForConnection = false }
        if reason == .unlicensed { assistant.controller.licenseStatus = { .none } }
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
            return await query.question().content(.fix).text
        }
        let text = try await question("INSERT INTO users (emial) VALUES ('x')")
        #expect(text.contains("- email TEXT, not null") && text.contains("- foreign key city to city.id"))
        #expect(text.contains("Engine: SQLite 3.") && !text.contains("ann@example.com") && !text.contains("Tables: "))
        let missing = try await question("SELECT * FROM usres")
        #expect(missing.contains("Tables: ") && missing.contains("users"))
    }

    @Test func aTextThatWasNotSentIsNoQuestion() async throws {
        let session = Self.session(), document = EditorDocument(title: "One", text: "\\copy users from 'a.csv'")
        document.run(.all, on: session)
        try await wait { !document.isRunning }
        #expect(document.failedResult?.failure != nil)
        #expect(document.failedQuery(on: session, objects: [], catalog: nil) == nil)
    }

    @Test func theAnswerIsAskedForInTheLanguageOfTheApp() {
        var question = ErrorQuestion(statement: "SELECT", language: .sql(.postgres), engine: "PostgreSQL", failure: QueryFailure(message: "m"))
        question.answersIn = "vi"
        #expect(question.content(.explain).text.contains("Answer in Vietnamese."))
        question.answersIn = "en"
        #expect(!question.content(.explain).text.contains("Answer in"))
    }

    // MARK: The fix

    private static let fixedAnswer = "The word is wrong.\n\n```sql\nSELECT * FROM users WHERE users.email = 'VALUE_1';\n```"
    private static let wrong = "SELCT * FROM users WHERE users.email = 'ann@example.com'"

    private func fix(_ statement: String, _ answer: String) -> String? {
        let question = ErrorQuestion(statement: statement, language: .sql(.postgres), engine: "PostgreSQL", failure: QueryFailure(message: "syntax error"))
        return question.content(.fix).correction(in: answer)
    }

    @Test func onlyAClearAnswerIsAFix() {
        #expect(fix(Self.wrong, Self.fixedAnswer) == "SELECT * FROM users WHERE users.email = 'ann@example.com'")
        for answer in [
            "The cause is not clear.", "```sql\nSELECT 1", "```\nSELECT 1\n```\nor\n```\nSELECT 2\n```", "```\n```",
            "```\nSELECT 1; DROP TABLE users\n```", "```\nSELECT 'VALUE_7'\n```", "```\nSELCT * FROM users\nWHERE users.email = 'VALUE_1'\n```",
        ] {
            #expect(fix(Self.wrong, answer) == nil, "\(answer)")
        }
        #expect(fix("CREATE ROLE ann LOGN PASSWORD 'hunter2'", "```\nCREATE ROLE ann LOGIN PASSWORD 'VALUE_1'\n```") == nil)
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
        #expect(!assistant.controller.canAskAboutError)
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
        func find(in view: NSView) -> RunnableTextView? { (view as? RunnableTextView) ?? view.subviews.lazy.compactMap(find).first }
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
                    AnyView(MongoShellTabView(state: state, session: session, isProduction: false, collections: ["users"], onApplyWrites: refuse)))
        case .qdrant:
            let session = Self.store(.vector, "Qdrant", error)
            let state = QdrantQueryTabState(title: "Q", rawJSON: #"{"op":"delete","collection":"users","ids":["ann@example.com"]}"#)
            state.mode = .json
            state.run(session: session, applyWrites: { await apply($0, session) })
            try await wait { !state.isRunning }
            return (state, session.failedQuery(id: "q", in: state, statement: state.ranText, failure: try #require(state.failure), collections: ["users"]),
                    AnyView(QdrantQueryTabView(state: state, session: session, isProduction: false, collections: ["users"], onApplyWrites: refuse)))
        case .elasticsearch:
            let session = Self.store(.search, "Elasticsearch", error)
            let state = ElasticsearchQueryTabState(title: "E", rawJSON: #"{"index":"users","query":{"trem":{"email":"ann@example.com"}}}"#)
            state.run(session: session, applyWrites: { await apply($0, session) })
            try await wait { !state.isRunning }
            return (state, session.failedQuery(id: "e", in: state, statement: state.ranText, failure: try #require(state.failure), collections: ["users"]),
                    AnyView(ElasticsearchQueryTabView(state: state, session: session, isProduction: false, collections: ["users"], onApplyWrites: refuse)))
        }
    }

    @Test(arguments: Shell.allCases)
    func aScriptIsExplainedAndReplacedLikeAStatement(kind: Shell) async throws {
        let (tab, query, tabView) = try await shell(kind, .queryFailed("no [email] for \"ann@example.com\" of 'bob@example.com'"))
        let text = await query.question().content(.fix).text
        #expect(!text.contains("example.com") && text.contains("users"))
        // A name in the error is sent only when the statement has it too.
        #expect(text.contains("email") == (kind != .qdrant))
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
        func check(_ statement: String, _ failure: QueryFailure?) throws {
            let failure = try #require(failure, "\(statement)")
            let question = ErrorQuestion(statement: statement, language: .script, engine: "", failure: failure, names: [name])
            let text = question.content(.explain).text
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
                try check(state.text, state.results.last?.buffer.failure)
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
                try check(state.ranText, state.failure)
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
                try check(state.ranText, state.failure)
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

    private func buttons(in view: NSView) -> [NSButton] { [view as? NSButton].compactMap(\.self) + view.subviews.flatMap(buttons) }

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
        /// The picture, and whether "What Is Sent" is in it: a link is the
        /// one button here that AppKit draws.
        func shown(_ query: FailedQuery) async throws -> (picture: Data?, asks: Bool) {
            var asks = false
            let view = QueryErrorView(failure: query.failure, query: query).environment(assistant.workspace)
            let picture = try await ViewSnapshot.picture(of: view, size: CGSize(width: 600, height: 200)) { asks = !buttons(in: $0).isEmpty }
            return (picture.tiffRepresentation, asks)
        }
        let (_, plain) = try await failed(Self.insert)
        let (_, lost) = try await failed(Self.insert, on: Self.session(failing: .connectionLost("closed")))
        #expect(try await shown(plain).asks)
        #expect(!assistant.workspace.canReconnect)
        let without = try await shown(lost)

        try await connect(assistant.workspace)
        #expect(assistant.workspace.canReconnect)
        let with = try await shown(lost)
        #expect(!without.asks && !with.asks)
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
            "Without them, every value is replaced by a word such as VALUE_1.", "Removed: %@", "Added: %@",
            "Reconnect", "Copy", "Close", "Explain this error", "Suggest a fix for this error", "It was sent with its values.",
            "Text for the assistant", "Expanded", "Collapsed", "A word such as VALUE_1 stands for a value that was not sent.",
            "This is about a user, a password or a key, so its values are never sent.",
        ] {
            #expect(strings[key] != nil, "\(key)")
        }
    }

    // MARK: Pictures, saved only on request (`ViewSnapshot`)

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let assistant = try await Assistant(answer: "The first word is misspelled: `SELCT` is no command, so the server could not read the statement.\n\n```sql\nSELECT *\nFROM users\nWHERE users.email = 'VALUE_1'\nORDER BY age\n```")
        defer { assistant.server.stop() }
        let (_, query) = try await failed("SELCT *\nFROM users\nWHERE users.email = 'ann@example.com'\nORDER BY age"), workspace = assistant.workspace
        let (_, insert) = try await failed(Self.insert), question = await insert.question()
        let (_, lost) = try await failed(Self.insert, on: Self.session(failing: .connectionLost("server closed the connection")))
        for width in [320.0, 760] {
            let size = CGSize(width: width, height: 220)
            try await ViewSnapshot.write("error-\(Int(width))", size: size, QueryErrorView(failure: insert.failure, query: insert).environment(workspace))
        }
        try await connect(workspace)
        let lostView = QueryErrorView(failure: lost.failure, query: lost).environment(workspace)
        try await ViewSnapshot.write("lost", size: CGSize(width: 480, height: 160), lostView)
        for (name, values) in [("masked", false), ("values", true)] {
            let preview = ErrorQuestionPreview(load: { question }, ask: { _, _ in }, question: question, kind: .fix, includesValues: values)
            try await ViewSnapshot.write("question-\(name)", size: CGSize(width: 440, height: 440), preview)
        }
        let secret = ErrorQuestion(
            statement: "CREATE USER ann IDENTIFIED BY 'x'", language: .sql(.mysql), engine: "MySQL", failure: QueryFailure(message: "denied")
        )
        let refusing = ErrorQuestionPreview(load: { secret }, ask: { _, _ in }, question: secret)
        try await ViewSnapshot.write("question-secret", size: CGSize(width: 440, height: 440), refusing)
        await assistant.controller.ask(.fix, about: query, question: await query.question(), includingValues: false)
        #expect(assistant.controller.fix != nil)
        let sent = try #require(assistant.controller.transcript.first?.text)
        let message = ErrorQuestionMessage(kind: .fix, text: sent, onLayoutChange: {}, showsText: true).padding()
        try await ViewSnapshot.write("message-open", size: CGSize(width: 280, height: 560), message)
        for width in [280.0, 420] {
            let panel = AIPanelView(controller: assistant.controller, onUpgrade: {}, onClose: {})
            try await ViewSnapshot.write("panel-\(Int(width))", size: CGSize(width: width, height: 760), settle: .milliseconds(600), panel)
        }
    }
}
