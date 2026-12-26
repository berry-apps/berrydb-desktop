import Foundation
import Testing

@testable import BerryAI
@testable import BerryStore

/// A question whose text the user has seen: that text is all the model gets.
@MainActor
@Suite("AI question that stands alone", .timeLimit(.minutes(5)))
struct AIStandaloneQuestionTests {
    private struct EditorTool: AIToolExecutor {
        var toolSpecs: [AIToolSpec] {
            [AIToolSpec(name: "propose_sql", description: "d", parametersJSON: #"{"type":"object","properties":{}}"#)]
        }
        func execute(_ call: AIToolCall) async -> ToolOutcome { .ok("{}") }
    }

    private final class LocalModel: LocalCompletionProvider, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var prompts: [String] { lock.withLock { asked } }
        static func isAvailable() -> Bool { true }
        func complete(prompt: String) async throws -> String {
            lock.withLock { asked.append(prompt) }
            return "Because."
        }
    }

    private func makeSession(_ transport: OpenStreamTransport, store: BerryStore) -> AISession {
        AISession(
            transport: transport, executor: LocalCapabilityHost(executor: EditorTool()), dialect: "postgres", schemaDigest: "d", store: store
        )
    }

    @Test func itIsSentWithoutToolsAndEarlierMessages() async throws {
        let store = try BerryStore(path: ":memory:")
        let transport = OpenStreamTransport(["Two.", "Because.", "Yes."].map { [.capabilityMode(.legacy), .delta($0), .complete(totalTokens: 1)] })
        let session = makeSession(transport, store: store)
        await session.send("how many tables?")
        #expect(transport.requests[0].tools.map(\.name) == ["propose_sql"])

        let question = try #require(session.admitAlone("why? ann@example.com", keptAs: "why? VALUE_1", title: "Explain: a"))
        #expect(session.isTurnInProgress)
        let answer = await session.run(question)

        #expect(answer?.text == "Because.")
        let sent = transport.requests[1]
        #expect(sent.text == "why? ann@example.com")
        #expect(sent.tools.isEmpty)
        #expect(sent.capabilities?.handlers.isEmpty == true)
        #expect(sent.context == AITurnContext(summary: "", recentMessages: []))
        #expect(session.transcript.map(\.text) == ["how many tables?", "Two.", "why? VALUE_1", "Because."])

        // What was sent for the one question is not sent again.
        await session.send("sure?")
        let later = try #require(transport.requests.last)
        #expect(later.context?.recentMessages.map(\.content) == ["how many tables?", "Two.", "why? VALUE_1", "Because."])
        #expect(later.tools.count == 1)
    }

    /// A server that negotiates accepts the empty set of tools as such.
    @Test func itsEmptySetOfToolsIsNegotiated() async throws {
        let none = AICapabilityAcceptance(
            protocolVersion: 1, registryVersion: "r1", schemaVersion: "s1", capabilitySetDigest: "digest", accepted: [], rejected: []
        )
        let transport = OpenStreamTransport([
            [.capabilityMode(.negotiated), .capabilitiesAccepted(none), .delta("Because."), .complete(totalTokens: 1)],
            [.capabilityMode(.negotiated), .delta("Because."), .complete(totalTokens: 1)],
        ])
        let session = makeSession(transport, store: try BerryStore(path: ":memory:"))
        let accepted = try #require(session.admitAlone("why?", keptAs: "why?", title: "Explain: a"))
        #expect(await session.run(accepted)?.text == "Because.")
        let unanswered = try #require(session.admitAlone("why?", keptAs: "why?", title: "Explain: a"))
        #expect(await session.run(unanswered) == nil)
    }

    @Test func anAnswerThatIsNotWholeIsNone() async throws {
        let transport = OpenStreamTransport([[.delta("Use")], [.delta("Use")], [.delta("Use"), .error(code: "e", message: "no"), .complete(totalTokens: 1)]])
        let session = makeSession(transport, store: try BerryStore(path: ":memory:"))
        func ask(_ end: @escaping @MainActor () -> Void) async throws -> AITurn? {
            let question = try #require(session.admitAlone("why?", keptAs: "why?", title: "Explain: a"))
            let count = transport.requests.count
            _ = Task {
                while transport.requests.count == count || session.transcript.last?.text != "Use" { try await Task.sleep(nanoseconds: 1_000_000) }
                end()
            }
            return await session.run(question)
        }
        #expect(try await ask { session.stopTurn() } == nil)
        #expect(try await ask { transport.close() } == nil)
        #expect(try await ask {} == nil)
    }

    /// A message lost with the network is sent again as a normal one, with
    /// tools and earlier messages.
    @Test func aLostNetworkDoesNotSendItAgain() async throws {
        let transport = OpenStreamTransport([[]])
        let session = makeSession(transport, store: try BerryStore(path: ":memory:"))
        let question = try #require(session.admitAlone("why?", keptAs: "why?", title: "Explain: a"))
        let run = Task { await session.run(question) }
        while transport.requests.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        transport.fail(URLError(.notConnectedToInternet))
        #expect(await run.value == nil)
        #expect(session.lastError != nil)
        #expect(!session.isWaitingForNetwork)
        await session.retryAfterNetworkRestored()
        #expect(transport.requests.count == 1)
    }

    @Test func itDoesNotWaitBehindAnotherTurn() async throws {
        let transport = OpenStreamTransport([[.delta("Two")]])
        let session = makeSession(transport, store: try BerryStore(path: ":memory:"))
        let send = Task { await session.send("go") }
        while session.transcript.last?.text != "Two" { try await Task.sleep(nanoseconds: 1_000_000) }
        #expect(session.admitAlone("why?", keptAs: "why?", title: "Explain: a") == nil)
        #expect(session.queuedMessages.isEmpty)
        session.stopTurn()
        await send.value
    }

    @Test func theModelOnThisMacGetsNothingElseEither() async throws {
        let transport = OpenStreamTransport([]), model = LocalModel()
        let session = makeSession(transport, store: try BerryStore(path: ":memory:"))
        await session.sendLocal("how many tables?", provider: model)
        let question = try #require(session.admitAlone("why?", keptAs: "why?", title: "Explain: a", provider: model))
        #expect(await session.run(question)?.text == "Because.")
        let prompt = try #require(model.prompts.last)
        #expect(prompt.contains("why?") && !prompt.contains("how many tables?") && !prompt.contains("propose_sql"))
        #expect(transport.requests.isEmpty)
    }
}
