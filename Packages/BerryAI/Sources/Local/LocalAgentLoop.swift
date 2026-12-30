import Foundation

/// An earlier message of the conversation.
public struct LocalMessage: Sendable, Equatable {
    public let isFromUser: Bool
    public let text: String

    public init(isFromUser: Bool, text: String) {
        self.isFromUser = isFromUser
        self.text = text
    }
}

/// What the model on this Mac gets for one answer. The tools stay apart from
/// the text: described in it, with their calls written as JSON, the model of
/// macOS 27.3 called none and repeated its first greeting for every question.
public struct LocalRequest: Sendable {
    public let instructions: String
    public let prompt: String
    public let tools: [AIToolSpec]
}

/// Runs a tool of the request. Takes its arguments as a JSON object and
/// returns what the model reads. An error ends the answer.
public typealias LocalToolRunner = @Sendable (_ name: String, _ arguments: String) async throws -> String

/// What a model on this Mac does, in the order it does it.
public enum LocalPiece: Sendable, Equatable {
    /// The next part of the text.
    case text(String)
    /// A tool is about to run, so the text before it was not the answer.
    case toolCall
}

/// A model on this Mac: no API key, no backend, no network.
public protocol LocalCompletionProvider: Sendable {
    /// Whether this Mac can run the model now.
    static func isAvailable() -> Bool
    /// The answer, piece by piece as it is written.
    func stream(_ request: LocalRequest, runTool: @escaping LocalToolRunner) -> AsyncThrowingStream<LocalPiece, Error>
}

/// Why the model gave no answer.
public enum LocalModelFailure: Error, Equatable {
    case tooLong, declined, language, tooManySteps, noAnswer, unavailable
    /// In the words of the system.
    case other(String)

    /// The code the panel has a sentence for in every language, or the words
    /// of the system.
    public var code: String {
        switch self {
        case .tooLong: "on_device_too_long"
        case .declined: "on_device_declined"
        case .language: "on_device_language"
        case .tooManySteps: "on_device_step_limit"
        case .noAnswer: "on_device_no_answer"
        case .unavailable: "on_device_unavailable"
        case let .other(words): words
        }
    }
}

/// Runs one turn on this Mac. The tools run in the app's own
/// `AIToolExecutor`, with the same approvals as those of a cloud turn.
@MainActor
public final class LocalAgentLoop {
    /// A small model can go on calling tools without end.
    static let maxToolCalls = 6

    /// The model of macOS 27.3 holds 4,096 tokens in all, for what it gets and
    /// what it writes. The instructions and the tools take about 900, a token
    /// is 3.7 characters of prose or SQL but only 1.9 of JSON, and what is over
    /// fails the message. So these leave about 700 tokens for the answer.
    static let maxHistoryChars = 2500
    static let maxMessageChars = 1000
    /// Of one result, such as the definition of a table, and of all of a turn.
    nonisolated package static let maxToolResultChars = 2000
    static let maxToolResultsChars = 3600

    /// The tools the model is offered, described in a line. All tools of the
    /// app would take most of its room.
    static let descriptions = [
        "get_schema": "List the tables of the open database. With 'tables', read the columns of these tables.",
        "run_sql": "Run one SQL statement and read its rows. For questions about the data, such as how many.",
        "propose_sql": "Put SQL into the user's editor without running it. For requests to write or change a query. Call get_schema with its tables first, for the names of the columns.",
        "propose_query": "Put a query into the user's editor without running it. For requests to write or change a query.",
        "read_current_tab": "Read the tab in front of the user. For questions about the open query, 'this query' or what is on the screen.",
        "get_slow_queries": "List the slowest recent queries.",
        "perform_ui_action": "Open a panel of the app.",
    ]

    /// Without the mode of the tool, which the model left at the overview
    /// also when it named tables, and then invented their columns.
    private static let schemaParameters =
        #"{"type":"object","properties":{"tables":{"type":"array","items":{"type":"string"},"description":"Names of tables. Leave out to list all tables."}}}"#

