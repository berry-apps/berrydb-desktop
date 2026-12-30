import Foundation
import Testing

@testable import BerryAI
@testable import BerryStore

/// What a turn runs is noted with its answer, is there again when the
/// conversation is opened, and is sent nowhere.
@MainActor
@Suite("What was read for an answer, in a turn", .timeLimit(.minutes(5)))
struct AnswerReadsSessionTests {
    private let store = try! BerryStore(path: ":memory:")

    // MARK: - Turns of the service

    @Test func theCallsOfAnAnswerAreThereWhenItIsReopened() async throws {
        let artifact = UUID()
        let tools = Tools([
            Self.rows(2, #","artifact_id":"\#(artifact.uuidString)","artifact_version":4"#), .failed("no such table: private_name"),
        ])
        let transport = OpenStreamTransport([[
            .toolCall(Self.call("SELECT id FROM orders")), .toolCall(Self.call("SELECT id FROM missing")), .delta("Two."),
            .complete(totalTokens: 1),
        ]])
        let session = makeSession(transport, tools)
        await session.send("how many?")

        let reads = try #require(session.transcript.last?.work.reads)
        #expect(reads.calls.map(\.text) == ["SELECT id FROM orders", "SELECT id FROM missing"])
        #expect(reads.calls.map(\.outcome) == [.done, .failed])
        #expect(reads.calls.map(\.rows) == [2, nil])
        #expect(reads.calls.first?.artifactID == artifact && reads.calls.first?.artifactVersion == 4)
        #expect(!reads.hasUnlistedCalls && !reads.continuesEarlier)
        // The rows on screen show the same.
        let shown = session.transcript.last?.workSteps.flatMap(\.actions).flatMap(\.calls)
        #expect(shown == reads.calls)
        // The number of rows is not said a second time.
        #expect(session.transcript.last?.workSteps.flatMap(\.actions).first?.outputs == ["columns: 1 item(s)"])

        let reopened = try await reopen(session)
        #expect(reopened.map(\.text) == ["how many?", "Two."])
        #expect(reopened.map(\.work.reads) == [nil, reads])
    }

    @Test func theNumberOfASampleIsSaidOnce() async throws {
        let sample = ToolOutcome.ok(#"{"executed":true,"result_count":1,"sample":[{"document":"x"}]}"#)
        let transport = OpenStreamTransport([[.toolCall(Self.call("{}")), .delta("One."), .complete(totalTokens: 1)]])
        let session = makeSession(transport, Tools([sample]))
        await session.send("go")
        let action = try #require(session.transcript.last?.workSteps.flatMap(\.actions).first)
        #expect(action.calls.map(\.rows) == [1])
        #expect(!action.outputs.contains { $0.hasPrefix("sample:") })
        #expect(action.outputs.contains("result_count: 1"))
    }

    @Test func aRowTellsWhetherItHasTheWholeStatement() async throws {
        let short = "SELECT 1", long = "SELECT '" + String(repeating: "x", count: 40_000) + "'"
        let transport = OpenStreamTransport([[
            .toolCall(Self.call(short)), .toolCall(Self.call(long)), .delta("Done."), .complete(totalTokens: 1),
        ]])
        let session = makeSession(transport, Tools([Self.rows(1), Self.rows(1)]))
        await session.send("go")
        let actions = try #require(session.transcript.last).workSteps.flatMap(\.actions)
        #expect(actions.map(\.isPayloadCut) == [false, true])
        let start = try #require(actions.last?.payload)
        #expect(actions.first?.payload == short && start.count == 32 * 1_024 && long.hasPrefix(start))
    }

    @Test func anAnswerWithoutACallHasAnEmptyList() async throws {
        let session = makeSession(OpenStreamTransport([[.delta("Hello."), .complete(totalTokens: 1)]]))
        await session.send("hi")
        #expect(session.transcript.last?.work.reads == AnswerReads())
        let reopened = try await reopen(session).last
        #expect(reopened?.work.reads == AnswerReads())
    }

    @Test func aStatementThatWasStoppedIsListed() async throws {
        let tools = Tools([Self.rows(1)], waitsAt: 2)
        let transport = OpenStreamTransport([[
            .toolCall(Self.call("SELECT 1")), .delta("So far"), .toolCall(Self.call("SELECT 2")),
        ]])
        let session = makeSession(transport, tools)
        let send = Task { await session.send("go") }
        try #require(await eventually { tools.isWaiting })

        session.stopTurn()

        let reads = try #require(session.transcript.last?.work.reads)
        #expect(reads.calls.map(\.outcome) == [.done, .stopped])
        #expect(reads.calls.last?.text == "SELECT 2")
        #expect(session.transcript.last?.workSteps.flatMap(\.actions).last?.calls.map(\.outcome) == [.stopped])
        tools.finish()
        await send.value
        #expect(session.transcript.last?.work.reads == reads)
        let reopened = try await reopen(session)
        #expect(reopened.last?.text == "So far" && reopened.last?.work.reads == reads)
    }

    @Test func theCallsOfAnotherAgentAreOnlyMentioned() async throws {
        let transport = OpenStreamTransport([[.delta("Asking.")]])
        let session = makeSession(transport, Tools([Self.rows(1)]))
        let send = Task { await session.send("go") }
        try #require(await eventually { session.transcript.last?.text == "Asking." })
        transport.yield(.toolCall(Self.call("SELECT 1")), childThread: "sub1")
        transport.yield(.complete(totalTokens: 1))
        await send.value

        let reopened = try await reopen(session).last
        let reads = try #require(reopened?.work.reads)
        #expect(reads.calls.isEmpty && reads.hasUnlistedCalls)
    }

    @Test(arguments: [false, true])
    func anAnswerAfterAQuestionSaysThatItGoesOn(readsMore: Bool) async throws {
        let more: [AIEvent] = readsMore ? [.toolCall(Self.call("SELECT 2"))] : []
        let transport = OpenStreamTransport([
            [.toolCall(Self.call("SELECT 1")), .interactionRequired(Self.question)],
            more + [.delta("On staging."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, Tools([Self.rows(1), Self.rows(1)]))
        await session.send("go")
        await session.resolveClarification(.answer("staging"))

        let reads = try #require(session.transcript.last?.work.reads)
        #expect(session.transcript.last?.text == "On staging.")
        #expect(reads.continuesEarlier && reads.calls.map(\.text) == (readsMore ? ["SELECT 2"] : []))
        let earlier = session.transcript.compactMap(\.work.reads).first
        #expect(earlier?.calls.map(\.text) == ["SELECT 1"] && earlier?.continuesEarlier == false)
        let reopened = try await reopen(session).last
        #expect(reopened?.work.reads == reads)
    }

    /// Nothing is listed with the question then.
    @Test func aQuestionAskedAtOnceIsNotPointedBackTo() async throws {
        let transport = OpenStreamTransport([
            [.interactionRequired(Self.question)], [.delta("On staging."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport)
        await session.send("go")
        await session.resolveClarification(.answer("staging"))

        let texts = ["go", "Which database?", "staging", "On staging."]
        let reads = [nil, AnswerReads(isNoAnswer: true), nil, AnswerReads()]
        #expect(session.transcript.map(\.text) == texts)
        #expect(session.transcript.map(\.work.reads) == reads)
        let reopened = try await reopen(session)
        #expect(reopened.map(\.text) == texts)
        #expect(reopened.map(\.work.reads) == reads)
    }

    @Test func theTextsAboutAReportAreNoAnswers() async throws {
        let draft = "The list stays empty."
        let transport = OpenStreamTransport([
            [
                .delta("A draft."),
                .interactionRequired(AIInteraction(
                    id: "report-1", kind: .reportDraftReady, resumeToken: OpenStreamTransport.token, draft: draft
                )),
                .reportDraft(AIReportDraftPreview(
                    callID: "report-1", draftDigest: AIRequestIntegrity.contentDigest(draft), category: nil, severity: nil,
                    policyVersion: "1", registryVersion: "test", schemaVersion: "test"
                )),
                .complete(totalTokens: 1),
            ],
            [.delta("Not sent."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport)
        await session.send("report it")
        await session.resolveReport(confirmed: false, attachContext: false)

        let answers = session.transcript.filter { $0.role == .assistant }
        #expect(answers.map(\.text) == ["A draft.", "Not sent."])
        #expect(answers.map { $0.work.reads?.isNoAnswer } == [true, true])
    }

    // MARK: - Turns of this Mac

    @Test func anAnswerOfThisMacListsEachRunOnce() async throws {
        let statement = #"{"sql":"SELECT id FROM orders"}"#
        let model = ScriptedLocalModel([.call("run_sql", statement), .call("run_sql", statement), .text("Two.")])
        let tools = Tools([Self.rows(2)])
        let session = makeSession(OpenStreamTransport([]), tools)
        await session.sendLocal("how many?", provider: model)

        #expect(tools.calls.count == 1 && model.results.count == 2)
        let reads = try #require(session.transcript.last?.work.reads)
        #expect(reads.calls.map(\.rows) == [2] && reads.calls.map(\.text) == ["SELECT id FROM orders"])
        let reopened = try await reopen(session).last
        #expect(reopened?.work.reads == reads)
    }

    /// The model gets the first 2,000 characters.
    @Test func ofALongResultThisMacReadsAPart() async throws {
        let long = Self.rows(600), short = Self.rows(3)
        let length = try #require(long.resultJSON?.count)
        try #require(length > LocalAgentLoop.maxToolResultChars)
        let model = ScriptedLocalModel([
            .call("run_sql", #"{"sql":"SELECT id FROM orders"}"#), .call("run_sql", #"{"sql":"SELECT id FROM items"}"#), .text("Many."),
        ])
        let session = makeSession(OpenStreamTransport([]), Tools([long, short]))
        await session.sendLocal("how many?", provider: model)

        let reads = try #require(session.transcript.last?.work.reads)
        #expect(reads.calls.map(\.isPart) == [true, false])
        #expect(reads.calls.map(\.rows) == [nil, 3])
        #expect(model.results.first?.contains("truncated") == true)
    }

    @Test func aStatementOfThisMacThatWasStoppedIsListed() async throws {
        let model = ScriptedLocalModel([.note("Looking."), .call("run_sql", #"{"sql":"SELECT 1"}"#), .text("One.")])
        let tools = Tools([Self.rows(1)], waitsAt: 1)
        let session = makeSession(OpenStreamTransport([]), tools)
        let send = Task { await session.sendLocal("go", provider: model) }
        try #require(await eventually { tools.isWaiting })
        session.stopTurn()
        tools.finish()
        await send.value
        #expect(session.transcript.last?.work.reads?.calls.map(\.outcome) == [.stopped])
    }

    // MARK: - Answers of an earlier version

    @Test func anAnswerOfAnEarlierVersionSaysNothing() async throws {
        let thread = try await fill(1, reads: nil)
        let session = makeSession(OpenStreamTransport([]))
        await session.openThread(thread.uuidString)
        #expect(session.transcript.map(\.text) == ["question 0", "answer 0"])
        #expect(session.transcript.last?.work.reads == nil)
    }

    @Test func whatACallDidIsKept() async throws {
        var plan = ToolOutcome.ok(#"{"plan":[]}"#)
        plan.planRanStatement = true
        var reads = AnswerReads()
        reads.add("run_sql", Self.rows(1), text: "DELETE FROM orders RETURNING id", began: Date(), driver: .postgres)
        reads.add("run_sql", Self.rows(1), text: "SELECT 1", began: Date(), driver: .postgres)
        reads.add("explain_query", plan, text: nil, began: Date(), driver: .postgres)
        let kept = try await reopened(reads.encoded())
        #expect(kept == reads)
        #expect(kept.calls.map(\.changedData) == [true, false, nil])
        #expect(kept.calls.map(\.planRanStatement) == [nil, nil, true])
    }

    /// Nothing is known then, which is not the same as no.
    @Test func aRecordThatDoesNotTellWhatACallDidIsRead() async throws {
        var plan = ToolOutcome.ok(#"{"plan":[]}"#)
        plan.planRanStatement = false
        var reads = AnswerReads()
        reads.add("run_sql", Self.rows(1), text: "SELECT 1", began: Date(), driver: .postgres)
        reads.add("explain_query", plan, text: nil, began: Date(), driver: .postgres)
        let encoded = try #require(reads.encoded())
        var record = try #require(try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        var calls = try #require(record["calls"] as? [[String: Any]])
        let known = calls.map { [$0["changedData"] as? Bool, $0["planRanStatement"] as? Bool] }
        #expect(known == [[false, nil], [nil, false]])
        for index in calls.indices {
            calls[index]["changedData"] = nil
            calls[index]["planRanStatement"] = nil
        }
        record["calls"] = calls
        let kept = try await reopened(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
        #expect(kept.calls.map(\.tool) == ["run_sql", "explain_query"] && kept.calls.map(\.rows) == [1, nil])
        #expect(kept.calls.map(\.changedData) == [nil, nil])
        #expect(kept.calls.map(\.planRanStatement) == [nil, nil])
    }

    // MARK: - What is sent

    /// The service refuses fields and tools that it does not know.
    @Test func whatIsSentStaysTheSame() async throws {
        let outcomes = [Self.rows(2), .failed("no such table"), .denied]
        let transport = OpenStreamTransport([
            [
                .toolCall(Self.call("SELECT id FROM orders")), .toolCall(Self.call("SELECT id FROM missing")),
                .toolCall(Self.call("DROP TABLE orders")), .delta("Two."), .complete(totalTokens: 1),
            ],
            [.delta("Yes."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, Tools(outcomes))
        await session.send("how many?")
        await session.send("sure?")

        #expect(transport.toolAnswers == outcomes.map { "\($0.status) \($0.resultJSON ?? "")" })
        #expect(transport.requests.map(\.text) == ["how many?", "sure?"])
        #expect(transport.requests.map { $0.tools.map(\.name) } == [["run_sql"], ["run_sql"]])
        let context = try #require(transport.requests.last?.context)
        #expect(context == AITurnContext(summary: "", recentMessages: [
            AIContextMessage(role: "user", content: "how many?"), AIContextMessage(role: "assistant", content: "Two."),
        ]))
        try #require(await eventually { transport.otherTexts.count == 4 })
        #expect(transport.otherTexts.sorted() == ["Two.", "Yes.", "how many?", "sure?"])
    }

    /// Long enough that its start is summarized.
    @Test func aSummaryIsMadeFromTheTextsAlone() async throws {
        let marker = "SELECT only_in_reads"
        var reads = AnswerReads()
        reads.add("run_sql", .denied, text: marker, began: Date(), driver: .postgres)
        let thread = try await fill(AIConversationPolicy.summaryThreshold, reads: reads.encoded())
        let transport = OpenStreamTransport([[.delta("Yes."), .complete(totalTokens: 1)]])
        let session = makeSession(transport)
        await session.openThread(thread.uuidString)
        #expect(session.transcript.last?.work.reads == reads)
        await session.send("sure?")

        try #require(await eventually { transport.otherTexts.contains("answer 0") })
        let context = try #require(transport.requests.last?.context)
        let sent = transport.otherTexts + [context.summary] + context.recentMessages.map(\.content)
        #expect(!sent.contains { $0.contains("only_in_reads") })
    }

    // MARK: - Helpers

    private func makeSession(_ transport: OpenStreamTransport, _ tools: Tools = Tools([])) -> AISession {
        AISession(transport: transport, executor: tools, dialect: "postgres", schemaDigest: "d", store: store)
    }

    private func reopen(_ session: AISession) async throws -> [AITurn] {
        let thread = try #require(session.currentThreadID)
        session.startNewThread()
        await session.openThread(thread)
        return session.transcript
    }

    /// What an answer with this record has once its conversation is opened.
    private func reopened(_ record: String?) async throws -> AnswerReads {
        let thread = try await fill(1, reads: record)
        let session = makeSession(OpenStreamTransport([]))
        await session.openThread(thread.uuidString)
        return try #require(session.transcript.last?.work.reads)
    }

    private func fill(_ exchanges: Int, reads: String?) async throws -> UUID {
        let thread = AIThreadRecord(dialect: "postgres", createdAt: Date(), updatedAt: Date())
        try store.saveAIThread(thread)
        let messages = (0..<exchanges).flatMap { number in
            [
                AIMessageRecord(threadID: thread.id, seq: 0, role: "user", content: "question \(number)", createdAt: Date()),
                AIMessageRecord(
                    threadID: thread.id, seq: 0, role: "assistant", content: "answer \(number)", createdAt: Date(), readsJSON: reads
                ),
            ]
        }
        _ = try await store.appendAITurnAsync(threadID: thread.id, messages: messages, titleIfUntitled: nil, updatedAt: Date())
        return thread.id
    }

    private static func call(_ sql: String) -> AIToolCall {
        AIToolCall(id: UUID().uuidString, name: "run_sql", args: ["sql": sql], dispatchNonce: "nonce", capabilitySetDigest: "digest")
    }

    private static func rows(_ count: Int, _ more: String = "") -> ToolOutcome {
        let rows = Array(repeating: #"["1"]"#, count: count).joined(separator: ",")
        return .ok(#"{"columns":["id"],"rows":[\#(rows)],"truncated":false\#(more)}"#)
    }

    private static let question = AIInteraction(
        id: "clarify-1", kind: .clarifyRequest, resumeToken: OpenStreamTransport.token,
        question: "Which database?", choices: ["staging", "production"]
    )

    /// Gives its outcomes in order, and waits with one of them for the test.
    @MainActor
    private final class Tools: AIToolExecutor {
        private(set) var calls: [AIToolCall] = []
        private var outcomes: [ToolOutcome]
        private let waitsAt: Int?
        private var waiting: CheckedContinuation<Void, Never>?

        init(_ outcomes: [ToolOutcome], waitsAt: Int? = nil) {
            self.outcomes = outcomes
            self.waitsAt = waitsAt
        }

        var isWaiting: Bool { waiting != nil }
        var toolSpecs: [AIToolSpec] {
            [AIToolSpec(name: "run_sql", description: "", parametersJSON: #"{"type":"object"}"#)]
        }

        func execute(_ call: AIToolCall) async -> ToolOutcome {
            calls.append(call)
            if calls.count == waitsAt { await withCheckedContinuation { waiting = $0 } }
            return outcomes.isEmpty ? .ok("{}") : outcomes.removeFirst()
        }

        func finish() {
            waiting?.resume()
            waiting = nil
        }
    }
}
