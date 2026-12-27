import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// What a `LoopbackSSHServer` asks at sign-in with keyboard-interactive
/// (RFC 4256), as a server with one-time codes does, and what it was told.
/// It is the only sign-in such a server has, after `first` where that is
/// set.
public final class LoopbackQuestions: Sendable {
    /// Another user than `LoopbackSSHServer.username`: the app remembers
    /// which servers asked, and a port can come back in another test.
    public static let username = "asked"

    /// What has to be right before the questions come.
    public enum First: Sendable {
        case password
        case key(NIOSSHPublicKey)
    }

    public struct Round: Sendable {
        let name: String
        let instruction: String
        let prompts: [(text: String, echoes: Bool)]
        let answers: [String]

        /// `answers` are the right ones, one for each prompt.
        public init(
            name: String = "", instruction: String = "", prompts: [(text: String, echoes: Bool)] = [],
            answers: [String] = []
        ) {
            self.name = name
            self.instruction = instruction
            self.prompts = prompts
            self.answers = answers
        }
    }

    private struct Record {
        var credentials = 0
        var attempts = 0
        var answers: [[String]] = []
    }

    let first: First?
    let rounds: [Round]
    private let record = NIOLockedValueBox(Record())

    public init(after first: First? = nil, _ rounds: [Round]) {
        self.first = first
        self.rounds = rounds
    }

    /// The keys and passwords received so far.
    public var credentials: Int { record.withLockedValue { $0.credentials } }

    /// How often a client asked to be asked.
    public var attempts: Int { record.withLockedValue { $0.attempts } }

    /// What clients answered, for each round with prompts.
    public var answers: [[String]] { record.withLockedValue { $0.answers } }

    func noteCredential() { record.withLockedValue { $0.credentials += 1 } }
    func noteAttempt() { record.withLockedValue { $0.attempts += 1 } }
    func note(_ answers: [String]) { record.withLockedValue { $0.answers.append(answers) } }
}

/// Asks the questions on one connection.
final class LoopbackQuestioner: NIOSSHServerUserAuthenticationDelegate, Sendable {
    private struct Progress {
        var isPastFirst: Bool
        var round = 0
    }

    private let questions: LoopbackQuestions
    private let progress: NIOLockedValueBox<Progress>

    init(_ questions: LoopbackQuestions) {
        self.questions = questions
        progress = NIOLockedValueBox(Progress(isPastFirst: questions.first == nil))
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        if progress.withLockedValue({ $0.isPastFirst }) { return .keyboardInteractive }
        if case .key? = questions.first { return .publicKey }
        return .password
    }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        let isRight: Bool
        switch (request.request, questions.first) {
        case (.none, _):
            return responsePromise.succeed(.failure)
        case (.password(let given), .password?):
            isRight = given.password == LoopbackSSHServer.password
        case (.publicKey(let given), .key(let key)?):
            isRight = given.publicKey == key
        default:
            isRight = false
        }
        questions.noteCredential()
        guard isRight, request.username == LoopbackQuestions.username else {
            return responsePromise.succeed(.failure)
        }
        progress.withLockedValue { $0.isPastFirst = true }
        responsePromise.succeed(.partialSuccess(remainingMethods: .keyboardInteractive))
    }

    func nextKeyboardInteractiveStep(
        username: String, response: NIOSSHKeyboardInteractiveResponse?,
        stepPromise: EventLoopPromise<NIOSSHKeyboardInteractiveStep>
    ) {
        guard username == LoopbackQuestions.username, progress.withLockedValue({ $0.isPastFirst }) else {
            return stepPromise.succeed(.finish(.failure))
        }
        if let response {
            let round = questions.rounds[progress.withLockedValue { $0.round }]
            if !round.prompts.isEmpty { questions.note(response.answers) }
            guard response.answers == round.answers else { return stepPromise.succeed(.finish(.failure)) }
            progress.withLockedValue { $0.round += 1 }
        } else {
            questions.noteAttempt()
            progress.withLockedValue { $0.round = 0 }
        }
        let next = progress.withLockedValue { $0.round }
        guard next < questions.rounds.count else { return stepPromise.succeed(.finish(.success)) }
        let round = questions.rounds[next]
        let prompts = round.prompts.map { NIOSSHKeyboardInteractiveRequest.Prompt(prompt: $0.text, echo: $0.echoes) }
        stepPromise.succeed(.request(NIOSSHKeyboardInteractiveRequest(
            name: round.name, instruction: round.instruction, prompts: prompts)))
    }
}
