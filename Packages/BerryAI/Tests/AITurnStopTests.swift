import Foundation
import Testing

@testable import BerryAI
@testable import BerryStore

/// A turn stopped by the user: over on screen at once, saved with what had
/// arrived, and unable to change anything afterwards, however late the calls
/// it was suspended in return.
@MainActor
@Suite("AI turn stop", .timeLimit(.minutes(2)))
struct AITurnStopTests {
    @Test func aStopEndsTheTurnAtOnceAndKeepsThePartialAnswer() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Two tab")]])
        transport.holdsStops = true
        defer { transport.releaseStops() }
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("how many tables?") }
        try #require(await eventually { session.transcript.last?.text == "Two tab" })

        let closed = session.stopTurn()

        // Nothing awaited since the stop, and the server has not answered.
        #expect(!session.isStreaming)
        #expect(session.transcript.last?.text == "Two tab")
        #expect(session.transcript.last?.isStopped == true)
        #expect(session.lastError == nil)
        #expect(transport.stops == [session.currentThreadID])
        await send.value
        #expect(try savedTexts(of: session, in: store) == ["how many tables?", "Two tab"])
        #expect(session.transcript.allSatisfy { $0.messageID != nil })

        try #require(await eventually { transport.closeStopped() })
        await closed?.value
        #expect(session.lastError == nil)
    }

    @Test func aStoppedAnswerIsStillMarkedAfterTheConversationIsReopened() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Two tab")], [.delta("Done."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "Two tab" })
        session.stopTurn()
        await send.value
        await session.send("second")
        let thread = try #require(session.currentThreadID)

        session.startNewThread()
        await session.openThread(thread)

        #expect(session.transcript.map(\.text) == ["first", "Two tab", "second", "Done."])
        #expect(session.transcript.map(\.isStopped) == [false, true, false, false])
        #expect(transport.requests.last?.context?.recentMessages.map(\.content) == ["first", "Two tab"])
    }

    @Test func severalStopsAreOne() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        let session = makeSession(transport)
        let log = StopLog(session)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Two" })

        session.stopTurn()
        session.stopTurn()
        send.cancel()
        await send.value

        #expect(transport.stops.count == 1)
        #expect(log.stops.count == 1)
    }

    @Test func aTurnWhoseAnswerIsCompleteIsLeftAlone() async throws {
        let transport = OpenStreamTransport([[.delta("Two."), .complete(totalTokens: 1)]])
        let session = makeSession(transport)
        await session.send("go")
        #expect(transport.openStreams == 1)

        #expect(session.stopTurn() == nil)

        #expect(transport.stops.isEmpty)
        #expect(session.transcript.last?.isStopped == false)
    }

    /// The command palette gives its turn up by cancelling the task that
    /// sent it.
    @Test func cancellingTheSenderStopsTheTurn() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Two" })

        send.cancel()
        await send.value

        #expect(transport.stops.count == 1)
        #expect(!session.isStreaming)
        #expect(session.transcript.last?.isStopped == true)
        #expect(session.lastError == nil)
    }

    @Test func aTurnTheServerStoppedIsNotAnError() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Two"), .turnCancelled]])
        let session = makeSession(transport, store: store)
        let log = StopLog(session)

        await session.send("go")

        #expect(session.lastError == nil)
        #expect(session.transcript.last?.isStopped == true)
        #expect(log.stops.count == 1)
        #expect(log.stops.first?.streamClosed != nil, "part of the turn is charged")
        #expect(try savedTexts(of: session, in: store) == ["go", "Two"])
    }

    // MARK: - Before anything was asked of the server

    @Test func aTurnStoppedBeforeItsFirstStepSendsNothing() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Never.")]])
        let session = makeSession(transport, store: store)
        let log = StopLog(session)
        let admission = session.admitSend("go")

        #expect(session.stopTurn() == nil)
        await session.run(admission)

        #expect(transport.requests.isEmpty)
        #expect(transport.stops.isEmpty)
        #expect(log.stops.first?.streamClosed == nil)
        #expect(try savedTexts(of: session, in: store) == ["go"])
        #expect(session.transcript.last?.isStopped == true)
    }

    /// The first turn of a conversation is stopped while its thread is being
    /// written, and the user starts another conversation.
    @Test func aStopWhileTheRequestIsPreparedSendsNothing() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Second answer."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: store)
        let hold = try await StoreHold.begin(store)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.currentThreadID != nil })

        session.stopTurn()
        #expect(!session.isStreaming)
        hold.end()
        await send.value
        let first = try threadID(of: session)
        session.startNewThread()
        await session.send("second")

        #expect(transport.requests.map(\.text) == ["second"])
        #expect(try threadID(of: session) != first)
        #expect(try store.activeAIMessages(threadID: first).map(\.content) == ["first"])
        #expect(try savedTexts(of: session, in: store) == ["second", "Second answer."])
    }

    // MARK: - Tools

    @Test func aRunningToolIsCutShortAndItsResultIsNotSent() async throws {
        let transport = OpenStreamTransport([[.toolCall(toolCall())]])
        let tool = WaitingTool()
        let session = makeSession(transport, executor: tool)
        let send = Task { await session.send("go") }
        try #require(await eventually { tool.isWaiting })
        #expect(session.runningTool == "run_sql")

        session.stopTurn()

        #expect(session.runningTool == nil)
        #expect(session.transcript.last?.workSteps.flatMap(\.actions).map(\.status) == [.stopped])
        tool.finish()
        await send.value
        #expect(transport.toolResults.isEmpty)
        #expect(session.lastError == nil)
        #expect(session.transcript.last?.workSteps.flatMap(\.actions).map(\.status) == [.stopped])
    }

    /// The tool returns when another conversation is on screen and its turn
    /// is running.
    @Test func aToolThatReturnsLateChangesNothingInTheNextTurn() async throws {
        let transport = OpenStreamTransport([[.toolCall(toolCall())], [.delta("Ne")]])
        let tool = WaitingTool()
        let session = makeSession(transport, executor: tool)
        let first = Task { await session.send("first") }
        try #require(await eventually { tool.isWaiting })
        session.stopTurn()
        await session.turnSaved()
        session.startNewThread()
        let second = Task { await session.send("second") }
        try #require(await eventually { session.transcript.last?.text == "Ne" })

        tool.finish()
        await first.value

        #expect(session.isStreaming)
        #expect(session.transcript.map(\.text) == ["second", "Ne"])
        transport.yield(.delta("w."))
        transport.yield(.complete(totalTokens: 1))
        await second.value
        #expect(session.transcript.map(\.text) == ["second", "New."])
        #expect(session.lastError == nil)
    }

    /// A tool that runs several statements asks its lease before each one.
    @Test func aStoppedTurnsLeaseStaysInvalidInTheNextTurn() async throws {
        let tool = WaitingTool()
        let host = LocalCapabilityHost(executor: tool)
        try host.beginLocalTurn(with: tool.toolSpecs)
        let running = Task { await host.execute(toolCall()) }
        try #require(await eventually { tool.isWaiting })
        #expect(tool.lease?.isValid == true)

        host.abandonTurn()
        try host.beginLocalTurn(with: tool.toolSpecs)

        #expect(tool.lease?.isValid == false)
        tool.finish()
        _ = await running.value
    }

    // MARK: - Queued messages

    @Test func queuedMessagesAreHandedBackInsteadOfSent() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        let session = makeSession(transport)
        let log = StopLog(session)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "Two" })
        await session.send("second")
        await session.send("third")
        #expect(session.queuedMessages.count == 2)

        session.stopTurn()
        await send.value

        #expect(log.stops.map(\.unsentMessages) == [["second", "third"]])
        #expect(session.queuedMessages.isEmpty)
        // A queued message sent after all leaves the queue at once, before
        // its request is made, but shows its bubble and a turn in progress.
        #expect(!session.isTurnInProgress)
        #expect(session.transcript.map(\.text) == ["first", "Two"])
        #expect(transport.requests.map(\.text) == ["first"])
    }

    /// The panel closes while the finished turn is being saved. The message
    /// behind it must not start a turn nobody sees.
    @Test func messagesQueuedBehindASaveAreHandedBackToo() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("One.")]])
        let session = makeSession(transport, store: store)
        let log = StopLog(session)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "One." })
        let hold = try await StoreHold.begin(store)
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { !session.isStreaming })
        await session.send("second")

        #expect(session.stopTurn() == nil)
        hold.end()
        await send.value

        #expect(log.stops.map(\.unsentMessages) == [["second"]])
        #expect(!session.isTurnInProgress)
        #expect(session.transcript.map(\.text) == ["first", "One."])
        #expect(transport.requests.map(\.text) == ["first"])
        #expect(session.transcript.last?.isStopped == false)
    }

    // MARK: - Questions

    @Test func aStoppedAnswerToAQuestionEndsTheQuestion() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.interactionRequired(question())], [.delta("On sta")]])
        let session = makeSession(transport, store: store)
        await session.send("go")
        let resolve = Task { await session.resolveClarification(.answer("staging")) }
        try #require(await eventually { session.transcript.last?.text == "On sta" })

        session.stopTurn()
        await resolve.value

        #expect(transport.stops.count == 1)
        #expect(!session.isInteractionPending)
        #expect(session.lastError == nil)
        #expect(session.controlDeliveryErrorLocalizationKey == nil)
        #expect(try savedTexts(of: session, in: store).suffix(2) == ["staging", "On sta"])
        #expect(try store.pendingAIInteraction(threadID: threadID(of: session)) == nil)
        #expect(session.canChangeThread)
    }

    /// The answer was not sent yet, and it can be given only once.
    @Test func aQuestionWhoseAnswerWasNotSentShowsAgain() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([
            [.interactionRequired(question())], [.delta("On staging."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, store: store)
        await session.send("go")
        let before = session.transcript.map(\.text)
        let hold = try await StoreHold.begin(store)
        let resolve = Task { await session.resolveClarification(.answer("staging")) }
        try #require(await eventually { session.isStreaming })

        session.stopTurn()
        hold.end()
        await resolve.value

        #expect(transport.requests.count == 1)
        #expect(session.pendingClarification != nil)
        #expect(!session.isInteractionResolving)
        #expect(session.transcript.map(\.text) == before)
        #expect(session.lastError == nil)

        await session.resolveClarification(.answer("staging"))
        #expect(session.transcript.last?.text == "On staging.")
        #expect(!session.isInteractionPending)
    }

    // MARK: - Turns without the server

    @Test func anOnDeviceTurnStopsWithoutARequest() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([])
        let session = makeSession(transport, store: store)
        let model = SlowModel()
        let log = StopLog(session)
        let send = Task { await session.sendLocal("go", provider: model) }
        try #require(await eventually { session.transcript.last?.text == "Two" })

        #expect(session.stopTurn() == nil)
        model.finish(with: " tables.")
        await send.value

        #expect(transport.stops.isEmpty)
        #expect(log.stops.first?.streamClosed == nil)
        #expect(session.transcript.last?.text == "Two")
        #expect(session.transcript.last?.isStopped == true)
        #expect(session.lastError == nil)
        let saved = try store.activeAIMessages(threadID: threadID(of: session))
        #expect(saved.map(\.content) == ["go", "Two"])
        #expect(saved.allSatisfy { $0.toolCalls == AIMessageRecord.onDeviceMarker }, "never sent for indexing")
    }

    @Test func anOnDeviceTurnStoppedBeforeItsFirstStepNeverAsksTheModel() async throws {
        let transport = OpenStreamTransport([])
        let session = makeSession(transport)
        let model = SlowModel()
        let admission = session.admitSendLocal("go", provider: model)

        session.stopTurn()
        await session.runLocal(admission)

        #expect(!model.wasAsked)
        #expect(session.transcript.last?.isStopped == true)
    }

    // MARK: - Quitting

    @Test func quittingStopsEveryRunningTurnAndWaitsForTheStreams() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        transport.holdsStops = true
        defer { transport.releaseStops() }
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Two" })

        // Stopping all of them would end the turns of tests running beside
        // this one.
        #expect(AISession.sessions.contains(session))
        let quit = Task { await AISession.stopRunningTurns(of: [session]) }
        try #require(await eventually { transport.stops.count == 1 })
        #expect(!session.isStreaming)
        try #require(await eventually { transport.closeStopped() })
        await quit.value
        await send.value
    }

    /// Closing the last window stops its turn and then quits the app, which
    /// must not end before the server was asked.
    @Test func quittingWaitsForATurnThatWasStoppedJustBefore() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        transport.holdsStops = true
        defer { transport.releaseStops() }
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Two" })
        session.stopTurn()
        await send.value

        var isClosed = false
        let quit = Task {
            await AISession.stopRunningTurns(of: [session])
            return isClosed
        }
        // Long enough for a quit that does not wait to be over.
        for _ in 0..<100 { await Task.yield() }
        isClosed = true
        try #require(await eventually { transport.closeStopped() })

        #expect(await quit.value)
    }

    // MARK: - Helpers

    private func makeStore() throws -> BerryStore { try BerryStore(path: ":memory:") }

    private func makeSession(
        _ transport: OpenStreamTransport, store: BerryStore? = nil, executor: (any AIToolExecutor)? = nil
    ) -> AISession {
        AISession(
            transport: transport, executor: executor ?? NoTools(), dialect: "postgres", schemaDigest: "d",
            store: store ?? (try! BerryStore(path: ":memory:"))
        )
    }

    private func threadID(of session: AISession) throws -> UUID {
        try #require(session.currentThreadID.flatMap(UUID.init(uuidString:)))
    }

    private func savedTexts(of session: AISession, in store: BerryStore) throws -> [String] {
        try store.activeAIMessages(threadID: threadID(of: session)).map(\.content)
    }

    private func question() -> AIInteraction {
        AIInteraction(
            id: "clarify-1", kind: .clarifyRequest, resumeToken: OpenStreamTransport.token,
            question: "Which database?", choices: ["staging", "production"]
        )
    }

    private func toolCall() -> AIToolCall {
        AIToolCall(
            id: "call-1", name: "run_sql", args: ["sql": "select 1"],
            dispatchNonce: "nonce", capabilitySetDigest: "digest"
        )
    }

    private struct NoTools: AIToolExecutor {
        func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
    }

    @MainActor
    private final class StopLog {
        private(set) var stops: [AIStoppedTurn] = []

        init(_ session: AISession) {
            session.onTurnStopped = { [weak self] in self?.stops.append($0) }
        }
    }

    /// Runs until the test ends it, whatever becomes of its task: a statement
    /// can take a while to be cancelled.
    @MainActor
    private final class WaitingTool: AIToolExecutor {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var lease: AIExecutionLease?

        var isWaiting: Bool { waiting != nil }
        var toolSpecs: [AIToolSpec] {
            [AIToolSpec(name: "run_sql", description: "", parametersJSON: #"{"type":"object"}"#)]
        }

        func execute(_ call: AIToolCall) async -> ToolOutcome {
            await withCheckedContinuation { waiting = $0 }
            return .ok("{}")
        }

        func execute(_ call: AIToolCall, lease: AIExecutionLease) async -> ToolOutcome {
            self.lease = lease
            return await execute(call)
        }

        func finish() {
            waiting?.resume()
            waiting = nil
        }
    }

    /// Answers with "Two" and then with whatever the test adds, even when
    /// nobody reads any more.
    private final class SlowModel: LocalCompletionProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var stream: AsyncThrowingStream<String, Error>.Continuation?

        var wasAsked: Bool { lock.withLock { stream != nil } }

        static func isAvailable() -> Bool { true }
        func complete(prompt: String) async throws -> String { "" }

        func stream(prompt: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { continuation in
                lock.withLock { stream = continuation }
                continuation.yield("Two")
            }
        }

        func finish(with text: String) {
            let stream = lock.withLock { self.stream }
            stream?.yield(text)
            stream?.finish()
        }
    }
}
