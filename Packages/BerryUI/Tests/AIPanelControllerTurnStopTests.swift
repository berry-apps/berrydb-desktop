import BerryAI
import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryLicense
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// Every way out of a running turn asks the server to stop it and closes its
/// stream. The panel talks to a server on this Mac over real connections, so
/// the order of the two is what a server would see.
@MainActor
@Suite("AI panel turn stop", .timeLimit(.minutes(5)))
struct AIPanelControllerTurnStopTests {
    enum WayOut: CaseIterable, Sendable {
        case stopButton, panelClosed, workspaceClosed, newChat, otherThread, deletedThread, otherConnection, turnedOff
    }

    @Test(arguments: WayOut.allCases)
    func everyWayOutOfARunningTurnStopsItOnTheServer(way: WayOut) async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let controller = setup.controller
        let session = try #require(controller.aiSession)
        let send = try await setup.startTurn("how many tables?")
        let thread = try #require(session.currentThreadID)

        switch way {
        case .stopButton: controller.stopTurn()
        case .turnedOff: controller.enabledForConnection = false
        case .panelClosed: controller.panelClosed()
        case .workspaceClosed: controller.workspaceClosed()
        case .newChat: await controller.newChat()
        case .otherThread: await controller.openThread(try await setup.savedThread())
        case .deletedThread: await controller.deleteThread(thread)
        case .otherConnection: controller.bind(
            session: try await setup.open(), catalog: nil, objects: [], profileID: nil
        )
        }

