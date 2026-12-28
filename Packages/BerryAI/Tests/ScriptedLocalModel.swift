import Foundation

@testable import BerryAI

/// A model on this Mac that follows a script. One request runs the steps up to
/// and including the next text or failure.
final class ScriptedLocalModel: LocalCompletionProvider, @unchecked Sendable {
    enum Step {
        case call(String, String = "{}")
        case parallel([(String, String)])
        case text(String)
        /// Written before a call of a tool, so the request goes on.
        case note(String)
        /// The request ends with nothing more written.
        case silence
        case failure(any Error)
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var asked: [LocalRequest] = []
    private var read: [String] = []
    private var ended = false

    /// What it was asked, and what its calls of tools gave.
    var requests: [LocalRequest] { lock.withLock { asked } }
    var results: [String] { lock.withLock { read } }
    /// Whether the last request is over, also when nobody reads its answer.
    var hasEnded: Bool { lock.withLock { ended } }

    init(_ steps: [Step]) { self.steps = steps }

    static func isAvailable() -> Bool { true }

    func stream(_ request: LocalRequest, runTool: @escaping LocalToolRunner) -> AsyncThrowingStream<LocalPiece, Error> {
        lock.withLock {
            asked.append(request)
            ended = false
        }
        return AsyncThrowingStream { continuation in
            let runTool: LocalToolRunner = { name, arguments in
                continuation.yield(.toolCall)
                return try await runTool(name, arguments)
            }
            let task = Task {
                do {
                    steps: while let step = take() {
                        switch step {
                        case let .call(name, arguments): keep(try await runTool(name, arguments))
                        case let .parallel(calls):
                            try await withThrowingTaskGroup(of: String.self) { group in
                                for (name, arguments) in calls { group.addTask { try await runTool(name, arguments) } }
                                for try await result in group { keep(result) }
                            }
                        case let .text(text):
                            continuation.yield(.text(text))
                            break steps
                        case let .note(text): continuation.yield(.text(text))
                        case .silence: break steps
                        case let .failure(error): throw error
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                lock.withLock { ended = true }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func keep(_ result: String) { lock.withLock { read.append(result) } }
    private func take() -> Step? { lock.withLock { steps.isEmpty ? nil : steps.removeFirst() } }
}
