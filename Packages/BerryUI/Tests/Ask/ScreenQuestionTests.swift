import BerryAI
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// Ask on the screens that analyse something: what is offered there, what is
/// sent, and where the names in the answer lead. The assistant is a server on
/// this Mac.
@MainActor
@Suite("Questions about a screen", .serialized, .timeLimit(.minutes(5)))
struct ScreenQuestionTests {
    private struct Assistant {
        let server: LoopbackAIServer
        let controller: AIPanelController
        let workspace: WorkspaceViewModel

        @MainActor
        init(answer: String? = "Yes.", on session: Session = ScreenQuestionTests.session(), consent: Bool = true) async throws {
            server = try await LoopbackAIServer.start(answer: answer)
            controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
                backendURL: server.baseURL, store: try BerryStore(path: ":memory:")
            )
            controller.useOfflineAccount()
            controller.licenseStatus = { .trial(daysLeft: 5) }
            controller.prefersOnDeviceModel = { false }
            controller.turnBooked = {}
            controller.bind(session: session, catalog: nil, objects: [], profileID: nil)
            if consent { controller.giveConsentAndEnable() }
            workspace = try WorkspaceViewModel(storePath: ":memory:")
            workspace.session = session
            workspace.assistant = controller
            controller.openScreenItem = { [weak workspace] in workspace?.go(to: $0, from: $1) }
        }

