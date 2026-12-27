import BerryTunnel
import Foundation
import Observation

/// What SSH servers ask the person while one connection is being opened, for
/// the sheet that shows it. The server waits for the answer, unlike with
/// `SSHSecretNeeded`. Answers are passed on and not kept.
@MainActor
@Observable
final class SSHServerConversation: Identifiable {
    enum State: Equatable {
        case asking(SSHServerQuestion)
        /// Answered, or a text without a question: the server goes on.
        case waiting(SSHServerQuestion)
        case ended(String, server: String)
    }

    private(set) var state: State?
    /// The sign-in that may ask, nil once it has ended or was given up.
    @ObservationIgnored private var signIn: UUID?
    @ObservationIgnored private var pending: CheckedContinuation<[String], any Error>?

    /// Whether a sign-in goes on behind the sheet.
    var isOpen: Bool {
        switch state {
        case .asking, .waiting: true
        case .ended, nil: false
        }
    }

    init(state: State? = nil) { self.state = state }

    /// The way to ask for one sign-in, which begins now.
    func asker() -> SSHServerAsker {
        cancel()
        let id = UUID()
        signIn = id
        return { [weak self] question in
            guard let self else { throw CancellationError() }
            return try await self.ask(question, for: id)
        }
    }

    /// `typed` with the way to ask for the sign-in that begins now.
    func attending(_ typed: SSHTypedSecrets) -> SSHTypedSecrets {
        var typed = typed
        typed.ask = asker()
        let id = signIn
        typed.signedIn = { [weak self] in
            Task { @MainActor in self?.close(for: id) }
        }
        return typed
    }

    /// The servers have let the person in, so nobody waits for them.
    private func close(for id: UUID?) {
        guard signIn == id, case .waiting = state else { return }
        state = nil
    }

    private func ask(_ question: SSHServerQuestion, for id: UUID) async throws -> [String] {
        guard signIn == id else { throw CancellationError() }
        // The server has gone on. Its text would open the sheet again after
        // `close(for:)`, and the next question shows it too.
        try Task.checkCancellation()
        giveUpAnswer()
        guard !question.prompts.isEmpty else {
            state = .waiting(question)
            return []
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                pending = continuation
                state = .asking(question)
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(question) }
        }
    }

    func answer(_ answers: [String]) {
        guard case .asking(let question) = state, let pending else { return }
        self.pending = nil
        state = .waiting(question)
        pending.resume(returning: answers)
    }

    /// The server no longer waits for `question`. The sheet stays until the
    /// sign-in says how it ended.
    private func withdraw(_ question: SSHServerQuestion) {
        guard state == .asking(question) else { return }
        state = .waiting(question)
        giveUpAnswer()
    }

    private func giveUpAnswer() {
        let continuation = pending
        pending = nil
        continuation?.resume(throwing: CancellationError())
    }

    /// The person gives up, or the window closes.
    func cancel() {
        signIn = nil
        state = nil
        giveUpAnswer()
    }

    static func text(of reason: SSHQuestionError.Reason) -> String {
        switch reason {
        case .closedByServer: L("Connection closed by the server")
        case .refused, .nobodyThere: L("The server did not accept the answers.")
        case .notConfirmed(after: .key?): L("The server accepted the private key, but the second step was not confirmed.")
        case .notConfirmed(after: .password?): L("The server accepted the password, but the second step was not confirmed.")
        case .notConfirmed(after: nil): L("The server refused the sign-in because it was not confirmed.")
        }
    }

    /// The sign-in has ended. An open sheet shows an end that the server
    /// caused, and goes away otherwise.
    func finish(with error: (any Error)? = nil) {
        if case .ended = state { return }
        let last = state
        cancel()
        guard let ended = error as? SSHQuestionError else { return }
        switch last {
        case .asking(let question), .waiting(let question):
            state = .ended(Self.text(of: ended.reason), server: question.server)
        case .ended, nil:
            break
        }
    }
}
