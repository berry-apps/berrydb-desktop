import BerryCore
import Foundation
import Observation
import Testing

@testable import BerryAI
@testable import BerryStore

/// When a turn ends for the user, and what still happens behind it. The
/// gateway's root `message.complete` ends the turn; the stream may stay open
/// long after it, and saving the turn comes later still. Every test decides
/// itself when the stream closes and when the store may write, and asserts
/// the order of things, never how long they took.
@MainActor
// The limit turns a turn that never ends into a failure.
@Suite("AI turn end", .timeLimit(.minutes(5)))
struct AITurnEndTests {
    // MARK: - The answer is complete, the stream is not

    @Test func turnEndsWhileTransportStreamIsStillOpen() async throws {
        let transport = OpenStreamTransport([[.delta("Two tables."), .complete(totalTokens: 7)]])
        let session = makeSession(transport)
        let send = Task { await session.send("how many tables?") }

        try #require(await eventually { !session.transcript.isEmpty && !session.isStreaming })
        #expect(transport.openStreams == 1, "the turn ended, the stream did not")
        #expect(session.transcript.last?.text == "Two tables.")
        #expect(session.totalTokens == 7)
        #expect(session.lastError == nil)

        transport.close()
        await send.value
        #expect(session.transcript.map(\.text) == ["how many tables?", "Two tables."])
    }

    @Test func transportErrorAfterRootCompleteDoesNotFailTurn() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Done."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("go") }
        try #require(await eventually { !session.transcript.isEmpty && !session.isStreaming })

        transport.fail(URLError(.networkConnectionLost))
        await send.value