        #expect(!session.isStreaming)
        #expect(session.lastError == nil)
        try #require(await eventually { setup.server.entries.count == 3 })
        #expect(setup.server.entries == [
            .message(thread: thread),
            .cancel(
                path: "/v1/agent/threads/\(thread)/turns/\(LoopbackAIServer.turnID)/cancel",
                authorization: "Bearer test-token"
            ),
            .closed(thread: thread),
        ])
        await send.value
        switch way {
        case .stopButton, .panelClosed, .workspaceClosed, .turnedOff:
            #expect(controller.transcript.map(\.text) == ["how many tables?", "Two tab"])
            #expect(controller.transcript.last?.isStopped == true)
        case .otherThread:
            #expect(controller.transcript.map(\.text) == ["an older question"])
        case .newChat, .deletedThread:
            #expect(controller.transcript.isEmpty)
        case .otherConnection:
            #expect(controller.aiSession !== session)
        }
        #expect(controller.lastError == nil)
    }

    @Test func deletingAnotherConversationLeavesTheTurnRunning() async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let send = try await setup.startTurn("how many tables?")
        let other = try await setup.savedThread()

        await setup.controller.deleteThread(other)

        #expect(setup.controller.isStreaming)
        #expect(setup.server.entries.count == 1)
        #expect(try setup.store.aiThread(id: #require(UUID(uuidString: other))) == nil)
        setup.controller.stopTurn()
        await send.value
    }

    @Test func approvalsOfAStoppedTurnAreDeclined() async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let controller = setup.controller
        let send = try await setup.startTurn("clean up")
        let statement = Task { await controller.requestApproval(sql: "delete from t", danger: .safe) }
        let tool = Task { await controller.requestMCPApproval(serverID: "s", toolName: "t", argumentsJSON: "{}") }
        try #require(await eventually { controller.pendingApproval != nil && controller.pendingMCPApproval != nil })

        controller.stopTurn()

        #expect(controller.pendingApproval == nil)
        #expect(controller.pendingMCPApproval == nil)
        #expect(await !statement.value)
        #expect(await !tool.value)
        await send.value
    }

    @Test func queuedMessagesReturnToTheComposer() async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let controller = setup.controller
        let send = try await setup.startTurn("first")
        controller.draft = "second"
        let queued = try #require(controller.prepareSend())
        await controller.send(queued)
        #expect(controller.queuedMessages == ["second"])
        controller.draft = "half a thou"

        controller.stopTurn()
        await send.value

        #expect(controller.queuedMessages.isEmpty)
        #expect(controller.draft == "second\nhalf a thou")
        try #require(await eventually { setup.server.entries.count == 3 })
    }

    @Test func theBalanceIsReadAgainOnceAStoppedTurnIsBooked() async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let controller = setup.controller
        let booked = AsyncStream<Void>.makeStream()
        let log = Fetches()
        controller.turnBooked = { [server = setup.server] in
            log.closedBeforeBooking = server.entries.contains { if case .cancel = $0 { true } else { false } }
            for await _ in booked.stream { return }
        }
        let send = try await setup.startTurn("go")
        controller.stopTurn()
        await send.value
        try #require(await eventually { log.closedBeforeBooking != nil })
        #expect(log.closedBeforeBooking == true)

        controller.fetchBalance = { _, _ in
            log.count += 1
            return nil
        }
        booked.continuation.yield()
        try #require(await eventually { log.count == 1 })
    }

    /// The palette is dismissed while its question is being answered. The
    /// panel's own turn goes on.
    @Test func dismissingThePaletteStopsItsTurnOnly() async throws {
        let setup = try await Setup()
        defer { setup.server.stop() }
        let controller = setup.controller
        let send = try await setup.startTurn("how many tables?")
        let ask = Task { await controller.routeCommandPaletteQuery("show slow queries") }
        try #require(await eventually { setup.server.entries.count == 2 })
        guard case let .message(paletteThread) = setup.server.entries.last else {
            Issue.record("the palette's question did not reach the server")
            return
        }

        ask.cancel()
        _ = await ask.value

        try #require(await eventually { setup.server.entries.last == .closed(thread: paletteThread) })
        #expect(controller.isStreaming)
        controller.stopTurn()
        await send.value
    }

    // MARK: - Helpers

    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var fetches = 0
        private var closed: Bool?
        var count: Int {
            get { lock.withLock { fetches } }
            set { lock.withLock { fetches = newValue } }
        }
        var closedBeforeBooking: Bool? {
            get { lock.withLock { closed } }
            set { lock.withLock { closed = newValue } }
        }
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(240)
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    @MainActor
    private struct Setup {
        let server: LoopbackAIServer
        let store: BerryStore
        let controller: AIPanelController

        init() async throws {
            server = try await LoopbackAIServer.start()
            store = try BerryStore(path: ":memory:")
            controller = AIPanelController(
                license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
                backendURL: server.baseURL, store: store
            )
            controller.useOfflineAccount()
            controller.licenseStatus = { .trial(daysLeft: 5) }
            controller.onDeviceModelAvailable = { false }
            controller.turnBooked = {}
            controller.bind(session: try await open(), catalog: nil, objects: [], profileID: nil)
            controller.giveConsentAndEnable()
        }

        func open() async throws -> Session {
            DriverRegistry.register(SQLiteDriver.self)
            let path = NSTemporaryDirectory() + "berrydb-ai-stop-\(UUID().uuidString).sqlite"
            FileManager.default.createFile(atPath: path, contents: nil)
            return try await ConnectionManager().open(.sqlite(path: path))
        }

        /// Sends `text` and returns once the first words of its answer show.
        func startTurn(_ text: String) async throws -> Task<Void, Never> {
            controller.draft = text
            let prepared = try #require(controller.prepareSend())
            let send = Task { await controller.send(prepared) }
            let deadline = ContinuousClock.now + .seconds(240)
            while controller.transcript.last?.text != "Two tab", ContinuousClock.now < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            #expect(controller.transcript.last?.text == "Two tab")
            return send
        }

        /// A conversation from before, with one message.
        func savedThread() async throws -> String {
            let id = UUID()
            let session = try #require(controller.aiSession)
            try store.saveAIThread(AIThreadRecord(
                id: id, dialect: session.currentDialect, connectionKey: nil, createdAt: Date(), updatedAt: Date()
            ))
            _ = try await store.appendAITurnAsync(
                threadID: id,
                messages: [AIMessageRecord(
                    threadID: id, seq: 0, role: "user", content: "an older question", createdAt: Date()
                )],
                titleIfUntitled: "older", updatedAt: Date()
            )
            return id.uuidString
        }
    }
}
