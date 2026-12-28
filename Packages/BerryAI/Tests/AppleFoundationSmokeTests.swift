import Foundation
import Testing

@testable import BerryAI

/// Asks the model of this Mac. Off by default, since its answers change with
/// the version of macOS:
///   BERRYDB_ON_DEVICE_TESTS=1 swift test --filter AppleFoundationSmoke
@MainActor
@Suite(
    "Apple Foundation Models smoke", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["BERRYDB_ON_DEVICE_TESTS"] != nil && AppleFoundationProvider.isAvailable())
)
struct AppleFoundationSmokeTests {
    private final class Tools: AIToolExecutor {
        var calls: [AIToolCall] = []
        func execute(_ call: AIToolCall) async -> ToolOutcome {
            calls.append(call)
            return .ok(#"{"objects":[{"kind":"table","name":"customers"},{"kind":"table","name":"orders"}]}"#)
        }
    }

    private func ask(_ message: String) async -> (failure: LocalModelFailure?, text: String, calls: [String]) {
        let tools = Tools()
        let names = ["get_schema", "run_sql", "propose_sql"]
        let query = #"{"type":"object","properties":{"sql":{"type":"string"}},"required":["sql"]}"#
        var text = ""
        let failure = await LocalAgentLoop(provider: AppleFoundationProvider(), executor: tools).run(
            message, tools: names.map { AIToolSpec(name: $0, description: "", parametersJSON: query) },
            history: [LocalMessage(isFromUser: true, text: "hi"), LocalMessage(isFromUser: false, text: "Hello!")],
            dialect: "postgres"
        ) { text += $0 }
        return (failure, text, tools.calls.map(\.name))
    }

    @Test func aGreetingCallsNoTool() async {
        let (failure, text, calls) = await ask("thanks")
        #expect(failure == nil && !text.isEmpty && calls.isEmpty)
    }

    @Test(arguments: ["which tables do I have?", "có những bảng nào?"])
    func aQuestionAboutTheTablesReadsThem(_ question: String) async {
        let (failure, text, calls) = await ask(question)
        #expect(failure == nil)
        #expect(calls.contains("get_schema"))
        #expect(text.contains("orders"))
    }

    /// On macOS 27.3 it calls tools until none is left to call.
    @Test func aBroadQuestionIsAnsweredAfterTheLastCall() async {
        let (failure, text, calls) = await ask("explain every table in this database in detail")
        #expect(failure == nil && !calls.isEmpty)
        #expect(text.localizedCaseInsensitiveContains("customers"))
    }

    @Test func moreThanTheModelHoldsIsNamedAsSuch() async {
        #expect(await ask(String(repeating: "table orders has a column. ", count: 1500)).failure == .tooLong)
    }
}
