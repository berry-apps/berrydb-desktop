import AppKit
import BerryAI
import BerryDriverKit
import BerryDriverTestKit
import BerryLicense
import BerryStore
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryUI

/// A card that waits in the panel answers Return only while it has the
/// keyboard, and one of its buttons does what it says.
@MainActor
@Suite("Return key and the approval card", .serialized, .oneKeyboard)
struct ApprovalCardKeyTests {
    @MainActor private struct Panel {
        let controller: AIPanelController
        let window: NSWindow

        func settle(turns: Int = 10) async throws {
            for _ in 0..<turns {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        /// Gives the keyboard to what Tab reaches after the editor.
        func focus(stepsAfterEditor steps: Int) async throws {
            var current: NSView = try ApprovalCardKeyTests.editor(in: self)
            window.makeFirstResponder(current)
            for _ in 0..<steps {
                window.selectKeyView(following: current)
                try await settle(turns: 2)
                // A text field works through the editor of its window.
                let responder = window.firstResponder
                let field = (responder as? NSTextView)?.delegate as? NSView
                guard let next = field ?? responder as? NSView else { return }
                current = next
            }
        }
    }

    /// Lets Tab reach the buttons, as "Keyboard navigation" in System
    /// Settings does, which a test cannot turn on for itself alone. Drawn
    /// here: a bordered button is one of AppKit on macOS 15, and Tab passes
    /// it by whatever SwiftUI says.
    private struct ReachableButtonStyle: PrimitiveButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onTapGesture(perform: configuration.trigger).focusable(interactions: .edit)
        }
    }