    /// Called right before a tool runs, without an outcome, and again with it
    /// and whether the model gets only the start of it. Not for a call that is
    /// answered without running the tool.
    var onToolRun: ((AIToolCall, _ ended: (outcome: ToolOutcome, isCut: Bool)?) -> Void)?

    private let provider: any LocalCompletionProvider
    private let executor: any AIToolExecutor
    private var toolCalls = 0
    private var lastCall: AIToolCall?
    /// Characters left for the results of this turn.
    private var room = 0
    /// What the tools gave in this turn, each after the name of its tool.
    private var results: [String] = []
    private var isRunningTool = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(provider: any LocalCompletionProvider, executor: any AIToolExecutor) {
        self.provider = provider
        self.executor = executor
    }

    /// Answers `message` and hands each piece of the text to `onDelta`.
    /// Returns why the answer is missing or not complete, or nil.
    public func run(
        _ message: String, tools: [AIToolSpec], history: [LocalMessage], dialect: String,
        onDelta: @escaping (String) -> Void
    ) async -> LocalModelFailure? {
        toolCalls = 0
        lastCall = nil
        room = Self.maxToolResultsChars
        results = []
        let request = Self.request(message, tools: tools, history: history, dialect: dialect)
        // What the model writes before a call of a tool is a note, so only
        // text after the last one is an answer.
        var hasNote = false, hasAnswer = false
        var failure = LocalModelFailure.noAnswer
        do {
            for try await piece in provider.stream(request, runTool: { [self] in try await runTool($0, arguments: $1, of: request) }) {
                guard case let .text(text) = piece else {
                    hasAnswer = false
                    continue
                }
                hasAnswer = hasAnswer || !text.allSatisfy(\.isWhitespace)
                hasNote = hasNote || hasAnswer
                onDelta(text)
            }
            if hasAnswer || Task.isCancelled { return nil }
        } catch {
            guard let reason = stopReason(of: error) else { return nil }
            // Too many calls, or results that leave no room to go on: what
            // the model has read can still be enough for an answer.
            guard !hasAnswer, !results.isEmpty, reason == .tooManySteps || reason == .tooLong else { return reason }
            failure = reason
        }
        // Once more, with what the tools gave and without the tools, so that
        // all the model can do is write.
        let last = Self.request(message, tools: [], history: history, dialect: dialect, results: results)
        do {
            for try await piece in provider.stream(last, runTool: { name, _ in "There is no tool named \(name)." }) {
                guard case let .text(text) = piece else { continue }
                let isFirst = !hasAnswer && !text.allSatisfy(\.isWhitespace)
                hasAnswer = hasAnswer || isFirst
                onDelta(isFirst && hasNote ? "\n\n" + text : text)
            }
        } catch {
            return stopReason(of: error)
        }
        return hasAnswer || Task.isCancelled ? nil : failure
    }

    /// Why the model stopped, or nil when the user stopped it.
    private func stopReason(of error: any Error) -> LocalModelFailure? {
        if Task.isCancelled || error is CancellationError { return nil }
        // The only place that keeps the framework's own words.
        NSLog("[AILocal] on-device answer failed after %d tool calls: %@", toolCalls, String(describing: error))
        return error as? LocalModelFailure ?? .other(error.localizedDescription)
    }

    static func request(
        _ message: String, tools: [AIToolSpec], history: [LocalMessage], dialect: String, results: [String]? = nil
    ) -> LocalRequest {
        let offered = tools.compactMap { tool in
            descriptions[tool.name].map {
                AIToolSpec(
                    name: tool.name, description: $0,
                    parametersJSON: tool.name == "get_schema" ? schemaParameters : tool.parametersJSON
                )
            }
        }
        return LocalRequest(
            instructions: instructions(dialect: dialect, hasTools: !offered.isEmpty),
            prompt: prompt(message, after: recent(history)) + (results.map(answerNow) ?? ""), tools: offered
        )
    }