        try #require(await eventually { transport.openStreams == 0 })
        #expect(session.lastError == nil)
        #expect(!session.isWaitingForNetwork, "a finished turn must not be sent again")
        #expect(try savedTexts(of: session, in: store) == ["go", "Done."])
    }

    /// The same error before the answer is complete still fails the turn.
    @Test func transportErrorBeforeRootCompleteStillFailsTurn() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Half an ans")]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Half an ans" })
        #expect(session.isStreaming)

        transport.fail(AITransportError.badResponse(statusCode: 502, message: "upstream"))
        await send.value

        #expect(!session.isStreaming)
        #expect(session.lastError != nil)
        #expect(try savedTexts(of: session, in: store).isEmpty)
    }

    @Test func errorEventWithoutCompleteStillEndsTurn() async throws {
        let transport = OpenStreamTransport([[.error(code: "provider_error", message: "provider unavailable")]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError == "provider unavailable" })

        transport.close()
        await send.value

        #expect(!session.isStreaming)
        #expect(session.transcript.map(\.role) == [.user], "the empty answer of a failed turn is removed")
    }

    /// A turn that completes without text would otherwise end with nothing
    /// said to the user.
    ///
    /// Also when the model used its whole output limit on reasoning: there is
    /// no answer then that could have been cut.
    @Test(arguments: [false, true]) func aCompletedTurnWithoutTextSaysSo(isCut: Bool) async throws {
        let transport = OpenStreamTransport([[.complete(totalTokens: 3, isCut: isCut)]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError != nil && !session.isStreaming })
        #expect(session.lastError == AISession.emptyAnswerCode)
        transport.close()
        await send.value
        #expect(!session.isStreaming)
    }

    /// The sentence of the gateway is English, so the code is kept for the
    /// panel to translate.
    @Test func theGatewaysEmptyAnswerKeepsItsCode() async throws {
        let transport = OpenStreamTransport([[.error(code: "empty_answer", message: "The AI model ended without an answer.")]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError != nil })
        #expect(session.lastError == AISession.emptyAnswerCode)
        transport.close()
        await send.value
    }

    @Test func anAnswerCutAtItsLimitStaysAndSaysSo() async throws {
        let data = Data(#"{"usage":{"total_tokens":7},"finish":"max_tokens"}"#.utf8)
        let cut = try #require(AIEvent.decode(event: "message.complete", data: data))
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Three tab"), cut]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError != nil })
        #expect(session.lastError == AISession.answerCutCode)
        transport.close()
        await send.value
        #expect(session.transcript.last?.text == "Three tab")
        #expect(try savedTexts(of: session, in: store) == ["go", "Three tab"])
    }

    /// The gateway reports a sub-agent's refused question with an `error` on
    /// the root thread and lets the root agent go on, so an error alone does
    /// not say the turn is over.
    @Test func answerAfterAnErrorEventStillArrives() async throws {
        let transport = OpenStreamTransport([[.error(code: "interaction_rejected", message: "")]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError == "interaction_rejected" })
        #expect(session.isStreaming)

        transport.yield(.delta("Still here."))
        transport.yield(.complete(totalTokens: 1))

        try #require(await eventually { !session.isStreaming })
        #expect(session.transcript.last?.text == "Still here.")
        transport.close()
        await send.value
    }

    @Test func subagentMessageCompleteDoesNotEndRootTurn() async throws {
        let transport = OpenStreamTransport([[.delta("Asking a helper. ")]])
        let session = makeSession(transport)
        let send = Task { await session.send("go") }
        try #require(await eventually { transport.openStreams == 1 })

        transport.yield(.delta("helper"), childThread: "sub1")
        transport.yield(.complete(totalTokens: 5), childThread: "sub1")
        transport.yield(.delta("The answer."))
        try #require(await eventually { session.transcript.last?.text == "Asking a helper. The answer." })
        #expect(session.isStreaming)
        #expect(session.totalTokens == 0)

        transport.yield(.complete(totalTokens: 9))
        try #require(await eventually { !session.isStreaming })
        #expect(session.totalTokens == 9)
        transport.close()
        await send.value
    }

    // MARK: - Saving behind the turn

    /// The store is held, so a turn that waited for its save would still be
    /// streaming, and a read of the store on the main actor would block it.
    @Test func persistRunsAfterStreamingFlagClears() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Two tables.")]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("how many?") }
        try #require(await eventually { session.transcript.last?.text == "Two tables." })

        let hold = try await StoreHold.begin(store)
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { !session.isStreaming })
        #expect(session.transcript.allSatisfy { $0.messageID == nil }, "nothing is saved yet")

        hold.end()
        transport.close()
        await send.value
        #expect(session.transcript.allSatisfy { $0.messageID != nil })
        #expect(try savedTexts(of: session, in: store) == ["how many?", "Two tables."])
    }

    /// The next turn's context is read from the store, and its messages are
    /// chained onto the saved ones, so it starts only once they are there.
    @Test func nextSendWaitsForPersistOfPreviousTurn() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([
            [.delta("One.")], [.delta("Two."), .complete(totalTokens: 1)], [.delta("Three."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, store: store)
        let first = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "One." })

        let hold = try await StoreHold.begin(store)
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { !session.isStreaming })
        await session.send("second")
        #expect(session.queuedMessages == ["second"])
        #expect(transport.requests.map(\.text) == ["first"])

        hold.end()
        try #require(await eventually { session.transcript.last?.text == "Two." && !session.isStreaming })
        #expect(session.queuedMessages.isEmpty)
        #expect(transport.requests.map(\.text) == ["first", "second"])
        #expect(transport.requests.last?.context?.recentMessages.map(\.content) == ["first", "One."])

        let third = Task { await session.send("third") }
        try #require(await eventually { session.transcript.last?.text == "Three." })
        try #require(await eventually { session.transcript.allSatisfy { $0.messageID != nil } })
        transport.close()
        await first.value
        await third.value
        #expect(try savedTexts(of: session, in: store) == ["first", "One.", "second", "Two.", "third", "Three."])
        #expect(try savedSequence(of: session, in: store) == Array(0..<6))
    }

    /// Cancelling the task that sent the message must not cancel the save of
    /// an answer the user has already read.
    @Test func cancellingTheSenderWhileSavingLosesNothing() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Kept.")]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("keep this") }
        try #require(await eventually { session.transcript.last?.text == "Kept." })

        let hold = try await StoreHold.begin(store)
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { !session.isStreaming })
        send.cancel()
        hold.end()
        await send.value

        #expect(try savedTexts(of: session, in: store) == ["keep this", "Kept."])
    }

    /// Quitting waits for the save, and a session released right after its
    /// turn, as on a change of connection, still saves it.
    @Test func quittingAndReleasingTheSessionWaitForTheSave() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("Kept.")]])
        var session: AISession? = makeSession(transport, store: store)
        let thread = try await startThread(#require(session))
        try #require(await eventually { session?.transcript.last?.text == "Kept." })
        let hold = try await StoreHold.begin(store)
        // The task below keeps the hold and waits for what it holds back.
        defer { hold.end() }
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { session?.isFinishingTurn == true })

        session = nil
        let asked = Flag()
        let quit = Task {
            asked.isSet = true
            await AISession.waitForTurnSaves()
            return hold.isEnded
        }
        try #require(await eventually { asked.isSet })
        hold.end()
        #expect(await quit.value, "quitting went on before the store could write")

        #expect(try store.activeAIMessages(threadID: thread).map(\.content) == ["keep this", "Kept."])
    }

    /// The transcript must not be replaced or cut while the turn's rows are
    /// not there yet.
    @Test func theThreadCannotChangeWhileTheTurnIsSaved() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([[.delta("One.")]])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "One." })
        let hold = try await StoreHold.begin(store)
        transport.yield(.complete(totalTokens: 1))
        try #require(await eventually { !session.isStreaming })

        #expect(session.isTurnInProgress)
        #expect(!session.canChangeThread)
        #expect(session.prepareEdit(messageID: UUID(), newText: "other") == nil)

        hold.end()
        await send.value
        #expect(session.canChangeThread)
        let messageID = try #require(session.transcript.first?.messageID)
        #expect(session.siblingIDsByMessage[messageID] == [messageID])
    }

    // MARK: - The rest of the stream

    @Test func theEndOfACompletedStreamIsReportedOnce() async throws {
        let transport = OpenStreamTransport([[.complete(totalTokens: 1, sellMicros: 1_200)]])
        let session = makeSession(transport)
        let log = CompletionLog(session)
        await session.send("go")
        #expect(log.entries == ["completed 1200"])

        transport.close()
        try #require(await eventually { log.entries.count == 2 })
        #expect(log.entries == ["completed 1200", "ended true 1200"])
    }

    @Test func theNextTurnStopsReadingThePreviousStream() async throws {
        let transport = OpenStreamTransport([
            [.delta("One."), .complete(totalTokens: 1)], [.delta("Two."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport)
        let log = CompletionLog(session)
        await session.send("first")
        #expect(transport.openStreams == 1)

        await session.send("second")

        #expect(session.transcript.last?.text == "Two.")
        try #require(await eventually { log.entries.contains("ended false nil") })
        try #require(await eventually { transport.openStreams == 1 }, "only the second turn's stream is still read")
    }

    @Test func closingThePanelStopsReadingOnlyACompletedStream() async throws {
        let transport = OpenStreamTransport([[.delta("One.")]])
        let session = makeSession(transport)
        let log = CompletionLog(session)
        let send = Task { await session.send("first") }
        try #require(await eventually { session.transcript.last?.text == "One." })

        session.stopReadingCompletedStream()
        transport.yield(.delta(" More."))
        try #require(await eventually { session.transcript.last?.text == "One. More." })
        transport.yield(.complete(totalTokens: 1))
        await send.value
        session.stopReadingCompletedStream()

        try #require(await eventually { transport.openStreams == 0 })
        try #require(await eventually { log.entries == ["completed nil", "ended false nil"] })
    }

    @Test func aFailedTurnReportsNoCompletion() async throws {
        let transport = OpenStreamTransport([[.error(code: "provider_error", message: "")]])
        let session = makeSession(transport)
        let log = CompletionLog(session)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.lastError != nil })
        transport.close()
        await send.value
        #expect(log.entries.isEmpty)
    }

    // MARK: - Interactions

    @Test func earlyTurnEndStillPublishesSuspendedInteraction() async throws {
        let draft = "The export stops at row 1,000."
        let transport = OpenStreamTransport([[
            .interactionRequired(reportInteraction(draft)), .reportDraft(preview(of: draft)), .complete(totalTokens: 1),
        ]])
        let session = makeSession(transport)
        let send = Task { await session.send("report it") }

        try #require(await eventually { session.pendingReport != nil })
        #expect(!session.isStreaming)
        #expect(session.pendingReport?.description == draft)
        #expect(session.lastError == nil, "the draft waits for the user, no answer is missing")
        transport.close()
        await send.value
        #expect(session.pendingReport?.description == draft)
    }

    /// The preview that proves the draft's text follows the interaction on
    /// the same stream. Nothing may end the turn before it was read, a
    /// `message.complete` in between included.
    @Test func reportDraftInteractionStillReadsTrailingPreview() async throws {
        let transport = OpenStreamTransport([[
            .interactionRequired(reportInteraction("The export stops.")), .complete(totalTokens: 1),
        ]])
        let session = makeSession(transport)
        let send = Task { await session.send("report it") }
        try #require(await eventually { session.totalTokens == 1 })
        #expect(session.isStreaming)
        #expect(session.pendingReport == nil)

        transport.yield(.reportDraft(preview(of: "another text")))
        await send.value

        #expect(session.pendingReport == nil)
        #expect(session.lastError == "report_draft_digest_mismatch")
    }

    @Test func earlyTurnEndStillRequiresResumeReceipt() async throws {
        let transport = OpenStreamTransport([
            [.interactionRequired(question())], [.delta("Unproven."), .complete(totalTokens: 1)],
        ])
        transport.sendsReceipts = false
        let session = makeSession(transport)
        await session.send("go")
        #expect(session.pendingClarification != nil)

        await session.resolveClarification(.answer("staging"))

        #expect(!session.isStreaming)
        #expect(!session.transcript.contains { $0.text == "Unproven." })
        #expect(session.controlDeliveryErrorLocalizationKey != nil || session.lastError != nil)
    }

    @Test func resumedTurnEndsWhileTransportStreamIsStillOpen() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([
            [.interactionRequired(question())], [.delta("On staging."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, store: store)
        await session.send("go")

        let resolve = Task { await session.resolveClarification(.answer("staging")) }
        try #require(await eventually { session.transcript.last?.text == "On staging." && !session.isStreaming })
        try #require(await eventually { !session.isInteractionPending })
        #expect(transport.openStreams == 1)

        transport.close()
        await resolve.value
        #expect(try savedTexts(of: session, in: store).suffix(2) == ["staging", "On staging."])
        #expect(try pendingInteractionCount(of: session, in: store) == 0)
    }

    /// The question shows as soon as the turn is over, while the turn is
    /// still being saved. An answer given that fast is not refused, and waits
    /// for the save, since its context is read from the store.
    @Test func anAnswerGivenWhileTheQuestionIsBeingSavedWaitsForTheSave() async throws {
        let store = try makeStore()
        let transport = OpenStreamTransport([
            [.delta("Checking.")], [.delta("On staging."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, store: store)
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Checking." })
        // The question is stored just before it shows and the turn just
        // after, so the store can only be held at the moment it shows.
        let hold = StoreHold()
        withObservationTracking { _ = session.pendingClarification } onChange: { hold.take(store) }
        transport.yield(.interactionRequired(question()))
        try #require(await eventually { session.pendingClarification != nil })
        #expect(session.isFinishingTurn)

        let resolve = Task { await session.resolveClarification(.answer("staging")) }
        try #require(await eventually { session.isInteractionResolving })
        #expect(!session.isStreaming, "the resumed turn starts only once the question's turn is saved")
        hold.end()
        await resolve.value
        await send.value

        #expect(transport.requests.map(\.text) == ["go", "staging"])
        #expect(transport.requests.last?.context?.recentMessages.map(\.content) == ["go"])

        #expect(session.lastError == nil)
        #expect(session.controlDeliveryErrorLocalizationKey == nil)
        #expect(session.transcript.last?.text == "On staging.")
        #expect(try savedSequence(of: session, in: store) == Array(0..<4))
    }

    // MARK: - Helpers

    private func makeStore() throws -> BerryStore { try BerryStore(path: ":memory:") }

    private func makeSession(_ transport: OpenStreamTransport, store: BerryStore? = nil) -> AISession {
        AISession(
            transport: transport, executor: NoToolExecutor(), dialect: "postgres", schemaDigest: "d",
            store: store ?? (try! BerryStore(path: ":memory:"))
        )
    }

    /// Sends in a task that keeps the session, and returns its thread.
    private func startThread(_ session: AISession) async throws -> UUID {
        Task { await session.send("keep this") }
        try #require(await eventually { !session.transcript.isEmpty && session.currentThreadID != nil })
        return try threadID(of: session)
    }

    private func threadID(of session: AISession) throws -> UUID {
        try #require(session.currentThreadID.flatMap(UUID.init(uuidString:)))
    }

    private func savedTexts(of session: AISession, in store: BerryStore) throws -> [String] {
        try store.activeAIMessages(threadID: threadID(of: session)).map(\.content)
    }

    private func savedSequence(of session: AISession, in store: BerryStore) throws -> [Int] {
        try store.activeAIMessages(threadID: threadID(of: session)).map(\.seq)
    }

    private func pendingInteractionCount(of session: AISession, in store: BerryStore) throws -> Int {
        try store.pendingAIInteraction(threadID: threadID(of: session)) == nil ? 0 : 1
    }

    private func question() -> AIInteraction {
        AIInteraction(
            id: "clarify-1", kind: .clarifyRequest, resumeToken: OpenStreamTransport.token,
            question: "Which database?", choices: ["staging", "production"]
        )
    }

    private func reportInteraction(_ draft: String) -> AIInteraction {
        AIInteraction(id: "report-1", kind: .reportDraftReady, resumeToken: OpenStreamTransport.token, draft: draft)
    }

    private func preview(of draft: String) -> AIReportDraftPreview {
        AIReportDraftPreview(
            callID: "report-1", draftDigest: AIRequestIntegrity.contentDigest(draft), category: nil, severity: nil,
            policyVersion: "1", registryVersion: "test", schemaVersion: "test"
        )
    }
}

/// Waits until `condition` holds, for as long as a loaded machine may need.
/// Use it with `#require`: a test that goes on after a failed wait can wait
/// for ever for a turn that never got its events, and a time limit does not
/// end that.
@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(240)
    while !condition() {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return true
}

/// What the session reported about its completed turns, in order.
@MainActor
private final class CompletionLog {
    private(set) var entries: [String] = []

    init(_ session: AISession) {
        session.onAnswerCompleted = { [weak self] price in
            self?.entries.append("completed \(price.map(String.init) ?? "nil")")
        }
        session.onCompletedStreamEnded = { [weak self] reachedEnd, price in
            self?.entries.append("ended \(reachedEnd) \(price.map(String.init) ?? "nil")")
        }
    }
}

@MainActor
private final class Flag {
    var isSet = false
}

private struct NoToolExecutor: AIToolExecutor {
    var toolSpecs: [AIToolSpec] { [] }
    func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
}

/// Keeps the store's one connection busy, so every other use of the store
/// waits until `end`, or until a test that failed lets go of it.
final class StoreHold: @unchecked Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var ended = false

    var isEnded: Bool { lock.withLock { ended } }

    deinit { release.signal() }

    static func begin(_ store: BerryStore) async throws -> StoreHold {
        let hold = StoreHold()
        await withCheckedContinuation { (entered: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread { [release = hold.release] in
                try? store.write { _ in
                    entered.resume()
                    release.wait()
                }
            }
        }
        return hold
    }

    /// Holds the store from a place that cannot suspend: blocks the caller
    /// until the store is held.
    func take(_ store: BerryStore) {
        let entered = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [release] in
            try? store.write { _ in
                entered.signal()
                release.wait()
            }
        }
        entered.wait()
    }

    func end() {
        lock.withLock { ended = true }
        release.signal()
    }
}

/// A gateway whose streams stay open until the test closes them. Request N
/// answers with the N-th script; more events can follow by hand.
final class OpenStreamTransport: AITransport, @unchecked Sendable {
    static let token = "AbCdEf0123456789AbCdEf0123456789"

    struct Request {
        let threadID: String
        let text: String
        let tools: [AIToolSpec]
        let capabilities: AICapabilityAdvertisement?
        let context: AITurnContext?
        let resume: AIInteractionResume?
    }

    private let lock = NSLock()
    private var scripts: [[AIEvent]]
    private var _requests: [Request] = []
    private var streams: [AsyncThrowingStream<AIStreamEvent, Error>.Continuation] = []
    private var ended = 0
    private var _stops: [String] = []
    private var closings: [CheckedContinuation<Void, Never>] = []
    private var _toolResults: [String] = []
    private var _toolAnswers: [String] = []
    private var _otherTexts: [String] = []
    /// Whether a stopped stream stays open until `closeStopped`, like one
    /// whose server has not answered the cancel request yet.
    var holdsStops = false
    /// Whether a resumed request starts with the receipt that proves the
    /// gateway accepted it.
    var sendsReceipts = true

    init(_ scripts: [[AIEvent]]) { self.scripts = scripts }

    var requests: [Request] { lock.withLock { _requests } }
    /// The threads whose turn the session asked to stop, in order.
    var stops: [String] { lock.withLock { _stops } }
    var toolResults: [String] { lock.withLock { _toolResults } }
    /// What the tools answered, status and JSON.
    var toolAnswers: [String] { lock.withLock { _toolAnswers } }
    /// The texts sent to be embedded or summarized.
    var otherTexts: [String] { lock.withLock { _otherTexts } }
    /// Streams neither closed by the test nor given up by the session.
    var openStreams: Int { lock.withLock { streams.count - ended } }

    func yield(_ event: AIEvent, childThread: String? = nil) {
        let (stream, root) = lock.withLock { (streams.last, _requests.last?.threadID ?? "") }
        let thread = childThread.map { "\(root)-\($0)" } ?? root
        stream?.yield(AIStreamEvent(threadID: thread, event: addressed(event, to: root)))
    }

    func close() { lock.withLock { streams.last }?.finish() }
    func fail(_ error: Error) { lock.withLock { streams.last }?.finish(throwing: error) }

    func postMessage(
        threadID: String, text: String, tools: [AIToolSpec], capabilities: AICapabilityAdvertisement?,
        context: AITurnContext?, dialect: String, resume: AIInteractionResume?
    ) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.ended += 1 } }
            let script = lock.withLock { () -> [AIEvent] in
                _requests.append(Request(
                    threadID: threadID, text: text, tools: tools, capabilities: capabilities, context: context, resume: resume
                ))
                streams.append(continuation)
                return scripts.isEmpty ? [] : scripts.removeFirst()
            }
            if let resume, sendsReceipts {
                continuation.yield(AIStreamEvent(threadID: threadID, event: .interactionReceipt(AIInteractionReceipt(
                    receiptID: "receipt", clientRequestID: resume.clientRequestID, requestDigest: resume.requestDigest,
                    duplicate: false, threadID: threadID
                ))))
            }
            for event in script {
                continuation.yield(AIStreamEvent(threadID: threadID, event: addressed(event, to: threadID)))
            }
        }
    }

    /// The gateway names the root thread in an interaction, which a script
    /// cannot know beforehand.
    private func addressed(_ event: AIEvent, to root: String) -> AIEvent {
        guard case let .interactionRequired(value) = event else { return event }
        return .interactionRequired(AIInteraction(
            id: value.id, kind: value.kind, resumeToken: value.resumeToken, threadID: root, originThreadID: root,
            parentThreadID: root, registryVersion: "test", toolVersion: "test", schemaVersion: "test",
            question: value.question, choices: value.choices, draft: value.draft
        ))
    }

    func postMessage(threadID: String, text: String, tools: [AIToolSpec]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        postMessage(
            threadID: threadID, text: text, tools: tools, capabilities: nil, context: nil, dialect: "", resume: nil
        )
    }

    func createThread(dialect: String, schemaDigest: String) async throws -> String { "unused" }
    func postToolResult(
        threadID: String, callID: String, dispatchNonce: String, capabilitySetDigest: String, status: String,
        resultJSON: String?
    ) async throws {
        lock.withLock {
            _toolResults.append(callID)
            _toolAnswers.append("\(status) \(resultJSON ?? "")")
        }
    }

    func embed(text: String) async -> [Float] {
        lock.withLock { _otherTexts.append(text) }
        return []
    }

    func summarize(previous: String, messages: [AIContextMessage]) async -> String {
        lock.withLock { _otherTexts += messages.map(\.content) }
        return ""
    }

    func stopTurn(threadID: String) -> Task<Void, Never>? {
        lock.withLock { _stops.append(threadID) }
        guard holdsStops else { return Task {} }
        return Task { [self] in
            await withCheckedContinuation { closing in
                let isHeld = lock.withLock {
                    if holdsStops { closings.append(closing) }
                    return holdsStops
                }
                if !isHeld { closing.resume() }
            }
        }
    }

    /// For the end of a test, passed or not: quitting waits for the stopped
    /// streams of every session, those of other tests included.
    func releaseStops() {
        lock.withLock { holdsStops = false }
        _ = closeStopped()
    }

    /// Returns false when no stop is waiting yet.
    func closeStopped() -> Bool {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { closings = [] }
            return closings
        }
        waiting.forEach { $0.resume() }
        return !waiting.isEmpty
    }

    func rankSkills(skills: [SkillRankInput], query: String) async -> [String] { [] }
}