    private func open(asTheAppDrawsThem: Bool = false) throws -> Panel {
        let url = try #require(URL(string: "https://example.invalid"))
        let controller = AIPanelController(
            license: LicenseManager(client: LicenseClient(baseURL: url)), backendURL: url, store: try BerryStore(path: ":memory:")
        )
        controller.useOfflineAccount()
        // Otherwise the setting that another test turned on, or left on when
        // its process was stopped, would send `/report` to that model.
        controller.prefersOnDeviceModel = { false }
        controller.licenseStatus = { .active(plan: "pro", daysLeft: 30) }
        controller.loadSettings = { _ in nil }
        controller.saveSettings = { _, _ in }
        let connection = PagedConnection(columns: ["a"], rows: [], hold: { _ in })
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "keys"),
            connection: connection, capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "Keys", tunnel: nil, recordHistory: false
        )
        controller.bind(session: session, catalog: nil, objects: [], profileID: nil)
        controller.giveConsentAndEnable()
        try #require(controller.availability == .ready)
        let content = HStack(spacing: 0) {
            SQLEditorTextView(text: .constant("SELECT 1"), onCursorMove: { _ in }, onRunCurrent: { _ in }, onRunAll: {})
            AIPanelView(controller: controller, onUpgrade: {}).frame(width: 340)
        }
        let size = CGSize(width: 900, height: 560)
        let window = asTheAppDrawsThem
            ? WorkspacePanes.openWindow(content, size: size)
            : WorkspacePanes.openWindow(content.buttonStyle(ReachableButtonStyle()), size: size)
        return Panel(controller: controller, window: window)
    }

    enum Card: CaseIterable {
        case write, read, tool

        /// Shows the card and waits for the answer.
        @MainActor func ask(_ controller: AIPanelController) async -> Bool {
            switch self {
            case .write: await controller.requestApproval(sql: "DELETE FROM orders", danger: .confirm(.deleteWithoutWhere))
            case .read: await controller.requestApproval(sql: "SELECT 1", danger: .safe, readOnly: true)
            case .tool:
                await controller.requestMCPApproval(serverID: "files", toolName: "write", argumentsJSON: "{}", forcePrompt: true)
            }
        }
    }

    /// Shows a card, gives the keyboard away and presses Return. Nil when the
    /// card still asks after that.
    private func answer(of card: Card, in panel: Panel, focus: () async throws -> Void) async throws -> Bool? {
        let controller = panel.controller
        @MainActor func isAsking() -> Bool {
            if controller.pendingApproval != nil { return true }
            return controller.pendingMCPApproval != nil
        }
        let asking = Task { await card.ask(controller) }
        for _ in 0..<30_000 where !isAsking() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isAsking())
        try await panel.settle()
        try await focus()
        try await panel.settle()
        try WorkspacePanes.press("\r", code: 36, in: panel.window)
        try await panel.settle()
        guard isAsking() else { return await asking.value }
        controller.resolveApproval(false)
        controller.resolveMCPApproval(false)
        _ = await asking.value
        return nil
    }

    @Test(arguments: Card.allCases)
    func returnElsewhereInTheWindowApprovesNothing(card: Card) async throws {
        let panel = try open()
        defer { panel.window.close() }
        let window = panel.window
        let inEditor = try await answer(of: card, in: panel) { window.makeFirstResponder(try Self.editor(in: panel)) }
        #expect(inEditor == nil)
        let nowhere = try await answer(of: card, in: panel) { window.makeFirstResponder(nil) }
        #expect(nowhere == nil)
        let inChat = try await answer(of: card, in: panel) {
            panel.controller.draft = ""
            _ = try ViewSnapshot.editor(in: try #require(window.contentView))
        }
        #expect(inChat == nil)
    }

    /// Tab reaches the card first, then Deny, and then Run All Safe or Trust
    /// server. Run has a style of its own and stays out of reach here.
    ///
    /// The way ends where it began, at the SQL editor. On macOS 15 it goes
    /// from the card past its buttons to the chat field, so a second round
    /// would press Return on the card again and take that for Deny.
    @Test(arguments: Card.allCases)
    func returnDoesWhatTheCardOrItsButtonSays(card: Card) async throws {
        let panel = try open()
        defer { panel.window.close() }
        let expected = card == .write ? [true, false] : [true, false, true]
        var answers: [Bool] = [], trace: [String] = []
        for steps in 1...16 where answers.count < expected.count {
            let given = try await answer(of: card, in: panel) { try await panel.focus(stepsAfterEditor: steps) }
            if let given { answers.append(given) }
            trace.append("\(steps): \(panel.window.firstResponder.map { "\(type(of: $0))" } ?? "nil") \(given.map(String.init) ?? "-")")
            let start = try Self.editor(in: panel)
            if given == nil, panel.window.firstResponder === start { break }
        }
        if #available(macOS 26, *) {
            #expect(answers == expected, "\(trace)")
        } else {
            #expect(!answers.isEmpty && expected.starts(with: answers), "\(trace)")
        }
    }

    /// On macOS 15 the buttons are those of AppKit. With the keyboard on
    /// Deny, Return must not run the statement there either.
    @Test func returnOnDenyOfAppKitApprovesNothing() async throws {
        let panel = try open(asTheAppDrawsThem: true)
        defer { panel.window.close() }
        var deny: NSButton?
        let given = try await answer(of: .write, in: panel) {
            deny = Self.button(L("Deny"), in: panel.window.contentView)
            panel.window.makeFirstResponder(deny)
        }
        #expect(given != true)
        guard deny != nil else {
            // Says in the log of macOS 15 when this test had no button to press.
            if #unavailable(macOS 26) { withKnownIssue { Issue.record("Deny is no button of AppKit") } }
            return
        }
        // Space always works. Whether Return does is up to the system.
        withKnownIssue(isIntermittent: true) { #expect(given == false) }
    }

    private static func button(_ title: String, in view: NSView?) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for part in view?.subviews ?? [] {
            if let found = button(title, in: part) { return found }
        }
        return nil
    }

    /// The first report card would send its text to the AI service.
    @Test func returnElsewhereInTheWindowSendsNoReport() async throws {
        let panel = try open()
        defer { panel.window.close() }
        panel.controller.draft = "/report The grid is empty"
        await panel.controller.send(try #require(panel.controller.prepareSend()))
        try #require(panel.controller.pendingReportDraft != nil)
        try await panel.settle()
        for responder in [try Self.editor(in: panel), nil] {
            panel.window.makeFirstResponder(responder)
            try await panel.settle()
            let holder = panel.window.firstResponder.map { "\(type(of: $0))" } ?? "nothing"
            try WorkspacePanes.press("\r", code: 36, in: panel.window)
            try await panel.settle()
            // Of the two buttons, only the one that sends adds a message.
            let isSent = !panel.controller.transcript.isEmpty
            #expect(!isSent, "Sent by Return in \(holder)")
            #expect(panel.controller.pendingReportDraft != nil, "Closed by Return in \(holder)")
        }
    }

    private static func editor(in panel: Panel) throws -> NSTextView {
        try #require(PaneKeyboard.editor(in: panel.window)).textView
    }

    /// The controller reads the text itself: the caller only knows the level.
    @Test func theCardCountsTheStatementsOfItsText() async throws {
        let panel = try open()
        defer { panel.window.close() }
        let controller = panel.controller
        let asking = Task { await controller.requestApproval(sql: "SELECT 1;\nUPDATE t SET a = 1 WHERE id = 2", danger: .safe) }
        for _ in 0..<30_000 where controller.pendingApproval == nil { try await Task.sleep(for: .milliseconds(5)) }
        let card = try #require(controller.pendingApproval)
        #expect(card.statementCount == 2)
        #expect(card.warnedLevel == .confirm(.write))
        controller.resolveApproval(false)
        _ = await asking.value
    }

    /// Return on the card approves what a person has seen, not what is below
    /// the edge of the box.
    @Test func returnOnTheCardWaitsUntilALongTextWasSeen() async throws {
        let panel = try open()
        defer { panel.window.close() }
        let sql = (1...30).map { "DELETE FROM orders WHERE id = \($0);" }.joined(separator: "\n")
        let asking = Task { await panel.controller.requestApproval(sql: sql, danger: .confirm(.deleteBatch(count: 30))) }
        for _ in 0..<30_000 where panel.controller.pendingApproval == nil { try await Task.sleep(for: .milliseconds(5)) }
        try await panel.settle()
        // Tab reaches the card first.
        try await panel.focus(stepsAfterEditor: 1)
        try WorkspacePanes.press("\r", code: 36, in: panel.window)
        try await panel.settle()
        #expect(panel.controller.pendingApproval != nil)
        panel.controller.resolveApproval(false)
        #expect(await asking.value == false)
    }

    /// The next card is a new question, also with the text of the one before.
    @Test func returnAnswersASecondCardWithTheSameText() async throws {
        let panel = try open()
        defer { panel.window.close() }
        for _ in 0..<2 {
            let asking = Task { await panel.controller.requestApproval(sql: "UPDATE t SET a = 1 WHERE id = 2", danger: .safe) }
            for _ in 0..<30_000 where panel.controller.pendingApproval == nil { try await Task.sleep(for: .milliseconds(5)) }
            try await panel.settle()
            try await panel.focus(stepsAfterEditor: 1)
            try WorkspacePanes.press("\r", code: 36, in: panel.window)
            try await panel.settle()
            #expect(panel.controller.pendingApproval == nil)
            panel.controller.resolveApproval(false)
            #expect(await asking.value == true)
        }
    }

    enum PictureCard: String, CaseIterable {
        case read, write, drop, long, tool

        @MainActor func ask(_ controller: AIPanelController) async {
            switch self {
            case .read: _ = await controller.requestApproval(sql: "SELECT * FROM orders", danger: .safe, readOnly: true)
            case .write: _ = await controller.requestApproval(sql: "UPDATE orders SET status = 'paid' WHERE id = 42", danger: .safe)
            case .drop: _ = await controller.requestApproval(sql: "DROP TABLE orders", danger: .confirm(.dropObject))
            case .long:
                let rows = (1...28).map { "INSERT INTO order_items (order_id, product, quantity) VALUES (42, 'Product \($0)', \($0));" }
                let sql = (["SELECT count(*) FROM order_items;"] + rows + ["DELETE FROM order_items WHERE order_id = 41;"]).joined(separator: "\n")
                _ = await controller.requestApproval(sql: sql, danger: .confirm(.deleteData))
            case .tool:
                let arguments = #"{"path": "/reports/2026/december/orders.csv", "mode": "overwrite", "content": "id,status"}"#
                _ = await controller.requestMCPApproval(
                    serverID: "files", toolName: "write_file", argumentsJSON: arguments, forcePrompt: true
                )
            }
        }
    }

    private struct OnDeviceModel: LocalCompletionProvider {
        static func isAvailable() -> Bool { true }
        func stream(_ request: LocalRequest, runTool: @escaping LocalToolRunner) -> AsyncThrowingStream<LocalPiece, Error> {
            AsyncThrowingStream { $0.yield(.text("Three customers left in November.")); $0.finish() }
        }
    }

    /// Closed for this conversation, and there again in the next.
    @Test func theNoteAboutMessagesOfThisMacCanBeClosed() async throws {
        let panel = try open()
        defer { panel.window.close() }
        let controller = panel.controller
        controller.onDeviceModelAvailable = { true }
        controller.makeOnDeviceProvider = { OnDeviceModel() }
        for _ in 0..<2 {
            controller.prefersOnDeviceModel = { true }
            controller.draft = "Which customers left?"
            await controller.send(try #require(controller.prepareSend()))
            #expect(!controller.showsOnDeviceNote)
            controller.prefersOnDeviceModel = { false }
            #expect(controller.showsOnDeviceNote)
            controller.closeOnDeviceNote()
            #expect(!controller.showsOnDeviceNote)
            controller.aiSession?.startNewThread()
        }
    }

    /// The line above the composer after a turn on this Mac, with cloud AI
    /// chosen for the next.
    @Test(.enabled(if: ViewSnapshot.folder != nil), arguments: [CGFloat(340), 300])
    func pictureOfAConversationWithMessagesOfThisMac(width: CGFloat) async throws {
        let panel = try open()
        defer { panel.window.close() }
        let controller = panel.controller
        controller.onDeviceModelAvailable = { true }
        controller.makeOnDeviceProvider = { OnDeviceModel() }
        controller.prefersOnDeviceModel = { true }
        controller.draft = "Which customers left?"
        await controller.send(try #require(controller.prepareSend()))
        controller.prefersOnDeviceModel = { false }
        #expect(controller.holdsOnDeviceMessages)
        try await ViewSnapshot.write(
            "assistant-messages-of-this-mac-\(Int(width))", size: CGSize(width: width, height: 460),
            AIPanelView(controller: controller, onUpgrade: {})
        )
    }

    /// In the usual width of the panel and in its smallest.
    @Test(.enabled(if: ViewSnapshot.folder != nil), arguments: PictureCard.allCases, [CGFloat(340), 300])
    func pictures(card: PictureCard, width: CGFloat) async throws {
        let panel = try open()
        defer { panel.window.close() }
        let controller = panel.controller
        let asking = Task { await card.ask(controller) }
        for _ in 0..<30_000 where controller.pendingApproval == nil && controller.pendingMCPApproval == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await ViewSnapshot.write(
            "approval-card-\(card.rawValue)-\(Int(width))", size: CGSize(width: width, height: 460), prepare: { root in
                root.window?.selectNextKeyView(nil)
            }, AIPanelView(controller: controller, onUpgrade: {})
        )
        controller.resolveApproval(false)
        controller.resolveMCPApproval(false)
        await asking.value
    }
}