    /// The earlier messages are part of the prompt. As turns of their own they
    /// made the model of macOS 27.3 promise to look something up, in place of
    /// calling a tool, for half of the questions asked in Vietnamese.
    private static func prompt(_ message: String, after history: [LocalMessage]) -> String {
        guard !history.isEmpty else { return message }
        let earlier = history.map { "\($0.isFromUser ? "User" : "You"): \($0.text)" }.joined(separator: "\n")
        return "Earlier messages, already answered:\n\(earlier)\n\nMy message now: \(message)"
    }

    /// Asks for the answer after the model wrote none.
    private static func answerNow(from results: [String]) -> String {
        guard !results.isEmpty else { return "\n\nWrite the answer to my message now." }
        return "\n\nWhat you have read for it:\n\(results.joined(separator: "\n"))\n\nWrite the answer to my message now, from this."
    }

    private static func instructions(dialect: String, hasTools: Bool) -> String {
        let role = """
        You are the assistant in BerryDB, a database client for the Mac. The open database is \(dialect).
        Answer the last message of the user, in the language it is written in and in a few sentences.
        """
        let onlyFacts = "Never invent the names of tables and columns, or data."
        guard hasTools else { return role + "\n" + onlyFacts }
        return role + "\n" + """
        If it is a greeting or small talk, reply to it without a tool.
        If it is a general question about databases or SQL, answer it without a tool.
        Use a tool when the answer depends on the user's database or on what is open in the app. \
        Do not offer to look, and do not ask the user for a query that is open: call the tool, then answer. \
        \(onlyFacts)
        You cannot send a report about a problem of the app.
        """
    }

    /// The newest messages that fit, oldest first.
    private static func recent(_ history: [LocalMessage]) -> [LocalMessage] {
        var room = maxHistoryChars
        let kept = history.reversed().prefix { message in
            room -= min(message.text.count, maxMessageChars)
            return room >= 0
        }
        return kept.reversed().drop { !$0.isFromUser }.map { LocalMessage(isFromUser: $0.isFromUser, text: cut($0.text, to: maxMessageChars)) }
    }

    private static func cut(_ text: String, to limit: Int) -> String {
        let length = text.count
        return length > limit ? "\(text.prefix(limit))... [truncated, \(length) chars total]" : text
    }

    /// One at a time, though the model may call several at once: the panel has
    /// one card for approvals, and a second would take the place of the first.
    private func runTool(_ name: String, arguments: String, of request: LocalRequest) async throws -> String {
        if isRunningTool { await withCheckedContinuation { waiting.append($0) } }
        isRunningTool = true
        defer {
            if waiting.isEmpty { isRunningTool = false } else { waiting.removeFirst().resume() }
        }
        try Task.checkCancellation()
        toolCalls += 1
        guard toolCalls <= Self.maxToolCalls else { throw LocalModelFailure.tooManySteps }
        guard request.tools.contains(where: { $0.name == name }) else { return "There is no tool named \(name)." }
        var args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        if name == "get_schema", let tables = args["tables"] as? [Any], !tables.isEmpty { args["mode"] = "ddl" }
        let call = AIToolCall(id: "local-\(UUID().uuidString.prefix(8))", name: name, args: args.mapValues(AIToolCall.text))
        // Only the call right before: after another one its result can differ.
        if let lastCall, lastCall.name == name, lastCall.args == call.args { return "You have already got this result." }
        lastCall = call
        guard room > 0 else { return "There is no room for more results. Answer from those you have." }
        onToolRun?(call, nil)
        let outcome = await executor.execute(call)
        let whole = outcome.resultJSON ?? outcome.status, limit = min(room, Self.maxToolResultChars)
        onToolRun?(call, (outcome: outcome, isCut: whole.count > limit))
        try Task.checkCancellation()
        let result = Self.cut(whole, to: limit)
        room -= result.count
        results.append("\(name): \(result)")
        return result
    }
}
