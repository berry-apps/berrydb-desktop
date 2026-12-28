import Foundation
import Testing

@testable import BerryAI

@MainActor
@Suite("LocalAgentLoop")
struct LocalAgentLoopTests {
    private final class Tools: AIToolExecutor {
        var calls: [AIToolCall] = []
        var outcome = ToolOutcome.ok(#"{"ran":true}"#)
        var onCall: () -> Void = {}
        private(set) var mostAtOnce = 0
        private var running = 0

        func execute(_ call: AIToolCall) async -> ToolOutcome {
            calls.append(call)
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            onCall()
            await Task.yield()
            running -= 1
            return outcome
        }
    }

    private static func spec(_ name: String, _ parameters: String = #"{"type":"object"}"#) -> AIToolSpec {
        AIToolSpec(name: name, description: "the description for a large model", parametersJSON: parameters)
    }

    private let executor = Tools()

    private func run(
        _ model: ScriptedLocalModel, tools: [AIToolSpec] = [spec("get_schema"), spec("run_sql")], history: [LocalMessage] = []
    ) async -> (failure: LocalModelFailure?, shown: String) {
        var shown = ""
        let failure = await LocalAgentLoop(provider: model, executor: executor)
            .run("what tables?", tools: tools, history: history, dialect: "postgres") { shown += $0 }
        return (failure, shown)
    }

    // MARK: - What the model is asked

    /// Tools described in the text made the model repeat its first greeting
    /// for every question.
    @Test func theToolsStayApartFromTheText() async throws {
        let model = ScriptedLocalModel([.text("One.")])
        let history = [LocalMessage(isFromUser: true, text: "hi"), LocalMessage(isFromUser: false, text: "Hello!")]
        _ = await run(model, history: history)

        let request = try #require(model.requests.first)
        #expect(request.prompt.hasSuffix("what tables?"))
        #expect(request.prompt.contains("User: hi\nYou: Hello!"))
        #expect(!request.prompt.contains("get_schema"))
        #expect(request.tools.map(\.name) == ["get_schema", "run_sql"])
        #expect(request.instructions.contains("postgres"))
        #expect(!request.instructions.contains("Hello!") && !request.instructions.contains("run_sql"))
    }

    @Test func onlyTheToolsASmallModelCanChooseFromAreOffered() async throws {
        let model = ScriptedLocalModel([.text("One.")])
        _ = await run(model, tools: ["get_schema", "simulate_impact", "mcp:files/write"].map { Self.spec($0) })
        let tools = try #require(model.requests.first?.tools)
        #expect(tools.map(\.name) == ["get_schema"])
        #expect(tools.allSatisfy { $0.description.count < 200 })
    }

    @Test func aLongHistoryKeepsItsNewestMessages() async throws {
        let model = ScriptedLocalModel([.text("One.")])
        let history = (0..<40).map { LocalMessage(isFromUser: $0.isMultiple(of: 2), text: "\($0) " + String(repeating: "x", count: 1500)) }
        _ = await run(model, history: history)
        let prompt = try #require(model.requests.first?.prompt)
        #expect(prompt.contains("You: 39 ") && prompt.contains("User: 38 ") && !prompt.contains(": 0 "))
        #expect(prompt.count < LocalAgentLoop.maxHistoryChars + 300)
    }

    @Test func theFirstMessageIsSentAsItIs() async {
        let model = ScriptedLocalModel([.text("One.")])
        _ = await run(model)
        #expect(model.requests.map(\.prompt) == ["what tables?"])
    }

    // MARK: - Tools