        /// The texts the server received.
        var texts: [String] {
            server.bodies.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }.compactMap { $0["text"] as? String }
        }

        @MainActor
        func question(_ screen: AskScreen) throws -> ScreenQuestion {
            guard case .ready(let question) = workspace.askOffer(for: screen) else { throw DriverError.notConnected }
            return question
        }
    }

    private static func session(_ connection: RecordedConnection = RecordedConnection(matching: .contains, replies: [])) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
    }

    private static func key(_ schema: String?, _ name: String) -> SchemaObjectKey { SchemaObjectKey(database: schema, name: name, kind: "table") }

    private static func finding(_ schema: String, _ name: String = "users", example: String? = nil) -> Insight {
        Insight(
            id: "schema.missing_pk.\(name)", severity: .warning, category: .schema, title: "Table \(name) has no primary key",
            detail: "\(name) has no primary-key column." + (example.map { Insight.exampleMark + $0 } ?? ""),
            targetNode: "table:\(schema).\(name)", targetName: name, targetSchema: schema, exampleSQL: example
        )
    }

    private static let example = "SELECT * FROM users WHERE email = 'ann@example.com'"

    private static var findings: ToolScreens.Insights {
        ToolScreens.Insights(list: [finding("app"), finding("audit", example: example), finding("app", "orders")], isLoading: false)
    }

    private static func graph(selecting table: SchemaObjectKey?) -> ToolScreens.GraphExplorer {
        let graph = StoredGraph.usersAndOrders
        var shown = ToolScreens.GraphExplorer()
        shown.objects = GraphObject.all(in: graph)
        shown.selected = shown.objects?.first { $0.key == table }?.id
        shown.overview = shown.selected.flatMap { TableGraphOverview(of: $0, in: graph) }
        return shown
    }

    private func isOff(_ offer: AskOffer) -> Bool { if case .off = offer { true } else { false } }
    private func reason(_ offer: AskOffer) -> String? { if case .notNow(let text) = offer { text } else { nil } }

    // MARK: The text

    @Test func theConversationKnowsAQuestionByItsTitle() throws {
        #expect(Set(PreparedQuestion.allCases.map(\.request)).count == PreparedQuestion.allCases.count)
        let question = ScreenQuestion(
            screen: .insights, about: "", topic: "", prepared: [], facts: ScreenQuestion.heading + "\n\nFindings: 1.", listed: 1, total: 1, names: [],
            links: ScreenLinks([], origin: .init(profileID: nil, sessionID: nil, name: ""))
        )
        for prepared in PreparedQuestion.allCases {
            #expect(AskedQuestion(question.text(for: .prepared(prepared)))?.title == prepared.title)
        }
        let own = "Why?\n\nIs it bad?"
        #expect(AskedQuestion(question.text(for: .own(own)))?.title == own)
        #expect(AskedQuestion(own) == nil && AskedQuestion(ScreenQuestion.heading) == nil)
    }

    /// The preview is made of the same two parts as the message.
    @Test func whatIsShownIsWhatIsSent() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        assistant.workspace.toolScreens.insights = Self.findings
        let question = try assistant.question(.insights)
        #expect(assistant.server.bodies.isEmpty)
        for asked in [ScreenQuestion.Asked.prepared(.firstFinding), .own("Is this bad?")] {
            let place = try #require(assistant.workspace.openAssistant())
            await assistant.controller.ask(question, asked, to: place)
            let sent = try #require(assistant.texts.last)
            #expect(sent == question.facts + "\n\n" + question.instructions(for: asked))
            #expect(sent.contains("No tools are available for this question"))
            #expect(assistant.controller.transcript.last { $0.role == .user }?.text == sent)
        }
        #expect(assistant.texts.count == 2)
        #expect(!assistant.texts.joined().contains("example.com"))
    }

    /// The next message has the tools again.
    @Test func aLaterToolGetsNoMoreThanTheQuestionHad() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let controller = assistant.controller, workspace = assistant.workspace
        workspace.newEditorTab(text: Self.example)
        controller.readActiveTab = { workspace.activeTabSnapshot() }
        controller.readTab = { workspace.read($0, $1) }
        func read() async throws -> String {
            let executor = try #require(controller.executor)
            return "\(await executor.execute(AIToolCall(id: "1", name: "read_current_tab", args: [:])))"
        }
        #expect(try await read().contains("ann@example.com"))
        workspace.toolScreens.insights = Self.findings
        let question = try assistant.question(.insights), place = try #require(workspace.openAssistant())
        await controller.ask(question, .prepared(.firstFinding), to: place)
        #expect(try await !read().contains("example.com"))
    }

    // MARK: What is offered

    @Test func aSelectedFindingHasQuestionsOfItsOwn() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        var shown = Self.findings
        assistant.workspace.toolScreens.insights = shown
        let all = try assistant.question(.insights)
        #expect(all.prepared == [.firstFinding, .findingsSummary] && all.total == 3 && all.listed == 3)

        shown.selectedPlace = shown.list[1].place
        assistant.workspace.toolScreens.insights = shown
        let one = try assistant.question(.insights)
        #expect(one.prepared == [.findingMeaning, .findingCheck, .findingFix])
        #expect(one.about.contains("Table users has no primary key"))
        #expect(one.facts.contains("about the table audit.users") && !one.facts.contains("about the table app."))
        #expect(one.facts.contains("2 other entries of the screen are left out."))
        #expect(!one.facts.contains("example.com"))
    }

    /// The people who answered did not write for the assistant.
    @Test func factsHoldNoAnswerAndNoAuthor() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace, model = workspace.findingsModel
        let open = FoundThings.withoutKey("orders"), repeated = FoundThings.repeated("orders_a", of: "bills", by: "orders_b")
        let report = FoundThings.report([
            FindingsReport.Item(finding: open), FindingsReport.Item(finding: repeated),
            FoundThings.answered(FoundThings.withoutKey("logs"), "Zqanswer of the audit team"),
            FoundThings.answered(FoundThings.withoutKey("events"), "Zqreason of the audit team", setAside: true),
        ])
        await model.load { _ in report }
        workspace.toolScreens.insights = model.forAssistant
        workspace.openTool(.insights)

        let asked = try assistant.question(.insights)
        let read = try #require(workspace.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true)))
        for facts in [asked.facts, read.facts] {
            #expect(facts.contains(FindingWords.title(open, in: .english)) && facts.contains(FindingWords.question(open.check, in: .english)))
            #expect(facts.contains("exact, from the catalog of the server"))
            // Without the cautions it would advise what the screen warns of.
            for finding in [open, repeated] { #expect(facts.contains(FindingWords.explanation(finding, in: .english)), "\(facts)") }
            #expect(facts.contains("DROP INDEX locks the whole table"))
            #expect(facts.contains("Open findings: 2. Answered by a person: 1. Set aside by a person: 1."))
            #expect(!facts.contains("Zq") && !facts.contains("Ann"), "\(facts)")
        }
        #expect(asked.total == 2)

        model.selection = .finding(repeated.id)
        workspace.toolScreens.insights = model.forAssistant
        let one = try assistant.question(.insights)
        #expect(one.prepared == [.findingMeaning, .findingCheck, .findingFix] && one.about.contains("orders_a"))
        // A link goes by the table and by the index.
        let links = ScreenLinks(ToolScreens.Insights.Item.finding(repeated).names, origin: Self.origin)
        #expect(self.links("Look at `orders_a` of `shop.bills`.", links) == [
            "orders_a": .finding(repeated.id), "shop.bills": .finding(repeated.id),
        ])
    }

    /// That nothing was found says nothing where nobody looked.
    @Test func whatWasNotCheckedIsToldWithTheNumberOfFindings() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace, model = workspace.findingsModel
        let gaps = [
            FindingGap(check: .keyNearLimit, reason: .missingRight("USAGE"), tables: 12),
            FindingGap(check: .indexIdle, reason: .failed("Can't find file: './zq/gone.MYI'")),
        ]
        func facts(_ report: FindingsReport) async throws -> String {
            await model.load { _ in report }
            workspace.toolScreens.insights = model.forAssistant
            workspace.openTool(.insights)
            return try #require(workspace.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true))).facts
        }
        let report = FoundThings.report([], pending: [.indexRepeated], gaps: gaps, seesEverything: false, schemas: ["audit", "shop"])
        let said = try await facts(report)
        #expect(said.contains("Open findings: 0."))
        for line in FindingWords.coverage(report.coverage, in: .english) { #expect(said.contains(line), "\(line)") }
        #expect(said.contains("13 of 15 checks ran.") && said.contains("audit, shop") && said.contains("Not checked: 1. Checked in part: 1."))
        for gap in gaps {
            #expect(said.contains(FindingWords.name(gap.check, in: .english) + ": " + FindingWords.notChecked(gap, in: .english)))
        }
        // The words of the server can hold what the person did not mean to send.
        #expect(!said.contains("zq"), "\(said)")
        let file = try await facts(FoundThings.report([Finding](), gaps: FoundThings.sqliteGaps, statistics: nil))
        #expect(file.contains("8 of 8 checks ran.") && file.contains(FindingWords.notForEngine(7, in: .english)))
        #expect(file.contains(FindingWords.name(.oldTransactionIDs, in: .english)))
        #expect(!file.contains("Not checked") && !file.contains("No statistics were read."), "\(file)")
        #expect(said.contains(TabFacts.time(FoundThings.day)))

        await model.loadQueries { InsightsReport(insights: [], workloadSkipped: nil, queries: 5, queriesRead: 3) }
        let whole = try await facts(FoundThings.report([Finding]()))
        #expect(whole.contains("no plan of them was read: 2."))
        #expect(whole.contains("15 of 15 checks ran.") && !whole.contains("Not checked"))
        await model.loadQueries {
            InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0, historyFailure: "zqerror")
        }
        let unread = try await facts(report)
        #expect(unread.contains("the stored history could not be read") && !unread.contains("zq"), "\(unread)")
    }

    @Test func aLongScreenSaysWhatItLeavesOut() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let list = (1...312).map { Self.finding("app", "a_table_with_a_long_name_\($0)") }
        assistant.workspace.toolScreens.insights = ToolScreens.Insights(list: list, isLoading: false)
        let question = try assistant.question(.insights)
        #expect(question.listed > 10 && question.listed < 312 && question.total == 312)
        #expect(question.facts.contains("Listed here: \(question.listed) of 312 findings."))
        #expect(question.facts.count < 13_000)
    }

    @Test func aTableInTheGraph() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        assistant.workspace.toolScreens.graph = Self.graph(selecting: nil)
        let whole = try assistant.question(.graphExplorer)
        #expect(whole.prepared == [.schemaSubject, .tableGroups])
        #expect(whole.facts.contains("Table app.orders") && whole.facts.contains("Table audit.users"))
        assistant.workspace.toolScreens.graph = Self.graph(selecting: Self.key("app", "users"))
        let question = try assistant.question(.graphExplorer)
        #expect(question.prepared == [.tableChange, .tableOrder, .tableRole])
        #expect(question.facts.contains("referred to or read by 1: app.orders") && !question.facts.contains("audit.users"))
        // Nothing is asked about a table before it is known what depends on it.
        var shown = Self.graph(selecting: Self.key("app", "users"))
        shown.overview = nil
        assistant.workspace.toolScreens.graph = shown
        #expect(reason(assistant.workspace.askOffer(for: .graphExplorer)) != nil)
    }

    @Test func anEmptyScreenOffersNothing() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let nothing = L("There is nothing here to ask about yet.")
        for screen in [AskScreen.insights, .graphExplorer, .schemaHistory, .activity, .plan(UUID())] {
            #expect(reason(assistant.workspace.askOffer(for: screen)) == nothing, "\(screen)")
        }
        assistant.workspace.toolScreens.insights = ToolScreens.Insights(isLoading: false)
        var graph = ToolScreens.GraphExplorer()
        graph.objects = []
        assistant.workspace.toolScreens.graph = graph
        assistant.workspace.toolScreens.history = ToolScreens.SchemaHistory(marks: .loaded([]))
        for screen in [AskScreen.insights, .graphExplorer, .schemaHistory] {
            #expect(reason(assistant.workspace.askOffer(for: screen)) == nothing, "\(screen)")
        }
    }

    @Test(arguments: ["off", "consent", "license"])
    func whileTheAssistantIsOffAskSaysHowToTurnItOn(why: String) async throws {
        let assistant = try await Assistant(consent: why != "consent")
        defer { assistant.server.stop() }
        assistant.workspace.toolScreens.insights = Self.findings
        switch why {
        case "off": assistant.controller.enabledForConnection = false
        case "license":
            assistant.controller.licenseStatus = { .none }
            // Access without a license is a setting of the app, which other
            // tests turn on meanwhile. It counts where the model can run.
            assistant.controller.onDeviceModelAvailable = { false }
        default: assistant.controller.enabledForConnection = true
        }
        #expect(isOff(assistant.workspace.askOffer(for: .insights)))
        #expect(assistant.workspace.openAssistant() == nil)
        #expect(assistant.server.bodies.isEmpty)
    }

    // MARK: A plan

    private struct Planned {
        let assistant: Assistant
        let connection: RecordedConnection
        let document: EditorDocument
        let result: UUID
    }

    private func plan(of statement: String) async throws -> Planned {
        let connection = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["id", "parent", "notused", "detail"], rows: [
                [.int(2), .int(0), .int(0), .text("SCAN orders")], [.int(3), .int(0), .int(0), .text("SEARCH users USING INDEX users_email_idx (email=?)")],
            ]),
        ])
        let session = Self.session(connection), assistant = try await Assistant(on: session)
        assistant.workspace.newEditorTab(text: statement)
        let document = try #require(assistant.workspace.activeTab?.failedQueryTab as? EditorDocument)
        document.explain(on: session, objects: ["users", "orders"].map { SchemaObject(kind: .table, name: $0) })
        try await DiagramServer.wait { !document.isRunning }
        return Planned(assistant: assistant, connection: connection, document: document, result: try #require(document.results.last?.id))
    }

    /// Neither the question nor a link in its answer sends the statement.
    @Test func aQuestionAboutAPlanDoesNotRunItsStatement() async throws {
        let planned = try await plan(of: "SELECT * FROM users, orders WHERE users.email = 'ann@example.com'")
        let assistant = planned.assistant
        defer { assistant.server.stop() }
        let calls = planned.connection.log.calls.count
        let whole = try assistant.question(.plan(planned.result))
        #expect(whole.prepared == [.planExplained, .planFaster])
        planned.document.pane.selectedSteps[planned.result] = 1
        let step = try assistant.question(.plan(planned.result))
        #expect(step.prepared == [.stepSlow, .stepFaster, .planExplained, .planFaster])
        #expect(step.facts.contains("Selected: step 2.") && step.facts.contains("The statement was not run"))
        #expect(!step.facts.contains("example.com") && !step.topic.contains("users"))

        let place = try #require(assistant.workspace.openAssistant())
        await assistant.controller.ask(step, .prepared(.stepSlow), to: place)
        #expect(assistant.texts.count == 1)
        planned.document.pane.isCollapsed = true
        let link = ScreenLinks.Link(name: "step 1", item: .step(plan: planned.result, 0))
        assistant.workspace.go(to: link, from: step.links.origin)
        #expect(assistant.workspace.screenTarget?.item == link.item)
        #expect(!planned.document.pane.isCollapsed && planned.document.shownTab == .result(planned.result))
        #expect(planned.connection.log.calls.count == calls)
    }

    @Test func aPlanAboutAPasswordIsNotSent() async throws {
        let planned = try await plan(of: "SELECT * FROM users WHERE password = 'zq-918273'")
        defer { planned.assistant.server.stop() }
        let offer = planned.assistant.workspace.askOffer(for: .plan(planned.result))
        #expect(reason(offer)?.contains("never sent") == true)
    }

    // MARK: Links

    private func links(_ text: String, _ links: ScreenLinks) -> [String: ScreenItem] {
        let linked = links.linked(RenderedChatBlock.inline(text))
        var found: [String: ScreenItem] = [:]
        for run in linked.runs {
            guard let url = run.link, let link = links.link(for: url) else { continue }
            found[String(linked[run.range].characters)] = link.item
        }
        return found
    }

    private static let origin = ScreenLinks.Origin(profileID: nil, sessionID: nil, name: "shop")

    @Test func twoTablesOfOneNameAreToldApart() {
        let app = Self.key("app", "users"), audit = Self.key("audit", "users"), orders = Self.key("app", "orders")
        let made = ScreenLinks([app, audit, orders].map { .init(schema: $0.database, name: $0.name, item: .table($0)) }, origin: Self.origin)
        let found = links("`app.users` and audit.users, then `users`, `orders` and orders. Not app.users.email or `my_orders`.", made)
        #expect(found == ["app.users": .table(app), "audit.users": .table(audit), "orders": .table(orders)])
        // Only as code: the last one is an ordinary word.
        let plain = links("The orders are fine.", made)
        #expect(plain.isEmpty)
        #expect(links("See [app.users](https://example.com).", made).isEmpty)
    }

    @Test func aStepAndAnIndexAreLinks() {
        let plan = UUID()
        let made = ScreenLinks([
            .init(name: "step 3", item: .step(plan: plan, 2), isPhrase: true), .init(name: "step 31", item: .step(plan: plan, 30), isPhrase: true),
            .init(name: "users_email_idx", item: .step(plan: plan, 2)), .init(name: "Đơn hàng", item: .step(plan: plan, 30)),
        ], origin: Self.origin)
        let found = links("Step 3 reads users_email_idx; step 31 does not. Step 4 is new. **Bảng** `\"Đơn hàng\"`.", made)
        #expect(found["Step 3"] == .step(plan: plan, 2) && found["step 31"] == .step(plan: plan, 30))
        #expect(found["users_email_idx"] == .step(plan: plan, 2))
        #expect(found["\"Đơn hàng\""] == .step(plan: plan, 30))
        #expect(found.count == 4)
        #expect(ScreenLinks([], origin: Self.origin).isEmpty)
    }

    /// The assistant cannot make a link to something else.
    @Test func onlyWhatWasOnTheScreenIsALink() throws {
        let made = ScreenLinks([.init(name: "a_b", item: .query("x"))], origin: Self.origin)
        for text in ["berrydb-screen://item/1", "berrydb-screen://item/-1", "berrydb-screen://item/x", "https://item/0"] {
            let url = try #require(URL(string: text))
            #expect(made.link(for: url) == nil)
        }
        let url = try #require(URL(string: "berrydb-screen://item/0"))
        #expect(made.link(for: url)?.item == .query("x"))
    }

    @Test func aNameInTheAnswerLeadsToItsFinding() async throws {
        let assistant = try await Assistant(answer: "Begin with `audit.users`, then look at `orders`.")
        defer { assistant.server.stop() }
        let workspace = assistant.workspace, shown = Self.findings
        workspace.toolScreens.insights = shown
        let question = try assistant.question(.insights), place = try #require(workspace.openAssistant())
        await assistant.controller.ask(question, .prepared(.firstFinding), to: place)
        let answer = try #require(assistant.controller.transcript.last)
        let made = try #require(assistant.controller.links(in: answer.id))
        let found = links(answer.text, made)
        #expect(found["audit.users"] == .query(shown.list[1].place))
        #expect(found["orders"] == .query(shown.list[2].place))
        let asked = try #require(assistant.controller.transcript.first)
        #expect(assistant.controller.links(in: asked.id) == nil)
    }

    /// Two connections can have a table of one name.
    @Test func aLinkStaysWithItsConnection() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace, link = ScreenLinks.Link(name: "app.users", item: .table(Self.key("app", "users")))
        workspace.toolScreens.graph = Self.graph(selecting: nil)
        let origin = try assistant.question(.graphExplorer).links.origin
        workspace.go(to: link, from: origin)
        #expect(workspace.screenTarget?.item == link.item && workspace.quickActionError == nil)
        #expect(workspace.activeTab?.id == WorkspaceTab.tool(.graphExplorer).id)
        workspace.arrive(isThere: true)
        #expect(workspace.screenTarget == nil && workspace.quickActionError == nil)

        workspace.session = Self.session()
        workspace.go(to: link, from: origin)
        #expect(workspace.screenTarget == nil)
        #expect(workspace.quickActionError?.contains("shop") == true)
    }

    @Test func theUserIsToldWhatIsGone() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace
        workspace.toolScreens.graph = Self.graph(selecting: nil)
        let origin = try assistant.question(.graphExplorer).links.origin
        workspace.go(to: .init(name: "app.users", item: .table(Self.key("app", "users"))), from: origin)
        workspace.arrive(isThere: false)
        #expect(workspace.quickActionError?.contains("app.users") == true)
        for item in [ScreenItem.step(plan: UUID(), 0), .session(ServerSessionKey(id: ServerSessionID(7), start: nil))] {
            workspace.quickActionError = nil
            workspace.go(to: .init(name: "it", item: item), from: origin)
            #expect(workspace.quickActionError?.contains("it") == true && workspace.screenTarget == nil)
        }
    }

    // MARK: The menu

    @Test func theMenuOpensAskOnTheScreenInFront() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace
        workspace.newEditorTab(text: "SELECT 1")
        #expect(!workspace.hasAskableTab)
        let screens: [(WorkspaceToolKind, AskScreen)] = [
            (.insights, .insights), (.graphExplorer, .graphExplorer), (.timeline, .schemaHistory), (.processes, .activity),
        ]
        for (tool, screen) in screens {
            workspace.openTool(tool)
            #expect(workspace.hasAskableTab)
            workspace.askAboutScreen()
            #expect(workspace.askRequest == screen)
            workspace.askRequest = nil
        }
        workspace.openTool(.history)
        #expect(!workspace.hasAskableTab)
        #expect(ShortcutAction.askAboutScreen.defaultShortcut.display == "⇧⌘J")
        #expect(ShortcutAction.allCases.count { $0.defaultShortcut.display == "⇧⌘J" } == 1)
    }

    /// While the plan of a session is on its way there is no button, and Ask
    /// must not open once the list is back.
    @Test func aPlanThatIsNotHereYetKeepsNoRequest() async throws {
        let assistant = try await Assistant()
        defer { assistant.server.stop() }
        let workspace = assistant.workspace, gate = AsyncStream<Void>.makeStream()
        workspace.openTool(.processes)
        let running = ProcessListStateTests.session(4242, query: "SELECT count(*) FROM orders")
        let model = await SessionPlanTests.model([running]) { for await _ in gate.stream {} }
        workspace.processes = model
        model.showPlan(of: running)
        let plan = try #require(model.plan)
        #expect(workspace.hasAskableTab && plan.result.reading == nil)
        workspace.askAboutScreen()
        #expect(workspace.askRequest == nil)
        #expect(workspace.quickActionError == L("There is nothing here to ask about yet."))

        gate.continuation.finish()
        await plan.waitUntilShown()
        workspace.quickActionError = nil
        workspace.askAboutScreen()
        #expect(workspace.askRequest == AskScreen.activity && workspace.quickActionError == nil)
    }

    /// Without the assistant no screen has the button.
    @Test func withoutTheAssistantThereIsNoRequest() throws {
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        workspace.openTool(.insights)
        workspace.askAboutScreen()
        #expect(workspace.askRequest == nil)
    }

    // MARK: Pictures, saved only on request (`ViewSnapshot`)

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let assistant = try await Assistant(answer: "Begin with `audit.users`: it has **no primary key**, so its rows cannot be told apart.")
        defer { assistant.server.stop() }
        let workspace = assistant.workspace
        var shown = Self.findings
        workspace.toolScreens.insights = shown
        let all = try assistant.question(.insights)
        shown.selectedPlace = shown.list[1].place
        workspace.toolScreens.insights = shown
        let one = try assistant.question(.insights)
        for (name, question) in [("all", all), ("one", one)] {
            let form = AskForm(question: question, showsInstructions: name == "one") { _ in }
            try await ViewSnapshot.write("ask-\(name)", size: CGSize(width: 440, height: 480), form)
        }
        assistant.controller.enabledForConnection = false
        let off = AskPopover(offer: workspace.askOffer(for: .insights), openAssistant: {}) { _, _ in }
        try await ViewSnapshot.write("ask-off", size: CGSize(width: 320, height: 130), off)
        assistant.controller.enabledForConnection = true

        for width in [420.0, 760] {
            let panel = FindingsView(
                model: FindingsModel(), schema: .checked, key: 0, load: { _ in FoundThings.report([FoundThings.withoutKey("users")]) },
                loadQueries: { InsightsReport(insights: shown.list, workloadSkipped: nil, queries: 3, queriesRead: 3) },
                onReveal: { _ in }, onOpenSQL: { _ in }, onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
            )
            try await ViewSnapshot.write("ask-insights-\(Int(width))", size: CGSize(width: width, height: 360), panel.environment(workspace))
        }
        let place = try #require(workspace.openAssistant())
        await assistant.controller.ask(all, .prepared(.firstFinding), to: place)
        let panel = AIPanelView(controller: assistant.controller, onUpgrade: {}, onClose: {})
        try await ViewSnapshot.write("ask-answer", size: CGSize(width: 360, height: 560), settle: .milliseconds(600), panel)
    }
}