    @Test func aToolRunsAndItsResultReachesTheModel() async {
        let model = ScriptedLocalModel([.call("run_sql", #"{"sql":"SELECT '{x}'","limit":5}"#), .text("One table.")])
        let (failure, shown) = await run(model)
        #expect(failure == nil)
        #expect(shown == "One table.")
        #expect(executor.calls.map(\.args) == [["sql": "SELECT '{x}'", "limit": "5"]])
        #expect(model.results == [#"{"ran":true}"#])
    }

    /// The tool reads the columns of tables only in a mode of its own.
    @Test func namedTablesAreReadWithTheirColumns() async {
        let model = ScriptedLocalModel([
            .call("get_schema", #"{"tables":["orders","public.customers"]}"#), .call("get_schema"), .text("Two."),
        ])
        _ = await run(model)
        #expect(executor.calls.map(\.args) == [["mode": "ddl", "tables": #"["orders","public.customers"]"#], [:]])
    }

    /// After another call the same one can give something else, such as a
    /// count after a deletion.
    @Test func onlyACallRepeatedAtOnceDoesNotRunAgain() async {
        let count = ScriptedLocalModel.Step.call("run_sql", #"{"sql":"SELECT count(*) FROM t"}"#)
        let model = ScriptedLocalModel([count, count, .call("run_sql", #"{"sql":"DELETE FROM t"}"#), count, .text("None.")])
        _ = await run(model)
        #expect(executor.calls.count == 3)
        #expect(model.results.map { $0.contains("already") } == [false, true, false, false])
    }

    @Test func callsMadeAtOnceRunOneAfterAnother() async {
        let model = ScriptedLocalModel([
            .parallel((1...4).map { ("run_sql", #"{"sql":"SELECT \#($0)"}"#) }), .text("Four."),
        ])
        #expect(await run(model).failure == nil)
        #expect(executor.calls.count == 4)
        #expect(executor.mostAtOnce == 1)
    }

    @Test func resultsAreCutToWhatTheModelCanHold() async {
        executor.outcome = .ok(String(repeating: "x", count: 5000))
        let model = ScriptedLocalModel((1...4).map { .call("run_sql", #"{"sql":"SELECT \#($0)"}"#) } + [.text("Done.")])
        _ = await run(model)
        #expect(model.results.first?.contains("truncated, 5000 chars total") == true)
        #expect(model.results.map(\.count).reduce(0, +) < LocalAgentLoop.maxToolResultsChars + 400)
    }

    /// A denied call has no result of its own.
    @Test func theModelLearnsThatAToolWasDenied() async {
        executor.outcome = .denied
        let model = ScriptedLocalModel([.call("run_sql", #"{"sql":"DELETE FROM t"}"#), .text("Not run.")])
        _ = await run(model)
        #expect(model.results == ["denied"])
    }

    @Test func aToolThatWasNotOfferedDoesNotRun() async {
        let model = ScriptedLocalModel([.call("get_model_info"), .text("A model on this Mac.")])
        let (failure, _) = await run(model)
        #expect(failure == nil)
        #expect(executor.calls.isEmpty)
        #expect(model.results == ["There is no tool named get_model_info."])
    }

    @Test func endlessCallsEnd() async {
        let model = ScriptedLocalModel((0..<50).map { .call("run_sql", #"{"sql":"SELECT \#($0)"}"#) })
        #expect(await run(model).failure == .tooManySteps)
        #expect(executor.calls.count == LocalAgentLoop.maxToolCalls)
    }

    // MARK: - The end of a turn

    @Test func aFailureKeepsItsReason() async {
        #expect(await run(ScriptedLocalModel([.failure(LocalModelFailure.tooLong)])).failure == .tooLong)
        #expect(await run(ScriptedLocalModel([.text(" \n")])).failure == .noAnswer)
        let other = NSError(domain: "model", code: 1, userInfo: [NSLocalizedDescriptionKey: "The model is loading."])
        #expect(await run(ScriptedLocalModel([.failure(other)])).failure == .other("The model is loading."))
    }

    /// A model that reads a result and then writes nothing is asked once more,
    /// with what it has read and without tools.
    @Test func aModelThatFallsSilentIsAskedForItsAnswer() async throws {
        let model = ScriptedLocalModel([.call("get_schema"), .silence, .text("One table.")])
        let (failure, shown) = await run(model)
        #expect(failure == nil)
        #expect(shown == "One table.")
        #expect(model.requests.count == 2)
        let last = try #require(model.requests.last)
        #expect(last.tools.isEmpty)
        #expect(last.instructions.contains("Never invent"))
        #expect(last.prompt.contains("what tables?") && last.prompt.contains(#"{"ran":true}"#))
    }

    /// The model of macOS 27.3 went on calling `run_sql` for "explain every
    /// table in this database in detail". It answers from what it has read.
    @Test(arguments: [LocalModelFailure.tooManySteps, .tooLong])
    func aModelThatRunsOutOfStepsOrRoomStillAnswers(_ failure: LocalModelFailure) async {
        let model = ScriptedLocalModel([.call("get_schema"), .failure(failure), .text("One table.")])
        let answered = await run(model)
        #expect(answered.failure == nil && answered.shown == "One table.")
        #expect(model.requests.last?.prompt.contains(#"{"ran":true}"#) == true)

        // Nothing was read, so there is nothing to answer from.
        let early = ScriptedLocalModel([.failure(failure), .text("A guess.")])
        #expect(await run(early).failure == failure)
        // The second try gives no answer either: the first reason counts.
        let silent = ScriptedLocalModel([.call("get_schema"), .failure(failure), .silence])
        #expect(await run(silent).failure == failure)
    }

    /// What it wrote before the call is a note and not the answer.
    @Test func aNoteBeforeAToolIsNotTheAnswer() async {
        let note = ScriptedLocalModel.Step.note("Let me look.")
        let answered = await run(ScriptedLocalModel([note, .call("get_schema"), .silence, .text("One table.")]))
        #expect(answered.failure == nil)
        #expect(answered.shown == "Let me look.\n\nOne table.")

        let silent = ScriptedLocalModel([note, .call("get_schema"), .silence, .silence, .text("Too late.")])
        #expect(await run(silent).failure == .noAnswer)
        #expect(silent.requests.count == 2)
    }

    @Test func aStoppedTurnCallsNoFurtherTool() async throws {
        let model = ScriptedLocalModel([.call("get_schema"), .call("run_sql"), .text("One.")])
        var turn: Task<(failure: LocalModelFailure?, shown: String), Never>?
        executor.onCall = { turn?.cancel() }
        turn = Task { await run(model) }
        let (failure, shown) = try #require(await turn?.value)
        while !model.hasEnded { await Task.yield() }
        #expect(failure == nil)
        #expect(shown.isEmpty)
        #expect(executor.calls.map(\.name) == ["get_schema"])
        #expect(model.requests.count == 1, "a stopped turn is not asked for its answer")
    }
}
